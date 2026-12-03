// The Alpine image is small enough to fetch in one ordinary HTTP request.
// Revalidate the complete image through the browser's HTTP cache instead of
// mixing cached byte ranges from different GitHub Pages deployments.
export async function fetchDistroBase(url) {
  const response = await fetch(url, { cache: "no-cache" });
  if (response.status !== 200) {
    throw new Error(`failed to fetch complete distro ${url}: ${response.status}`);
  }
  const bytes = new Uint8Array(await response.arrayBuffer());
  if (!bytes.length || bytes.length % 512 !== 0) {
    throw new Error(`invalid distro image length: ${bytes.length}`);
  }
  // unkernel's BaseDisk handles scatter reads and enforces read-only I/O.
  return {
    size: bytes.length,
    read(offset, length) { return bytes.subarray(offset, offset + length); },
  };
}
