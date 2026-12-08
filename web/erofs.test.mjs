import assert from "node:assert/strict";
import { chmod, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { runMkfsErofs } from "./erofs.mjs";

test("image packing does not kill a chatty mkfs process at the default output buffer limit", async () => {
  const dir = await mkdtemp(join(tmpdir(), "minecode-mkfs-"));
  try {
    const executable = join(dir, "mkfs.erofs");
    const image = join(dir, "alpine.erofs");
    await writeFile(executable, '#!/usr/bin/env node\nconst fs = require("node:fs");\nfs.writeSync(1, "progress ".repeat(250000));\nfs.writeFileSync(process.argv.at(-2), "image");\n');
    await chmod(executable, 0o755);
    assert.equal(runMkfsErofs(image, join(dir, "rootfs.tar"), executable), "zstd");
    assert.equal(await readFile(image, "utf8"), "image");
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});
