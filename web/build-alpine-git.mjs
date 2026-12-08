#!/usr/bin/env node
// Builds an Alpine aarch64 EROFS image with Git, Node.js, Zig and ZLS.
//
// Boots the stock unkernel Alpine image with host networking, installs Git
// and Node.js via apk, extracts the native Zig and ZLS releases, and exports
// a clean overlay of the distro rootfs
// plus the apk upperdir (excluding unkernel's runtime `/kw/layer` and virtual
// filesystems) as a tarball, repacks it with `mkfs.erofs -L kwroot --tar=f`,
// stamps the KWDISTRO header, and verifies that the resulting image boots and
// runs Git and compiles a Zig program without external dependencies.

import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { mkdtemp, open, readFile, rm, stat } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { pathToFileURL } from "node:url";

const [sdk, baseDistro, outPath, zigArchive, zigVersion, zlsArchive, zlsVersion] = process.argv.slice(2);
if (!sdk || !baseDistro || !outPath || !zigArchive || !zigVersion || !zlsArchive || !zlsVersion) {
  console.error("Usage: node web/build-alpine-git.mjs <unkernel/node.mjs> <base-alpine.erofs> <output.erofs> <verified-zig.tar.xz> <zig-version> <verified-zls.tar.xz> <zls-version>");
  process.exit(2);
}

const { createKernel, directBackend, nodeFs, probeDistro, readDistroHeader } = await import(
  pathToFileURL(resolve(sdk)).href
);

function runMkfsErofs(output, tarPath) {
  // Prefer zstd (smaller download, supported by unkernel's kernel and erofs-utils >= 1.8),
  // falling back to lz4hc (supported by erofs-utils 1.7.x on Ubuntu 24.04).
  for (const alg of ["zstd", "lz4hc"]) {
    const res = spawnSync("mkfs.erofs", ["-L", "kwroot", `-z${alg}`, "--tar=f", output, tarPath], {
      encoding: "utf8",
    });
    if (res.status === 0) {
      return alg;
    }
    if (res.error?.code === "ENOENT") {
      throw new Error("mkfs.erofs not found in PATH (install erofs-utils)");
    }
    if (alg === "lz4hc") {
      throw new Error(`mkfs.erofs failed (${res.status}): ${res.stderr || res.stdout}`);
    }
  }
  throw new Error("mkfs.erofs failed");
}

function buildDistroHeader(size, imageId) {
  const header = new Uint8Array(128);
  const encoder = new TextEncoder();
  header.set(encoder.encode("KWDISTRO"), 0);
  const dv = new DataView(header.buffer);
  dv.setUint32(8, 1, true); // version
  dv.setUint32(12, 128, true); // header length
  dv.setBigUint64(16, BigInt(size), true);
  dv.setBigUint64(24, BigInt(size), true); // prefetch whole image
  header.set(encoder.encode("alpine").subarray(0, 31), 32);
  header.set(encoder.encode(imageId).subarray(0, 63), 64);
  return header;
}

const workDir = await mkdtemp(join(tmpdir(), "minecode-alpine-git-"));
const tarPath = join(workDir, "rootfs.tar");
const resolvedOut = resolve(outPath);

// Decompress on the build host; the guest only needs its existing tar.
async function decompressArchive(archive, target) {
  const tar = await open(target, "w");
  try {
    const unpack = spawnSync("xz", ["-dc", resolve(archive)], {
      stdio: ["ignore", tar.fd, "pipe"],
      encoding: "utf8",
    });
    if (unpack.error) throw unpack.error;
    assert.equal(unpack.status, 0, unpack.stderr);
  } finally {
    await tar.close();
  }
}

