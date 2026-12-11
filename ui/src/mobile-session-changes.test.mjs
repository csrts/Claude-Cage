import test from "node:test";
import assert from "node:assert/strict";
import {
  changeForTool, changesRefreshKey, changesTotals, diffRows, fileWithoutContent, formatTokens, hostFeatures, hostState,
  quotaPercent, quotaTone, resetTime, sessionTokens, turnChanges,
} from "./mobile-cli/session-changes.mjs";

test("token counts read like 31.2k", () => {
  assert.equal(formatTokens(0), "0");
  assert.equal(formatTokens(950), "950");
  assert.equal(formatTokens(1000), "1k");
  assert.equal(formatTokens(31234), "31.2k");
  assert.equal(formatTokens(99960), "100k");
  assert.equal(formatTokens(312345), "312k");
  assert.equal(formatTokens(999600), "1M");
  assert.equal(formatTokens(1234567), "1.2M");
  assert.equal(formatTokens(undefined), "0");
  assert.equal(sessionTokens({ input: 12345, output: 6789, cache_read: 100000 }), 19134);
  assert.equal(sessionTokens({ input: 5 }), 5);
  assert.equal(sessionTokens(undefined), null);
});

test("the quota bar turns amber above 80% and red above 95%", () => {
  assert.equal(quotaTone(38), "ok");
  assert.equal(quotaTone(80), "ok");
  assert.equal(quotaTone(80.5), "warn");
  assert.equal(quotaTone(95), "warn");
  assert.equal(quotaTone(95.1), "error");
  assert.equal(quotaPercent(42.5), 43);
  assert.equal(quotaPercent(130), 100);
  assert.equal(quotaPercent(undefined), 0);
  const now = new Date(2026, 11, 11, 9, 0).valueOf();
  assert.equal(resetTime(new Date(2026, 11, 11, 14, 0).toISOString(), now), "14:00");
  assert.match(resetTime(new Date(2026, 11, 15, 8, 5).toISOString(), now), /12.*15.*08:05/);
  assert.equal(resetTime("", now), "");
});

test("host state and capability flags", () => {
  assert.deepEqual(hostFeatures({ uploads: true, changes: true, usage: true, states: true }), { changes: true, usage: true, states: true });
  assert.deepEqual(hostFeatures({ uploads: true }), { changes: false, usage: false, states: false });
  assert.equal(hostState({ state: "waiting" }), "waiting");
  assert.equal(hostState({ state: "paused" }), null);
  assert.equal(hostState({ paused: true }), null);
});

test("changes are fetched again once a turn settles", () => {
  assert.equal(changesRefreshKey({ state: "running", state_since: "a" }), "");
  assert.equal(changesRefreshKey({ state: "done", state_since: "a" }), "done|a");
  assert.equal(changesRefreshKey({ state: "waiting", state_since: "b" }), "waiting|b");
  assert.equal(changesRefreshKey({ state: "idle" }), "idle|");
  assert.equal(changesRefreshKey({ turns: [{ id: "t", status: "running" }] }), "");
  assert.equal(changesRefreshKey({ turns: [{ id: "t", status: "running", approval: { id: "a" } }] }), "waiting|t|a");
  assert.equal(changesRefreshKey({ turns: [{ id: "t", status: "completed" }] }), "completed|t");
  assert.equal(changesRefreshKey(null), "");
});

const file = {
  path: "src/LoginForm.tsx", added: 2, removed: 1, binary: false, truncated: false,
  hunks: [
    { old_start: 41, new_start: 41, lines: [
      { kind: "context", old: 41, new: 41, text: "  return (" },
      { kind: "del", old: 42, new: null, text: "    <div style={{width: 320}}>" },
      { kind: "add", old: null, new: 42, text: "    <div className=\"login-actions\">" },
    ] },
    { old_start: 70, new_start: 70, lines: [{ kind: "add", old: null, new: 70, text: "x" }] },
    { old_start: null, new_start: null, lines: [{ kind: "add", old: null, new: null, text: "y" }, { kind: "weird", text: "z" }] },
  ],
};

test("diff rows carry numbers, signs and hunk separators", () => {
  assert.deepEqual(diffRows(file), [
    { kind: "context", number: 41, sign: "", text: "  return (" },
    { kind: "del", number: 42, sign: "−", text: "    <div style={{width: 320}}>" },
    { kind: "add", number: 42, sign: "+", text: "    <div className=\"login-actions\">" },
    { kind: "gap", hidden: 27 },
    { kind: "add", number: 70, sign: "+", text: "x" },
    { kind: "gap", hidden: null },
    { kind: "add", number: null, sign: "+", text: "y" },
    { kind: "context", number: null, sign: "", text: "z" },
  ]);
  assert.equal(fileWithoutContent(file), false);
  assert.equal(fileWithoutContent({ path: "logo.png", binary: true, hunks: [] }), true);
  assert.equal(fileWithoutContent({ path: "big.json", truncated: true, hunks: [] }), true);
  assert.deepEqual(diffRows({ hunks: [{ lines: [] }] }), []);
});

test("Edit and Write rows find their file in the changes", () => {
  const changes = { files: [file, { path: "LoginForm.tsx", added: 1, removed: 0, hunks: [] }, { path: "src/login.css", added: 17, removed: 3 }], added: 20, removed: 4 };
  assert.deepEqual(changesTotals(changes), { files: 3, added: 20, removed: 4 });
  assert.deepEqual(changesTotals(null), { files: 0, added: 0, removed: 0 });
  assert.equal(changeForTool(changes, { name: "Edit", detail: "/Users/me/web/src/LoginForm.tsx", status: "completed" }), file);
  assert.equal(changeForTool(changes, { name: "Write", detail: "/Users/me/web/LoginForm.tsx" }).path, "LoginForm.tsx");
  assert.equal(changeForTool(changes, { name: "Edit", detail: "/x/src/LoginForm.tsx", status: "failed" }), null);
  assert.equal(changeForTool(changes, { name: "Read", detail: "/x/src/LoginForm.tsx" }), null);
  assert.equal(changeForTool(changes, { name: "Edit", detail: "/x/mysrc/login.css" }), null);
  assert.deepEqual(turnChanges(changes, [
    { name: "Edit", detail: "/w/src/login.css" }, { name: "Bash", detail: "npm test" },
    { name: "MultiEdit", detail: "/w/src/login.css" }, { name: "Edit", detail: "/w/src/LoginForm.tsx" },
  ]).map(f => f.path), ["src/login.css", "src/LoginForm.tsx"]);
});
