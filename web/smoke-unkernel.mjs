// Exercise the staged native executable in the same guest as the browser.
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { createServer } from "node:http";
import { resolve } from "node:path";
import { pathToFileURL } from "node:url";
import { setTimeout as delay } from "node:timers/promises";

const [sdk, pages] = process.argv.slice(2);
if (!sdk || !pages) throw new Error("Usage: node web/smoke-unkernel.mjs <unkernel/node.mjs> <pages-dir>");
const { BaseDisk, createKernel } = await import(pathToFileURL(resolve(sdk)).href);
const { fetchDistroBase } = await import(pathToFileURL(resolve(pages, "distro.mjs")).href);
// Model a server that returns a complete 200 response even for a Range
// request, as GitHub Pages does when a previous ETag no longer matches.
const image = await readFile(resolve(pages, "alpine.erofs"));
const requests = [];
const server = createServer((request, response) => {
  requests.push(request.headers);
  response.writeHead(200, { "Content-Length": image.length, ETag: '"new-release"' });
  response.end(image);
});
await new Promise((ready) => server.listen(0, "127.0.0.1", ready));
let distro;
try {
  distro = new BaseDisk(await fetchDistroBase(`http://127.0.0.1:${server.address().port}/alpine.erofs`));
  assert.equal(requests.length, 1);
  assert.equal(requests[0].range, undefined);
  assert.equal(distro.size, image.length);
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
      workspace: {
        "demo.ts": 'import { greet } from "./src/main";\nconsole.log(greet("minecode"));\n',
        src: { "main.ts": 'export function greet(name: string) { return name; }\n' },
        "README.md": "# minecode demo\n",
        "package.json": '{"name":"minecode-unkernel-demo","private":true}',
      },
    },
  },
});

try {
  const install = await vm.exec("sh", ["-c", "cp /mnt/host/minecode /home/user/minecode && chmod +x /home/user/minecode && cp -r /mnt/host/workspace /home/user/workspace"], { user: "user" });
  assert.equal(install.exitCode, 0, install.stderr);
  const pty = await vm.spawn("/home/user/minecode", ["--user-data-dir", "/home/user/.minecode", "/home/user/workspace", "/home/user/workspace/demo.ts"], {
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
    // Do not accept a first frame alone: worker completions can crash later.
    const earlyExit = await Promise.race([pty.ended, delay(5000, null)]);
    assert.equal(earlyExit, null, `minecode exited during startup: ${JSON.stringify(earlyExit)}`);
    const log = await vm.exec("cat", ["/home/user/.minecode/logs/main.log"], { user: "user" });
    assert.match(log.stdout, /startup: first-frame=/);
    await pty.write("\x11"); // Ctrl+Q: verify input and a clean shutdown.
    assert.deepEqual(await Promise.race([pty.ended, delay(10000, "timeout")]), { type: "exit", code: 0 });
    await drain;
    if (outputError) throw outputError;
    console.log("unkernel demo rendered demo.ts, stayed alive, and exited cleanly");
  } catch (error) {
    const log = await vm.exec("cat", ["/home/user/.minecode/logs/main.log"], { user: "user" });
    console.error(log.stdout, (await vm.exec("sh", ["-c", "dmesg | tail -15"])).stdout);
    throw error;
  } finally {
    await pty.close();
  }
} finally {
  await vm.stop();
}
