#!/usr/bin/env node
// Builds an Alpine aarch64 EROFS image for the browser demo with `git` and
// `ripgrep` (`rg`) preinstalled.
//
// Boots the stock unkernel Alpine image with host networking, installs `git`
// and `ripgrep` via `apk`, exports a clean overlay of only the distro rootfs
// plus the apk upperdir (excluding unkernel's runtime `/kw/layer` and virtual
// filesystems) as a tarball, repacks it with `mkfs.erofs -L kwroot --tar=f`,
// stamps the KWDISTRO header, and verifies that the resulting image boots and
// runs `git --version` and `rg --version`.

import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { mkdtemp, open, readFile, rm, stat } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { pathToFileURL } from "node:url";

const [sdk, baseDistro, outPath] = process.argv.slice(2);
if (!sdk || !baseDistro || !outPath) {
  console.error("Usage: node web/build-alpine-git.mjs <unkernel/node.mjs> <base-alpine.erofs> <output.erofs>");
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

try {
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
          'community="$(sed -n \'s|/main$|/community|p\' /etc/apk/repositories | head -n 1)"',
          'apk add --no-cache -X "$community" git ripgrep',
          'git config --system user.name "minecode demo"',
          'git config --system user.email "demo@minecode.local"',
          "git config --system init.defaultBranch main",
          "git config --system advice.detachedHead false",
          "rm -f /run/kw-lower/kw/tmp/upper/etc/resolv.conf",
          "mkdir -p /tmp/merged",
          "mount -t overlay overlay -o lowerdir=/run/kw-lower/kw/tmp/upper:/run/kw-lower/kw/distro /tmp/merged",
          "tar -C /tmp/merged -cf /mnt/out/rootfs.tar .",
          "umount /tmp/merged",
          "git --version",
          "rg --version | head -n 1",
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

  // Verify the built image boots cleanly, preserves user ownership, and has working `git` and `rg`.
  const verifyVm = await createKernel({ distro: resolvedOut, worker: false });
  try {
    const check = await verifyVm.exec(
      "sh",
      [
        "-euc",
        'git --version && rg --version | head -n 1 && test "$(git config --get user.name)" = "minecode demo" && test -w /home/user',
      ],
      { user: "user" },
    );
    assert.equal(check.exitCode, 0, check.stderr);
    console.log(`built ${resolvedOut} (${(info.size / (1024 * 1024)).toFixed(2)} MiB, ${alg}, ${check.stdout.trim().replace(/\n/g, ", ")})`);
  } finally {
    await verifyVm.stop();
  }
} finally {
  await rm(workDir, { recursive: true, force: true });
}
