// Pure helpers for the session "changes" and "usage" views
// (see .airbuild/host-api-b2.md). No DOM, no network: unit-tested in node.

export const hostStates = new Set(["running", "waiting", "done", "error", "idle"]);

// The host's state when it reports one (capability "states"), else null.
export function hostState(session) {
  return hostStates.has(session?.state) ? session.state : null;
}

// Capability flags from GET /projects. A missing flag means an older host.
export function hostFeatures(catalog) {
  return { changes: catalog?.changes === true, usage: catalog?.usage === true, states: catalog?.states === true };
}

// When this key changes (and is not empty) the changes list is fetched again:
// a turn has settled (done / waiting for approval / idle / failed).
export function changesRefreshKey(session) {
  if (!session) return "";
  const state = hostState(session);
  if (state) return state === "running" ? "" : state + "|" + (session.state_since || "");
  const last = session.turns?.at(-1);
  if (!last) return "idle";
  if (last.status === "running" && last.approval) return "waiting|" + last.id + "|" + (last.approval.id || "");
  return ["queued", "running", "stopping"].includes(last.status) ? "" : last.status + "|" + last.id;
}

const trimZero = text => text.replace(/\.0$/, "");

// 950 → "950", 31234 → "31.2k", 312345 → "312k", 1234567 → "1.2M".
export function formatTokens(value) {
  const n = Number.isFinite(value) && value > 0 ? value : 0;
  if (n < 1000) return String(Math.round(n));
  const k = n / 1000;
  if (k < 99.95) return trimZero(k.toFixed(1)) + "k";
  if (k < 999.5) return Math.round(k) + "k";
  const m = n / 1e6;
  return (m < 99.95 ? trimZero(m.toFixed(1)) : String(Math.round(m))) + "M";
}

// input + output tokens of session.usage, or null when the host has none.
export function sessionTokens(usage) {
  if (!usage || typeof usage !== "object") return null;
  const count = value => Number.isFinite(value) && value > 0 ? value : 0;
  return count(usage.input) + count(usage.output);
}

// Bar colour of the account quota: green, amber above 80 %, error above 95 %.
export function quotaTone(percentage) {
  return percentage > 95 ? "error" : percentage > 80 ? "warn" : "ok";
}

export function quotaPercent(percentage) {
  return Number.isFinite(percentage) ? Math.min(100, Math.max(0, Math.round(percentage))) : 0;
}

// "14:00" on the same local day, otherwise with the date.
export function resetTime(iso, now = Date.now(), locale = "zh-CN") {
  const date = new Date(iso);
  if (!iso || Number.isNaN(date.valueOf())) return "";
  const today = new Date(now);
  const sameDay = date.toDateString() === today.toDateString();
  const options = sameDay ? { hour: "2-digit", minute: "2-digit", hour12: false }
    : { month: "numeric", day: "numeric", hour: "2-digit", minute: "2-digit", hour12: false };
  return new Intl.DateTimeFormat(locale, options).format(date);
}

const lineKinds = new Set(["add", "del", "context"]);
const signs = { add: "+", del: "−", context: "" };
const number = value => Number.isInteger(value) ? value : null;
function lastNew(hunk) {
  for (let i = hunk.lines.length - 1; i >= 0; i--) if (number(hunk.lines[i].new) !== null) return hunk.lines[i].new;
  return null;
}
function firstNew(hunk) {
  for (const line of hunk.lines) if (number(line.new) !== null) return line.new;
  return null;
}

// Display rows of one file: {kind:"add"|"del"|"context", number, sign, text}
// and {kind:"gap", hidden} between hunks (hidden = unchanged lines skipped, when known).
export function diffRows(file) {
  const rows = [];
  const hunks = Array.isArray(file?.hunks) ? file.hunks.filter(h => Array.isArray(h?.lines) && h.lines.length) : [];
  hunks.forEach((hunk, index) => {
    if (index > 0) {
      const end = lastNew(hunks[index - 1]), start = firstNew(hunk);
      const hidden = end !== null && start !== null && start - end - 1 > 0 ? start - end - 1 : null;
      rows.push({ kind: "gap", hidden });
    }
    for (const line of hunk.lines) {
      const kind = lineKinds.has(line.kind) ? line.kind : "context";
      rows.push({ kind, number: kind === "del" ? number(line.old) : number(line.new) ?? number(line.old), sign: signs[kind], text: String(line.text ?? "") });
    }
  });
  return rows;
}

// A file shows "modified" only: binary, too big, or without any hunk.
export function fileWithoutContent(file) {
  return Boolean(file?.binary || file?.truncated || !diffRows(file).length);
}

export function changesTotals(changes) {
  const files = Array.isArray(changes?.files) ? changes.files : [];
  return { files: files.length, added: Number(changes?.added) || 0, removed: Number(changes?.removed) || 0 };
}

const editTools = new Set(["Edit", "MultiEdit", "Write", "NotebookEdit"]);

// The changed file an Edit/Write tool row refers to. Tool details carry the
// absolute path, change paths are relative to the project root.
export function changeForTool(changes, tool) {
  if (!editTools.has(tool?.name) || tool.status === "failed" || typeof tool.detail !== "string" || !tool.detail) return null;
  const detail = tool.detail.trim().replace(/\\/g, "/");
  let best = null;
  for (const file of changes?.files || []) {
    if (typeof file?.path !== "string" || !file.path) continue;
    if ((detail === file.path || detail.endsWith("/" + file.path)) && (!best || file.path.length > best.path.length)) best = file;
  }
  return best;
}

// One row per changed file in a turn, in tool order.
export function turnChanges(changes, tools) {
  const seen = new Set();
  const files = [];
  for (const tool of tools || []) {
    const file = changeForTool(changes, tool);
    if (file && !seen.has(file.path)) { seen.add(file.path); files.push(file); }
  }
  return files;
}
