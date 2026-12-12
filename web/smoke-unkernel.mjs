// Exercise the staged native executable in the same guest as the browser.
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { createServer } from "node:http";
import { resolve } from "node:path";
import { pathToFileURL } from "node:url";
import { setTimeout as delay } from "node:timers/promises";

const [sdk, pages, zigVersion, zlsVersion, zigExtension] = process.argv.slice(2);
if (!sdk || !pages || !zigVersion || !zlsVersion || !zigExtension) throw new Error("Usage: node web/smoke-unkernel.mjs <unkernel/node.mjs> <pages-dir> <zig-version> <zls-version> <zig-extension.vsix>");
const { BaseDisk, createKernel } = await import(pathToFileURL(resolve(sdk)).href);
const { fetchDistroBase } = await import(pathToFileURL(resolve(pages, "distro.mjs")).href);
const { installWorkbench, MINECODE_PATH } = await import(pathToFileURL(resolve(pages, "workbench.mjs")).href);
const { DEFAULT_REPO, DEFAULT_WISP_URL, parseRepoSpec, resolveInitialFile, resolveWispUrl } = await import(
  pathToFileURL(resolve(pages, "repo.mjs")).href
);

// Verify URL parameter parsing for Wisp, GitHub repos, and initial files.
assert.equal(resolveWispUrl(new URLSearchParams()), DEFAULT_WISP_URL);
assert.equal(resolveWispUrl(new URLSearchParams("net=0")), null);
assert.equal(resolveWispUrl(new URLSearchParams("wisp=0")), null);
assert.equal(resolveWispUrl(new URLSearchParams("wisp=wss://proxy.example/wisp/")), "wss://proxy.example/wisp/");
assert.deepEqual(parseRepoSpec(new URLSearchParams()), {
  url: `https://github.com/${DEFAULT_REPO}.git`,
  branch: null,
  label: DEFAULT_REPO,
});
assert.deepEqual(parseRepoSpec(new URLSearchParams("repo=colinhacks/zod@main")), {
  url: "https://github.com/colinhacks/zod.git",
  branch: "main",
  label: "colinhacks/zod@main",
});
assert.deepEqual(parseRepoSpec(new URLSearchParams("repo=https://github.com/chendesheng/minecode/tree/main")), {
  url: "https://github.com/chendesheng/minecode.git",
  branch: "main",
  label: "chendesheng/minecode@main",
});
assert.equal(parseRepoSpec(new URLSearchParams("repo=0")), null);
assert.equal(parseRepoSpec(new URLSearchParams("repo=../evil")), null);
assert.equal(parseRepoSpec(new URLSearchParams("repo=owner/repo@--upload-pack=evil")), null);
assert.equal(resolveInitialFile(new URLSearchParams("file=src/main.zig")), "src/main.zig");
assert.equal(resolveInitialFile(new URLSearchParams("file=../etc/passwd")), null);

// Serve the exact staged image manifest and chunk assets. No HTTP ranges are
// needed, and the reader must reconstruct the same image for the guest.
const manifest = await readFile(resolve(pages, "alpine.json"));
const layout = JSON.parse(manifest);
const requests = [];
const server = createServer(async (request, response) => {
  requests.push({ url: request.url, range: request.headers.range });
  try {
    const asset = request.url === "/alpine.json" ? manifest :
      /^\/alpine\/[a-f0-9]{64}\.bin$/.test(request.url) ? await readFile(resolve(pages, request.url.slice(1))) : null;
    if (!asset) { response.writeHead(404).end(); return; }
    response.writeHead(200, { "Content-Length": asset.length });
    response.end(asset);
  } catch (error) {
    response.writeHead(500).end(String(error));
  }
});
await new Promise((ready) => server.listen(0, "127.0.0.1", ready));
let distro;
try {
  distro = new BaseDisk(await fetchDistroBase(`http://127.0.0.1:${server.address().port}/alpine.json`));
  assert.equal(requests.length, 1 + layout.chunks.length);
  assert.ok(requests.every(request => request.range === undefined));
  assert.equal(distro.size, layout.size);
} finally {
  await new Promise((done) => server.close(done));
}
const vm = await createKernel({
  distro,
  worker: false,
  memoryMiB: 1024,
  mounts: {
    "/mnt/host": {
      minecode: new Uint8Array(await readFile(resolve(pages, "minecode"))),
      "builtin-extensions.tar.gz": new Uint8Array(await readFile(resolve(pages, "builtin-extensions.tar.gz"))),
      "extension-host.tar.gz": new Uint8Array(await readFile(resolve(pages, "extension-host.tar.gz"))),
      "zig-extension.vsix": new Uint8Array(await readFile(resolve(zigExtension))),
      workspace: {
        "demo.ts": 'import { greet } from "./src/main";\nconsole.log(greet("minecode"));\n',
        src: { "main.ts": 'export function greet(name: string) { return name; }\n' },
        "README.md": "# minecode demo\n",
        "pages.yml": "name: Pages\n",
        "probe.zig": "pub const Demo = struct {\n    startLineNumber: usize,\n};\npub fn main() void {}\n",
        "package.json": '{"name":"minecode-unkernel-demo","private":true}',
      },
    },
  },
});

