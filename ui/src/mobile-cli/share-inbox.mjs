import { mobileText } from "./language.mjs";

// "Share to session" (see .airbuild/share-contract.md): the iOS share
// extension stores a share in the App Group, the app delivers it to this page
// through the cageShare bridge, and the page uploads its files into the
// session's project inbox and sends one message that mentions them.

// The bridge reads at most this many bytes per chunk; the host accepts 48 KiB.
export const shareBridgeChunk = 45056;
export const shareFileLimit = 48 * 1024 * 1024;
const inboxLine = /^@(\.cage\/inbox\/\S+)$/;
const imageName = /\.(?:png|jpe?g|gif|webp|heic|heif)$/i;
const previewName = /\.(?:png|jpe?g|gif|webp)$/i;

// The native handler is absent on Android and in desktop tabs.
export function shareBridge(scope = globalThis) {
  const handler = scope.window?.webkit?.messageHandlers?.cageShare ?? scope.webkit?.messageHandlers?.cageShare;
  return handler && typeof handler.postMessage === "function" ? body => handler.postMessage(body) : null;
}

export function shareFileKind(name) {
  return imageName.test(name || "") ? "image" : "file";
}

// The message body: caption, a blank line, then one "@<path>" line per file.
export function composeShareMessage(text, paths) {
  const caption = typeof text === "string" ? text.trim() : "";
  const mentions = (paths || []).map(path => "@" + path).join("\n");
  return caption && mentions ? caption + "\n\n" + mentions : caption || mentions;
}

// An uploaded file mentioned on its own line of a user message.
export function parseInboxLine(line) {
  const match = typeof line === "string" ? line.trim().match(inboxLine) : null;
  if (!match) return null;
  const path = match[1];
  const base = path.slice(path.lastIndexOf("/") + 1);
  const name = base.replace(/^[0-9a-f]{8}-/, "") || base;
  return { path, name, kind: shareFileKind(name), preview: previewName.test(name) };
}

// Splits a user message into text runs and inbox attachments, in order.
export function splitInboxMessage(text) {
  const parts = [];
  let lines = [];
  const flush = () => {
    const run = lines.join("\n").replace(/^\n+|\n+$/g, "");
    if (run.trim()) parts.push({ type: "text", text: run });
    lines = [];
  };
  for (const line of String(text ?? "").split("\n")) {
    const file = parseInboxLine(line);
    if (file) { flush(); parts.push({ type: "file", ...file }); }
    else lines.push(line);
  }
  flush();
  return parts;
}

function base64Bytes(data) {
  if (typeof data !== "string" || !data || data.length % 4) return -1;
  return data.length / 4 * 3 - (data.endsWith("==") ? 2 : data.endsWith("=") ? 1 : 0);
}

export class ShareUploadUnsupported extends Error {}

// Streams one shared file from the bridge into the host upload API and
// returns its project-relative path. The host route is missing on old hosts.
export async function uploadShareFile({ share, index, file, sessionPath, request, bridge, signal, onProgress }) {
  const path = sessionPath + "/upload";
  const size = file?.size;
  if (!Number.isSafeInteger(size) || size <= 0 || size > shareFileLimit) throw new Error(mobileText("手机支持发送 48 MiB 以内的文件。"));
  let started;
  try {
    started = await request(path, { body: { op: "start", size, name: file.name || file.file || "", mime: file.mime || "" }, signal });
  } catch (error) {
    if (error?.status === 404) throw new ShareUploadUnsupported(error.message, { cause: error });
    throw error;
  }
  const uploadID = started?.upload_id;
  if (typeof uploadID !== "string" || !uploadID) throw new Error(mobileText("分享的文件未能上传，请重试。"));
  const step = Math.min(shareBridgeChunk, Number.isSafeInteger(started.chunk_size) && started.chunk_size > 0 ? started.chunk_size : shareBridgeChunk);
  try {
    let offset = 0;
    while (offset < size) {
      const length = Math.min(step, size - offset);
      const part = await bridge({ op: "chunk", id: share.id, index, offset, length });
      if (signal?.aborted) throw signal.reason ?? new Error("aborted");
      const bytes = base64Bytes(part?.data);
      if (bytes <= 0 || bytes > length) throw new Error(mobileText("无法读取分享的文件，请重新分享。"));
      const reply = await request(path, { body: { op: "chunk", upload_id: uploadID, offset, data: part.data }, signal });
      const received = reply?.received;
      if (received !== offset + bytes) throw new Error(mobileText("分享的文件未能上传，请重试。"));
      offset = received;
      onProgress?.(offset);
      if (part.eof && offset < size) throw new Error(mobileText("无法读取分享的文件，请重新分享。"));
    }
    const done = await request(path, { body: { op: "finish", upload_id: uploadID }, signal });
    if (typeof done?.path !== "string" || !done.path) throw new Error(mobileText("分享的文件未能上传，请重试。"));
    return done.path;
  } catch (error) {
    void request(path, { body: { op: "cancel", upload_id: uploadID } }).catch(() => {});
    throw error;
  }
}

