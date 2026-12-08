import { spawnSync } from "node:child_process";

export function runMkfsErofs(output, tarPath, executable = "mkfs.erofs") {
  // Prefer zstd, falling back to lz4hc for older erofs-utils releases.
  for (const alg of ["zstd", "lz4hc"]) {
    // The full Zig distribution has thousands of files. Never buffer mkfs's
    // per-file progress in spawnSync: hitting maxBuffer kills the child.
    // Keep real diagnostics on stderr and suppress ordinary progress.
    const res = spawnSync(executable, ["-d0", "-L", "kwroot", `-z${alg}`, "--tar=f", output, tarPath], {
      stdio: ["ignore", "ignore", "inherit"],
    });
    if (res.error?.code === "ENOENT") {
      throw new Error("mkfs.erofs not found in PATH (install erofs-utils)", { cause: res.error });
    }
    if (res.error) throw res.error;
    if (res.signal) throw new Error(`mkfs.erofs terminated by ${res.signal}`);
    if (res.status === 0) return alg;
    if (alg === "lz4hc") throw new Error(`mkfs.erofs failed (exit ${res.status})`);
  }
  throw new Error("mkfs.erofs failed");
}