try {
  const gitCheck = await vm.exec("git", ["--version"], { user: "user" });
  assert.equal(gitCheck.exitCode, 0, `expected git in Alpine image: ${gitCheck.stderr}`);
  assert.match(gitCheck.stdout, /^git version /);

  const zigCheck = await vm.exec("zig", ["version"], { user: "user" });
  assert.equal(zigCheck.exitCode, 0, `expected Zig on the guest PATH: ${zigCheck.stderr}`);
  assert.equal(zigCheck.stdout.trim(), zigVersion);
  const nodeCheck = await vm.exec("node", ["-e", "console.log(process.version, process.platform, process.arch)"], { user: "user" });
  assert.equal(nodeCheck.exitCode, 0, nodeCheck.stderr);
  assert.match(nodeCheck.stdout, /^v24\.\d+\.\d+ linux arm64\s*$/);
  const zlsCheck = await vm.exec("zls", ["--version"], { user: "user" });
  assert.equal(zlsCheck.exitCode, 0, zlsCheck.stderr);
  assert.equal(zlsCheck.stdout.trim(), zlsVersion);

  const rgCheck = await vm.exec("sh", ["-c", "! command -v rg"], { user: "user" });
  assert.equal(rgCheck.exitCode, 0, "ripgrep must not be installed in the demo image");

  await installWorkbench(vm);
  const install = await vm.exec(
    "sh",
    [
      "-euc",
      [
        "cp -r /mnt/host/workspace /home/user/workspace",
        "cd /home/user/workspace",
        "git init -q",
        "git add .",
        'git commit -q -m "Initial commit"',
        'printf "\\n// local change\\n" >> demo.ts',
      ].join("\n"),
    ],
    { user: "user" },
  );
  assert.equal(install.exitCode, 0, install.stderr);

  const pty = await vm.spawn(MINECODE_PATH, ["--user-data-dir", "/home/user/.minecode", "/home/user/workspace", "/home/user/workspace/README.md"], {
    cols: 140, rows: 40, cwd: "/home/user", user: "user",
  });
  let output = "";
  const decoder = new TextDecoder();
  let outputError;
  const drain = pty.output.pipeTo(new WritableStream({
    write(chunk) { output = (output + decoder.decode(chunk, { stream: true })).slice(-262144); },
  })).catch((error) => { outputError = error; });
  try {
    // Allow for a slower runner, but fail immediately if the process dies.
    const deadline = Date.now() + 30000;
    while (!output.includes("demo.ts") && Date.now() < deadline) {
      const earlyExit = await Promise.race([pty.ended, delay(100, null)]);
      assert.equal(earlyExit, null, `minecode exited during startup: ${JSON.stringify(earlyExit)}`);
    }
    assert.match(output, /demo\.ts/);
    // Do not accept a first frame alone: worker completions (including Git status) can crash later.
    const earlyExit = await Promise.race([pty.ended, delay(5000, null)]);
    assert.equal(earlyExit, null, `minecode exited during startup: ${JSON.stringify(earlyExit)}`);
    assert.doesNotMatch(output, /Source Control disabled/);
    // The Seti theme must be discovered from the installed extension catalog,
    // not silently replaced by the generic file glyph (U+F15B).
    const rendered = output.replace(/\x1b\[[0-?]*[ -/]*[@-~]/g, "");
    assert.match(rendered, /\uE628 +demo\.ts/, "expected Seti TypeScript icon");
    assert.match(rendered, /\uE66A +README\.md/, "expected Seti README icon");
    assert.match(rendered, /\uE6A8 +pages\.yml/, "expected Seti YAML icon");
    // Start with no Zig extension, then install it through the running workbench
    // as a demo visitor would. The local VSIX keeps this test independent of networking.
    const screen = () => output.replace(/\x1b\[[0-?]*[ -/]*[@-~]/g, "");
    async function waitFor(description, predicate, timeout = 15000) {
      const deadline = Date.now() + timeout;
      do {
        if (await predicate()) return;
        const stopped = await Promise.race([pty.ended, delay(500, null)]);
        assert.equal(stopped, null, `minecode exited while waiting for ${description}: ${JSON.stringify(stopped)}`);
      } while (Date.now() < deadline);
      assert.fail(`timed out waiting for ${description}: ${screen().slice(-2000)}`);
    }
    const mainLog = async () => (await vm.exec("cat", ["/home/user/.minecode/logs/main.log"], { user: "user" })).stdout;
    const processes = async () => (await vm.exec("ps", ["-o", "args"], { user: "user" })).stdout;
    await waitFor("extension host startup", async () => /startup: extension-host-ready=/.test(await mainLog()), 90000);
    assert.match(await mainLog(), /startup: first-frame=/);
    assert.doesNotMatch(await processes(), /^\/usr\/bin\/zls(?: |$)/m);
    output = "";
    await pty.write("\x1bp"); // Alt+P: command palette
    await delay(300);
    await pty.write("Install from VSIX");
    await waitFor("VSIX command", () => /Install from VSIX/i.test(screen()));
    await pty.write("\r");
    await waitFor("VSIX path prompt", () => /Path to extension VSIX package/i.test(screen()));
    await pty.write("/mnt/host/zig-extension.vsix");
    await pty.write("\r");
    await waitFor("installed Zig extension", async () => {
      const result = await vm.exec("sh", ["-c", "test -d /home/user/.minecode/extensions/ziglang.vscode-zig-0.7.0 || ls /home/user/.minecode/extensions 2>/dev/null | grep -q ziglang.vscode-zig"], { user: "user" });
      return result.exitCode === 0;
    }, 90000);
    output = "";
    await pty.write("\x10"); // Ctrl+P: Quick Open
    await waitFor("Quick Open history", () => /README\.md +recently opened/.test(screen()));
    await pty.write("probe.zig");
    // The input echoes the query while README.md can still be selected.
    // Wait for the async file result before accepting it.
    await waitFor("probe.zig in Quick Open results", () => /probe\.zig +file results\b/.test(screen()));
    await pty.write("\r");
    await waitFor("probe.zig editor contents", () => screen().includes("startLineNumber"));
    await waitFor("ZLS process after live installation", async () => /^\/usr\/bin\/zls(?: |$)/m.test(await processes()), 120000);
    await waitFor("ZLS semantic type highlighting", () => /\x1b\[38;2;78;201;176m(?:\x1b\[[0-9;]*m)*usize/.test(output), 120000);
    await pty.write("\x1bq"); // Alt+Q: verify input and a clean shutdown.
    assert.deepEqual(await Promise.race([pty.ended, delay(10000, "timeout")]), { type: "exit", code: 0 });
    await drain;
    if (outputError) throw outputError;
    console.log("unkernel demo rendered Seti file icons with Git active, installed the Zig extension while running and rendered ZLS semantic highlighting offline, and exited cleanly");
  } catch (error) {
    const log = await vm.exec("cat", ["/home/user/.minecode/logs/main.log"], { user: "user" });
    const hostLog = await vm.exec("cat", ["/home/user/.minecode/logs/extension-host.log"], { user: "user" });
    console.error(log.stdout, hostLog.stdout, (await vm.exec("sh", ["-c", "dmesg | tail -15"])).stdout);
    throw error;
  } finally {
    await pty.close();
  }
} finally {
  await vm.stop();
}