// Uploads every file of a share when the host supports it. Returns the
// message to send and whether the files had to be left out. `uploaded`
// (a Map kept across retries) remembers the path of each file already in the
// project inbox, so a retry does not upload it again.
export async function prepareShareMessage({ share, uploads, sessionPath, request, bridge, signal, onProgress, uploaded }) {
  const files = Array.isArray(share?.files) ? share.files : [];
  if (!files.length) return { text: composeShareMessage(share?.text, []), textOnly: false, paths: [] };
  if (!uploads || !bridge) return { text: composeShareMessage(share?.text, []), textOnly: true, paths: [] };
  const paths = [];
  try {
    for (const [index, file] of files.entries()) {
      onProgress?.(index, files.length);
      const key = share.id + ":" + index;
      const path = uploaded?.get(key) ?? await uploadShareFile({ share, index, file, sessionPath, request, bridge, signal });
      uploaded?.set(key, path);
      paths.push(path);
    }
  } catch (error) {
    if (error instanceof ShareUploadUnsupported && !paths.length) return { text: composeShareMessage(share?.text, []), textOnly: true, paths: [] };
    throw error;
  }
  return { text: composeShareMessage(share?.text, paths), textOnly: false, paths };
}

// Forgets the cached upload paths of a share once it was sent.
export function forgetShareUploads(uploaded, shareID) {
  for (const key of [...uploaded.keys()]) if (key.startsWith(shareID + ":")) uploaded.delete(key);
}

// A message handed to the open chat. It settles false after `timeout` unless
// the chat takes it first; once taken, only the send result settles it.
export function createShareOutgoing({ key, session, text, timeout, onSettle }) {
  let done = false;
  const item = { key, session, text };
  const timer = setTimeout(() => item.settle(false), timeout);
  item.take = () => clearTimeout(timer);
  item.settle = ok => {
    if (done) return;
    done = true;
    clearTimeout(timer);
    onSettle(item, ok);
  };
  return item;
}

// The toast after a share was sent: "已发送到会话 · 2 张图片 · 来自“照片”".
export function shareSentLabel(share, textOnly) {
  if (textOnly) return mobileText("只发送了文字,图片需更新电脑端");
  const files = Array.isArray(share?.files) ? share.files : [];
  const images = files.filter(file => shareFileKind(file.name || file.file) === "image").length;
  const parts = [mobileText("已发送到会话")];
  const others = files.length - images;
  if (images) parts.push(images === 1 ? mobileText("1 张图片") : mobileText("{0} 张图片", images));
  if (others) parts.push(others === 1 ? mobileText("1 个文件") : mobileText("{0} 个文件", others));
  if (typeof share?.source === "string" && share.source.trim()) parts.push(mobileText("来自“{0}”", share.source.trim()));
  return parts.join(" · ");
}

const hostStates = new Set(["running", "waiting", "done", "error", "idle"]);

// Session status for the share extension's and widgets' snapshot: the host's
// `state` when it reports one, else a guess from the old fields. `paused`
// means the CLI process is stopped (Ctrl-Z), not an approval.
export function snapshotStatus(session, now = Date.now()) {
  if (hostStates.has(session.state)) return session.state;
  if (session.paused) return "idle";
  if (session.active || session.running) return "running";
  const updated = Date.parse(session.updated_at);
  return Number.isFinite(updated) && now - updated < 60 * 60 * 1000 ? "done" : "idle";
}

// The minimal device snapshot the share extension reads (max 50 sessions).
export function shareSnapshot(catalog, now = Date.now()) {
  const projects = (catalog?.projects || []).map(project => ({ path: project.path, name: project.name || project.path.split("/").pop() || project.path }));
  const projectOf = workspace => (catalog?.projects || []).find(project => project.path === workspace || project.folders?.includes(workspace))?.path || workspace;
  const sessions = [...(catalog?.sessions || [])]
    .sort((a, b) => String(b.updated_at).localeCompare(String(a.updated_at)))
    .slice(0, 50)
    .map(session => {
      const status = snapshotStatus(session, now);
      const tool = status === "waiting" && typeof session.waiting_tool === "string" ? session.waiting_tool.trim() : "";
      return {
        id: session.id,
        title: session.title || mobileText("新会话"),
        project: projectOf(session.workspace),
        status,
        ...(tool ? { tool } : {}),
        updated: Math.floor((Date.parse(session.updated_at) || now) / 1000),
      };
    });
  return { op: "snapshot", projects, sessions, uploads: catalog?.uploads === true };
}
