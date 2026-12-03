// URL parameter parsing for the browser demo's Wisp proxy and Git repository.

export const DEFAULT_WISP_URL = "wss://github-wisp.ichendesheng.workers.dev/";
export const DEFAULT_REPO = "chendesheng/minecode";

const DISABLED_VALUES = new Set(["0", "false", "off", "none"]);
const SEGMENT_RE = /^[A-Za-z0-9_.-]+$/;

function isSafeSegment(value) {
  return SEGMENT_RE.test(value) && value !== "." && value !== ".." && !value.startsWith("-");
}

function isSafeRef(value) {
  return (
    value.length > 0 &&
    value.length <= 200 &&
    !value.startsWith("-") &&
    !/[\s~^:?*[\\\x00-\x1f\x7f]/.test(value) &&
    !value.includes("..")
  );
}

export function resolveWispUrl(params) {
  const net = params.get("net")?.trim().toLowerCase();
  if (net && DISABLED_VALUES.has(net)) return null;

  const raw = params.get("wisp")?.trim();
  if (!raw) return DEFAULT_WISP_URL;
  if (DISABLED_VALUES.has(raw.toLowerCase())) return null;

  try {
    const parsed = new URL(raw);
    if (parsed.protocol !== "wss:" && parsed.protocol !== "ws:") return DEFAULT_WISP_URL;
    return parsed.href;
  } catch {
    return DEFAULT_WISP_URL;
  }
}

export function parseRepoSpec(params) {
  const rawParam = params.get("repo");
  const raw = (rawParam === null ? DEFAULT_REPO : rawParam).trim();
  if (!raw || DISABLED_VALUES.has(raw.toLowerCase())) return null;

  // Shorthand: owner/repo or owner/repo@branch
  if (!raw.includes("://")) {
    const at = raw.indexOf("@");
    const slug = at >= 0 ? raw.slice(0, at) : raw;
    const branch = at >= 0 ? raw.slice(at + 1).trim() : null;
    const parts = slug.replace(/\.git$/, "").split("/");
    if (parts.length !== 2) return null;
    const [owner, name] = parts;
    if (!isSafeSegment(owner) || !isSafeSegment(name)) return null;
    if (branch !== null && !isSafeRef(branch)) return null;
    return {
      url: `https://github.com/${owner}/${name}.git`,
      branch,
      label: branch ? `${owner}/${name}@${branch}` : `${owner}/${name}`,
    };
  }

  // Full HTTPS URL, e.g. https://github.com/owner/repo or .../tree/branch
  try {
    const parsed = new URL(raw);
    if (parsed.protocol !== "https:") return null;
    if (parsed.username || parsed.password) return null;
    const segments = parsed.pathname.split("/").filter(Boolean);
    if (segments.length < 2) return null;

    if (parsed.hostname === "github.com") {
      const owner = segments[0];
      const name = segments[1].replace(/\.git$/, "");
      if (!isSafeSegment(owner) || !isSafeSegment(name)) return null;
      let branch = null;
      if (segments.length >= 4 && segments[2] === "tree") {
        branch = decodeURIComponent(segments.slice(3).join("/"));
        if (!isSafeRef(branch)) return null;
      }
      return {
        url: `https://github.com/${owner}/${name}.git`,
        branch,
        label: branch ? `${owner}/${name}@${branch}` : `${owner}/${name}`,
      };
    }

    const href = parsed.href;
    const label = `${parsed.hostname}/${segments.slice(0, 2).join("/").replace(/\.git$/, "")}`;
    return { url: href, branch: null, label };
  } catch {
    return null;
  }
}

export function resolveInitialFile(params) {
  const raw = params.get("file")?.trim();
  if (!raw) return null;
  const normalized = raw.replace(/^\/+/, "");
  if (!normalized || normalized.startsWith("-")) return null;
  if (/[\x00-\x1f\x7f]/.test(normalized)) return null;
  const parts = normalized.split("/");
  if (parts.some((p) => p === "" || p === "." || p === "..")) return null;
  return normalized;
}
