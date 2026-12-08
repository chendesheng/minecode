import assert from "node:assert/strict";
import { mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { fetchAssetBytes, fetchDistroBase } from "./distro.mjs";
import { splitDistro } from "./split-distro.mjs";

// The staged image is exactly what the browser sees: small immutable files,
// no Range requests, and a revalidated manifest at the Pages project path.
test("chunked image survives a failed fetch and corrupt response without mixing versions", async () => {
  const dir = await mkdtemp(join(tmpdir(), "minecode-disk-"));
  try {
    const bytes = Buffer.alloc(5 * 512);
    for (let sector = 0; sector < 5; sector++) bytes.fill(sector + 1, sector * 512, (sector + 1) * 512);
    const source = join(dir, "alpine.erofs");
    const manifestPath = join(dir, "alpine.json");
    await writeFile(source, bytes);
    await splitDistro(source, manifestPath, 1024);
    const manifest = JSON.parse(await readFile(manifestPath, "utf8"));
    assert.equal(manifest.size, bytes.length);
    assert.equal(manifest.chunks.length, 3);
    const requests = new Map();
    const progress = [];
    const disk = await fetchDistroBase("https://example.com/minecode/alpine.json", {
      retryDelay: 0,
      onProgress: (downloaded, total) => progress.push([downloaded, total]),
      fetcher: async (url, options) => {
        const path = new URL(url).pathname;
        assert.ok(path.startsWith("/minecode/"));
        assert.equal(options.headers, undefined);
        const count = (requests.get(path) ?? 0) + 1;
        requests.set(path, count);
        const file = path.slice("/minecode/".length);
        if (file.endsWith(`${manifest.chunks[0]}.bin`)) {
          if (count === 1) throw new TypeError("Load failed");
          if (count === 2) return new Response(Buffer.alloc(1024)); // right length, wrong bytes
        }
        return new Response(await readFile(join(dir, file)));
      },
    });
    assert.equal(disk.size, bytes.length);
    assert.deepEqual(Buffer.from(disk.read(0, bytes.length)), bytes);
    assert.deepEqual(Buffer.from(disk.read(1000, 1200)), bytes.subarray(1000, 2200));
    assert.deepEqual(Buffer.from(disk.read(2500, 512)), bytes.subarray(2500));
    assert.equal(disk.read(bytes.length, 512).length, 0);
    assert.equal(requests.get(`/minecode/alpine/${manifest.chunks[0]}.bin`), 3);
    assert.equal(requests.get("/minecode/alpine.json"), 1);
    assert.deepEqual(progress[0], [0, bytes.length]);
    assert.deepEqual(progress.at(-1), [bytes.length, bytes.length]);
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});

test("failed response body is retried and reports the exact asset if exhausted", async () => {
  const url = "https://example.com/minecode/alpine/chunk.bin";
  let calls = 0;
  await assert.rejects(fetchAssetBytes(url, {
    retryDelay: 0,
    fetcher: async () => {
      calls++;
      return { status: 200, arrayBuffer: async () => { throw new TypeError("Load failed"); } };
    },
  }), /Failed to download .*chunk\.bin: Load failed/);
  assert.equal(calls, 3);
});
