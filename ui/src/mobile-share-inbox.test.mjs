import test from "node:test";
import assert from "node:assert/strict";

globalThis.location = { pathname: "/" };

const {
  composeShareMessage, parseInboxLine, splitInboxMessage, uploadShareFile, prepareShareMessage,
  shareSentLabel, shareSnapshot, snapshotStatus, shareBridge, shareBridgeChunk,
  createShareOutgoing, forgetShareUploads,
} = await import("./mobile-cli/share-inbox.mjs");

test("a shared message is the caption, a blank line and one @path line per file", () => {
  assert.equal(composeShareMessage("  按这两张截图改  ", [".cage/inbox/0a1b2c3d-a.png", ".cage/inbox/11223344-b.pdf"]),
    "按这两张截图改\n\n@.cage/inbox/0a1b2c3d-a.png\n@.cage/inbox/11223344-b.pdf");
  assert.equal(composeShareMessage("", [".cage/inbox/0a1b2c3d-a.png"]), "@.cage/inbox/0a1b2c3d-a.png");
  assert.equal(composeShareMessage("https://example.com", []), "https://example.com");
  assert.equal(composeShareMessage(undefined, []), "");
});

test("inbox lines parse into attachments and strip the upload prefix", () => {
  assert.deepEqual(parseInboxLine("@.cage/inbox/0a1b2c3d-IMG_0001.PNG"),
    { path: ".cage/inbox/0a1b2c3d-IMG_0001.PNG", name: "IMG_0001.PNG", kind: "image", preview: true });
  assert.deepEqual(parseInboxLine("@.cage/inbox/deadbeef-photo.heic"),
    { path: ".cage/inbox/deadbeef-photo.heic", name: "photo.heic", kind: "image", preview: false });
  assert.equal(parseInboxLine("@.cage/inbox/0a1b2c3d-notes.txt").kind, "file");
  assert.equal(parseInboxLine("see @.cage/inbox/0a1b2c3d-a.png"), null);
  assert.equal(parseInboxLine("@.cage/inbox/a b.png"), null);
  assert.equal(parseInboxLine("@src/main.go"), null);
  assert.deepEqual(splitInboxMessage("caption\nline 2\n\n@.cage/inbox/0a1b2c3d-a.png\n@.cage/inbox/0a1b2c3d-b.zip"), [
    { type: "text", text: "caption\nline 2" },
    { type: "file", path: ".cage/inbox/0a1b2c3d-a.png", name: "a.png", kind: "image", preview: true },
    { type: "file", path: ".cage/inbox/0a1b2c3d-b.zip", name: "b.zip", kind: "file", preview: false },
  ]);
  assert.deepEqual(splitInboxMessage("plain"), [{ type: "text", text: "plain" }]);
});

function fakeHost(bytes, { chunkSize = 49152, missing = false } = {}) {
  const calls = [];
  let received = 0;
  const request = async (path, { body }) => {
    calls.push({ path, ...body, data: body.data && Buffer.from(body.data, "base64").length });
    if (missing) throw Object.assign(new Error("404 page not found"), { status: 404 });
    if (body.op === "start") return { upload_id: "up-1", chunk_size: chunkSize };
    if (body.op === "chunk") {
      assert.equal(body.offset, received);
      received += Buffer.from(body.data, "base64").length;
      return { upload_id: "up-1", received };
    }
    if (body.op === "finish") return { path: ".cage/inbox/0a1b2c3d-" + "a.png", name: "a.png", size: received };
    if (body.op === "cancel") return { ok: true };
  };
  const reads = [];
  const bridge = async message => {
    reads.push(message);
    const slice = bytes.subarray(message.offset, message.offset + message.length);
    return { data: Buffer.from(slice).toString("base64"), eof: message.offset + slice.length >= bytes.length };
  };
  return { request, bridge, calls, reads };
}

