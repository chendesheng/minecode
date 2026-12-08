// Split a verified EROFS image into ordinary HTTP assets, each independently
// cacheable by content hash. The browser never downloads a large monolithic body.
import { createHash } from "node:crypto";
import { mkdir, open, writeFile } from "node:fs/promises";
import { dirname, join, resolve } from "node:path";
import { pathToFileURL } from "node:url";

export async function splitDistro(image, manifest, chunkSize = 8 * 1024 * 1024) {
  if (!Number.isSafeInteger(chunkSize) || chunkSize <= 0 || chunkSize % 512) throw new Error("Invalid image chunk size");
  const input = await open(image, "r");
  try {
    const { size } = await input.stat();
    if (!Number.isSafeInteger(size) || size <= 0 || size % 512) throw new Error(`Invalid image length: ${size}`);
    const directory = join(dirname(manifest), "alpine");
    await mkdir(directory, { recursive: true });
    const chunks = [];
    for (let offset = 0; offset < size; offset += chunkSize) {
      const buffer = Buffer.allocUnsafe(Math.min(chunkSize, size - offset));
      let position = 0;
      while (position < buffer.length) {
        const { bytesRead } = await input.read(buffer, position, buffer.length - position, offset + position);
        if (!bytesRead) throw new Error("Unexpected end of image");
        position += bytesRead;
      }
      const hash = createHash("sha256").update(buffer).digest("hex");
      await writeFile(join(directory, `${hash}.bin`), buffer);
      chunks.push(hash);
    }
    await writeFile(manifest, `${JSON.stringify({ size, chunkSize, chunks })}\n`);
  } finally {
    await input.close();
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
  const [, , image, manifest] = process.argv;
  if (!image || !manifest) throw new Error("Usage: node web/split-distro.mjs <image.erofs> <manifest.json>");
  await splitDistro(image, manifest);
}