try {
  await decompressArchive(zigArchive, join(workDir, "zig.tar"));
  await decompressArchive(zlsArchive, join(workDir, "zls.tar"));
  const vm = await createKernel({
    distro: resolve(baseDistro),
    net: directBackend(),
    worker: false,
    memoryMiB: 1024,
    mounts: {
      "/mnt/out": nodeFs(workDir),
    },
  });

  try {
    const install = await vm.exec(
      "sh",
      [
        "-euc",
        [
          "apk add --no-cache git nodejs~24",
          'git config --system user.name "minecode demo"',
          'git config --system user.email "demo@minecode.local"',
          "git config --system init.defaultBranch main",
          "git config --system advice.detachedHead false",
          "mkdir -p /opt/zig",
          "tar -xf /mnt/out/zig.tar -C /opt/zig --strip-components=1",
          "ln -s /opt/zig/zig /usr/bin/zig",
          "test -x /opt/zig/zig",
          "test -d /opt/zig/lib/std",
          "mkdir -p /opt/zls",
          "tar -xf /mnt/out/zls.tar -C /opt/zls",
          "ln -s /opt/zls/zls /usr/bin/zls",
          "test -x /opt/zls/zls",
          "rm -f /run/kw-lower/kw/tmp/upper/etc/resolv.conf",
          "mkdir -p /tmp/merged",
          "mount -t overlay overlay -o lowerdir=/run/kw-lower/kw/tmp/upper:/run/kw-lower/kw/distro /tmp/merged",
          "tar -C /tmp/merged -cf /mnt/out/rootfs.tar .",
          "umount /tmp/merged",
          "git --version",
        ].join("\n"),
      ],
      { user: "root" },
    );
    if (install.exitCode !== 0) {
      throw new Error(`failed to build Alpine+git rootfs (${install.exitCode}):\n${install.stdout}\n${install.stderr}`);
    }
    console.log(install.stdout.trim());
  } finally {
    await vm.stop();
  }

  const alg = runMkfsErofs(resolvedOut, tarPath);
  const info = await stat(resolvedOut);
  assert.equal(info.size % 512, 0, `EROFS image size must be 512-byte aligned, got ${info.size}`);

  // Stamp the optional KWDISTRO header into the unused 1024-byte padding before the EROFS superblock.
  const digest = createHash("sha256").update(await readFile(resolvedOut)).digest("hex").slice(0, 16);
  const imageId = `alpine-git-${digest}`;
  const header = buildDistroHeader(info.size, imageId);
  const fh = await open(resolvedOut, "r+");
  try {
    const existing = new Uint8Array(128);
    await fh.read(existing, 0, 128, 0);
    assert.ok(existing.every((b) => b === 0), "expected empty EROFS boot sector before writing KWDISTRO header");
    await fh.write(header, 0, header.length, 0);
  } finally {
    await fh.close();
  }

  const parsed = readDistroHeader(header, info.size);
  assert.equal(parsed?.distro, "alpine");
  assert.equal(parsed?.image, imageId);
  const probed = probeDistro((await readFile(resolvedOut)).subarray(0, 4096));
  assert.equal(probed?.fs, "erofs");
  assert.equal(probed?.label, "kwroot");

  // Verify the final image, offline and as the same unprivileged user that
  // runs the demo. Exercise both PATH and the bundled standard library.
  const verifyVm = await createKernel({ distro: resolvedOut, worker: false, memoryMiB: 1024 });
  try {
    const check = await verifyVm.exec(
      "sh",
      [
        "-euc",
        'git --version && test "$(git config --get user.name)" = "minecode demo" && test -w /home/user && ! command -v rg',
      ],
      { user: "user" },
    );
    assert.equal(check.exitCode, 0, check.stderr);
    const version = await verifyVm.exec("zig", ["version"], { user: "user" });
    assert.equal(version.exitCode, 0, version.stderr);
    assert.equal(version.stdout.trim(), zigVersion);
    const node = await verifyVm.exec("node", ["-e", "console.log(process.version, process.platform, process.arch)"], { user: "user" });
    assert.equal(node.exitCode, 0, node.stderr);
    assert.match(node.stdout, /^v24\.\d+\.\d+ linux arm64\s*$/);
    const zls = await verifyVm.exec("zls", ["--version"], { user: "user" });
    assert.equal(zls.exitCode, 0, zls.stderr);
    assert.equal(zls.stdout.trim(), zlsVersion);
    const compile = await verifyVm.exec(
      "sh",
      [
        "-euc",
        [
          'cd "$(mktemp -d)"',
          String.raw`printf '%s\n' 'const std = @import("std"); pub fn main() void { std.debug.print("zig toolchain ready\n", .{}); }' > hello.zig`,
          // Keep compiler memory usage bounded in the 1 GiB demo guest.
          "zig build-exe -j1 -target aarch64-linux-musl -O ReleaseSmall hello.zig",
          "./hello",
        ].join("\n"),
      ],
      { user: "user" },
    );
    assert.equal(compile.exitCode, 0, compile.stderr);
    assert.match(compile.stderr, /zig toolchain ready/);
    console.log(`guest Zig ${version.stdout.trim()} compiled and ran a program offline; Node ${node.stdout.trim()}, ZLS ${zls.stdout.trim()}`);
    console.log(`built ${resolvedOut} (${(info.size / (1024 * 1024)).toFixed(2)} MiB, ${alg}, ${check.stdout.trim().replace(/\n/g, ", ")})`);
  } finally {
    await verifyVm.stop();
  }
} finally {
  await rm(workDir, { recursive: true, force: true });
}