test("a shared file streams from the bridge into the host in order", async () => {
  const bytes = new Uint8Array(100000).map((_, i) => i & 0xff);
  const host = fakeHost(bytes);
  const path = await uploadShareFile({ share: { id: "s1" }, index: 0, file: { name: "a.png", mime: "image/png", size: bytes.length },
    sessionPath: "/sessions/x", request: host.request, bridge: host.bridge });
  assert.equal(path, ".cage/inbox/0a1b2c3d-a.png");
  assert.deepEqual(host.calls.map(c => c.op), ["start", "chunk", "chunk", "chunk", "finish"]);
  assert.ok(host.reads.every(r => r.length <= shareBridgeChunk && r.id === "s1" && r.index === 0));
  assert.deepEqual(host.calls[0], { path: "/sessions/x/upload", op: "start", size: 100000, name: "a.png", mime: "image/png", data: undefined });
});

test("a short bridge read cancels the upload", async () => {
  const host = fakeHost(new Uint8Array(10));
  const bridge = async () => ({ data: "", eof: true });
  await assert.rejects(uploadShareFile({ share: { id: "s1" }, index: 0, file: { name: "a.png", size: 10 },
    sessionPath: "/sessions/x", request: host.request, bridge }));
  assert.deepEqual(host.calls.map(c => c.op), ["start", "cancel"]);
});

test("old hosts get only the text", async () => {
  const share = { id: "s1", text: "看看", files: [{ name: "a.png", size: 10 }] };
  const host = fakeHost(new Uint8Array(10), { missing: true });
  assert.deepEqual(await prepareShareMessage({ share, uploads: false, sessionPath: "/s", request: host.request, bridge: host.bridge }),
    { text: "看看", textOnly: true, paths: [] });
  assert.equal(host.calls.length, 0);
  assert.deepEqual(await prepareShareMessage({ share, uploads: true, sessionPath: "/s", request: host.request, bridge: host.bridge }),
    { text: "看看", textOnly: true, paths: [] });
  const fresh = fakeHost(new Uint8Array(10));
  assert.deepEqual(await prepareShareMessage({ share, uploads: true, sessionPath: "/s", request: fresh.request, bridge: fresh.bridge }),
    { text: "看看\n\n@.cage/inbox/0a1b2c3d-a.png", textOnly: false, paths: [".cage/inbox/0a1b2c3d-a.png"] });
});

test("a retry reuses files that already reached the inbox", async () => {
  const share = { id: "s1", text: "", files: [{ name: "a.png", size: 10 }, { name: "b.png", size: 10 }] };
  const uploaded = new Map();
  const host = fakeHost(new Uint8Array(10));
  let finishes = 0;
  const failing = async (path, options) => {
    if (options.body.op === "finish" && ++finishes === 2) throw Object.assign(new Error("网络中断"), { status: 502 });
    return host.request(path, options);
  };
  await assert.rejects(prepareShareMessage({ share, uploads: true, sessionPath: "/s", request: failing, bridge: host.bridge, uploaded }));
  assert.deepEqual([...uploaded.keys()], ["s1:0"]);
  const retry = fakeHost(new Uint8Array(10));
  const result = await prepareShareMessage({ share, uploads: true, sessionPath: "/s", request: retry.request, bridge: retry.bridge, uploaded });
  assert.equal(result.paths.length, 2);
  assert.equal(retry.calls.filter(c => c.op === "start").length, 1, "only the second file is uploaded again");
  assert.equal(retry.reads.every(r => r.index === 1), true);
  forgetShareUploads(uploaded, "s1");
  assert.equal(uploaded.size, 0);
});

test("a shared message taken by the chat no longer times out", async () => {
  const settled = [];
  const onSettle = (item, ok) => settled.push([item.key, ok]);
  const waiting = createShareOutgoing({ key: "a", session: "x", text: "hi", timeout: 10, onSettle });
  const taken = createShareOutgoing({ key: "b", session: "x", text: "hi", timeout: 10, onSettle });
  taken.take();
  await new Promise(resolve => setTimeout(resolve, 30));
  assert.deepEqual(settled, [["a", false]]);
  taken.settle(true);
  waiting.settle(true);
  assert.deepEqual(settled, [["a", false], ["b", true]]);
});

