// Asset downloads must tolerate transient transport and response-body failures.
// The VM image is published as content-addressed chunks, avoiding both large
// individual fetches on mobile Safari and stale HTTP Range-cache validators.
export async function fetchAssetBytes(url, { cache = "no-cache", size, hash, attempts = 3, retryDelay = 500, fetcher = fetch } = {}) {
  let lastError;
  for (let attempt = 0; attempt < attempts; attempt++) {
    try {
      const response = await fetcher(url, { cache: attempt ? "reload" : cache });
      if (response.status !== 200) throw new Error(`HTTP ${response.status}`);
      const bytes = new Uint8Array(await response.arrayBuffer());
      if (size !== undefined && bytes.length !== size) throw new Error(`expected ${size} bytes, got ${bytes.length}`);
      if (hash !== undefined) {
        const digest = new Uint8Array(await crypto.subtle.digest("SHA-256", bytes));
        const actual = Array.from(digest, byte => byte.toString(16).padStart(2, "0")).join("");
        if (actual !== hash) throw new Error("SHA-256 mismatch");
      }
      return bytes;
    } catch (error) {
      lastError = error;
      if (attempt + 1 < attempts) await new Promise(resolve => setTimeout(resolve, retryDelay * 2 ** attempt));
    }
  }
  throw new Error(`Failed to download ${url}: ${lastError?.message ?? lastError}`, { cause: lastError });
}

export async function fetchDistroBase(url, { onProgress = () => {}, concurrency = 3, ...downloadOptions } = {}) {
  if (!Number.isSafeInteger(concurrency) || concurrency <= 0) throw new Error("Invalid distro download concurrency");
  const manifestUrl = new URL(url, globalThis.location?.href);
  const manifestBytes = await fetchAssetBytes(manifestUrl, downloadOptions);
  const { size, chunkSize, chunks: hashes } = JSON.parse(new TextDecoder().decode(manifestBytes));
  if (!Number.isSafeInteger(size) || size <= 0 || size % 512 ||
      !Number.isSafeInteger(chunkSize) || chunkSize <= 0 || chunkSize % 512 ||
      !Array.isArray(hashes) || hashes.length !== Math.ceil(size / chunkSize) ||
      hashes.some(hash => typeof hash !== "string" || !/^[a-f0-9]{64}$/.test(hash))) {
    throw new Error(`Invalid distro manifest: ${manifestUrl}`);
  }
  const chunks = new Array(hashes.length);
  let next = 0;
  let downloaded = 0;
  let failed = false;
  onProgress(downloaded, size);
  async function download() {
    while (!failed && next < chunks.length) {
      const index = next++;
      const hash = hashes[index];
      const length = Math.min(chunkSize, size - index * chunkSize);
      try {
        chunks[index] = await fetchAssetBytes(new URL(`alpine/${hash}.bin`, manifestUrl), {
          ...downloadOptions, cache: "force-cache", size: length, hash,
        });
      } catch (error) {
        failed = true;
        throw error;
      }
      if (failed) return;
      downloaded += length;
      onProgress(downloaded, size);
    }
  }
  await Promise.all(Array.from({ length: Math.min(concurrency, chunks.length) }, download));
  // BaseDisk expects random reads. Single-chunk reads are zero-copy; only a
  // read crossing chunk boundaries needs a small contiguous result buffer.
  return {
    size,
    read(offset, length) {
      const end = Math.min(size, offset + length);
      if (end <= offset) return new Uint8Array();
      const index = Math.floor(offset / chunkSize);
      const local = offset % chunkSize;
      if (local + end - offset <= chunks[index].length) return chunks[index].subarray(local, local + end - offset);
      const result = new Uint8Array(end - offset);
      for (let pos = offset; pos < end;) {
        const chunk = chunks[Math.floor(pos / chunkSize)];
        const start = pos % chunkSize;
        const part = chunk.subarray(start, start + end - pos);
        result.set(part, pos - offset);
        pos += part.length;
      }
      return result;
    },
  };
}