test("the toast counts images and files and names the source", () => {
  assert.equal(shareSentLabel({ source: "照片", files: [{ name: "a.png" }, { name: "b.JPG" }] }), "已发送到会话 · 2 张图片 · 来自“照片”");
  assert.equal(shareSentLabel({ files: [{ name: "a.pdf" }] }), "已发送到会话 · 1 个文件");
  assert.equal(shareSentLabel({ text: "x", files: [] }), "已发送到会话");
  assert.equal(shareSentLabel({ files: [{ name: "a.png" }] }, true), "只发送了文字,图片需更新电脑端");
});

test("the snapshot lists projects and recent sessions with a phone status", () => {
  const now = Date.parse("2026-12-10T12:00:00Z");
  const catalog = {
    uploads: true,
    projects: [{ path: "/w/cage", name: "cage", folders: ["/w/cage", "/w/cage-docs"] }],
    sessions: [
      { id: "a", title: "A", workspace: "/w/cage-docs", active: true, updated_at: "2026-12-10T11:00:00Z" },
      { id: "b", title: "", workspace: "/w/cage", paused: true, updated_at: "2026-12-10T11:59:00Z" },
      { id: "c", title: "C", workspace: "/w/cage", updated_at: "2026-12-01T00:00:00Z" },
    ],
  };
  assert.deepEqual(shareSnapshot(catalog, now), {
    op: "snapshot", uploads: true,
    projects: [{ path: "/w/cage", name: "cage" }],
    sessions: [
      { id: "b", title: "新会话", project: "/w/cage", status: "idle", updated: Date.parse("2026-12-10T11:59:00Z") / 1000 },
      { id: "a", title: "A", project: "/w/cage", status: "running", updated: Date.parse("2026-12-10T11:00:00Z") / 1000 },
      { id: "c", title: "C", project: "/w/cage", status: "idle", updated: Date.parse("2026-12-01T00:00:00Z") / 1000 },
    ],
  });
  assert.equal(snapshotStatus({ updated_at: "2026-12-10T11:30:00Z" }, now), "done");
  assert.equal(shareSnapshot({ projects: [], sessions: Array.from({ length: 60 }, (_, i) => ({ id: String(i), workspace: "/w", updated_at: "" })) }).sessions.length, 50);
  assert.equal(shareSnapshot({ projects: [], sessions: [] }).uploads, false);
});

test("the snapshot uses the host state and names the waiting tool", () => {
  const now = Date.parse("2026-12-10T12:00:00Z");
  const at = "2026-12-10T11:00:00Z";
  const catalog = { projects: [], sessions: [
    { id: "w", workspace: "/w", state: "waiting", waiting_tool: "Bash", paused: false, active: true, updated_at: "2026-12-10T11:05:00Z" },
    { id: "e", workspace: "/w", state: "error", updated_at: "2026-12-10T11:04:00Z" },
    { id: "r", workspace: "/w", state: "running", waiting_tool: "Edit", updated_at: "2026-12-10T11:03:00Z" },
    { id: "d", workspace: "/w", state: "done", updated_at: "2026-12-01T00:00:00Z" },
    { id: "i", workspace: "/w", state: "idle", active: true, updated_at: "2026-11-01T00:00:00Z" },
  ] };
  const rows = shareSnapshot(catalog, now).sessions;
  assert.deepEqual(rows.map(row => [row.id, row.status, row.tool]), [
    ["w", "waiting", "Bash"], ["e", "error", undefined], ["r", "running", undefined], ["d", "done", undefined], ["i", "idle", undefined],
  ]);
  assert.equal("tool" in rows[2], false);
  // Old hosts: paused is a stopped process, not an approval.
  assert.equal(snapshotStatus({ paused: true, active: true, updated_at: at }, now), "idle");
  assert.equal(snapshotStatus({ active: true, updated_at: at }, now), "running");
  assert.equal(snapshotStatus({ state: "bogus", updated_at: at }, now), "idle");
});

test("the bridge is feature-detected", () => {
  assert.equal(shareBridge({}), null);
  const sent = [];
  const bridge = shareBridge({ window: { webkit: { messageHandlers: { cageShare: { postMessage: body => sent.push(body) } } } } });
  bridge({ op: "pending" });
  assert.deepEqual(sent, [{ op: "pending" }]);
});
