import { mobileText } from "./language.mjs";
import React, { useCallback, useEffect, useRef, useState } from "react";
import { LoaderCircle, RefreshCw, X } from "lucide-react";
import { request, sessionPath } from "./transport.mjs";
import { createShareOutgoing, forgetShareUploads, prepareShareMessage, shareBridge, shareSentLabel, shareSnapshot } from "./share-inbox.mjs";

const snapshotInterval = 5000;
const sendTimeout = 90000;

// Reports projects and sessions to the native app for the share extension,
// at most every 5 s and only when something changed.
function useShareSnapshot(catalog) {
  const last = useRef({ body: "", at: 0, timer: 0, pending: null });
  useEffect(() => {
    const bridge = shareBridge();
    if (!bridge || !catalog) return;
    const state = last.current;
    const snapshot = shareSnapshot(catalog);
    const body = JSON.stringify(snapshot);
    if (body === state.body && !state.timer) return;
    state.pending = { snapshot, body };
    if (state.timer) return;
    const post = () => {
      state.timer = 0;
      const next = state.pending;
      state.pending = null;
      if (!next || next.body === state.body) return;
      state.body = next.body; state.at = Date.now();
      void Promise.resolve(bridge(next.snapshot)).catch(() => {});
    };
    const wait = state.at + snapshotInterval - Date.now();
    if (wait > 0) state.timer = setTimeout(post, wait); else post();
  }, [catalog]);
  useEffect(() => () => clearTimeout(last.current.timer), []);
}

// Receives shares from the native app and sends each into its session:
// open or create the session, upload the files, send one message.
export function useShareInbox({ catalog, openSession, createSession, sendToSession, suspended = false }) {
  useShareSnapshot(catalog);
  const [toast, setToast] = useState(null);
  const [queued, setQueued] = useState([]);
  const handled = useRef(new Set());
  const uploaded = useRef(new Map());
  const busy = useRef(false);
  const catalogRef = useRef(catalog);
  catalogRef.current = catalog;
  const hideTimer = useRef(0);
  const show = useCallback((next, duration = 0) => {
    clearTimeout(hideTimer.current);
    setToast(next);
    if (duration) hideTimer.current = setTimeout(() => setToast(current => current === next ? null : current), duration);
  }, []);
  const enqueue = useCallback(share => {
    if (!share || typeof share.id !== "string" || handled.current.has(share.id)) return;
    handled.current.add(share.id);
    setQueued(list => [...list, share]);
  }, []);
  useEffect(() => {
    const bridge = shareBridge();
    const receive = event => enqueue(event.detail);
    window.addEventListener("cage-share", receive);
    // The app may deliver the share before this page listens.
    if (bridge && !suspended) void Promise.resolve(bridge({ op: "pending" })).then(enqueue, () => {});
    return () => { window.removeEventListener("cage-share", receive); clearTimeout(hideTimer.current); };
  }, [enqueue, suspended]);
  const process = useCallback(async share => {
    const bridge = shareBridge();
    const current = catalogRef.current;
    show({ tone: "progress", text: mobileText("正在发送分享内容…") });
    try {
      let session;
      if (typeof share.target?.session === "string") {
        session = current.sessions.find(item => item.id === share.target.session);
        if (!session) throw new Error(mobileText("要发送到的会话已不存在，请重新选择会话。"));
        openSession(session);
      } else {
        const path = share.target?.newSessionIn;
        const project = current.projects.find(item => item.path === path || item.folders?.includes(path));
        if (!project) throw new Error(mobileText("要发送到的项目已不可用，请重新选择会话。"));
        session = await createSession(project);
        if (!session) throw new Error(mobileText("无法新建会话，请重试。"));
      }
      const { text, textOnly } = await prepareShareMessage({
        share, uploads: current.uploads === true, sessionPath: sessionPath(session.id), request, bridge, uploaded: uploaded.current,
        onProgress: (index, total) => total > 1 && show({ tone: "progress", text: mobileText("正在上传文件（{0}/{1}）…", index + 1, total) }),
      });
      if (!text) {
        if (textOnly) throw new Error(mobileText("电脑上的 Cage 版本较旧，不能接收图片和文件。请在电脑上更新 Cage。"));
      } else if (!await sendToSession(session.id, text)) throw new Error("");
      forgetShareUploads(uploaded.current, share.id);
      void Promise.resolve(bridge?.({ op: "done", id: share.id, ok: true, textOnly })).catch(() => {});
      show({ tone: textOnly ? "warn" : "ink", text: shareSentLabel(share, textOnly) }, textOnly ? 4000 : 2500);
    } catch (error) {
      void Promise.resolve(bridge?.({ op: "done", id: share.id, ok: false, textOnly: false })).catch(() => {});
      handled.current.delete(share.id);
      show({ tone: "error", text: mobileText("没发出去"), detail: error?.message || "", retry: () => enqueue(share) });
    }
  }, [openSession, createSession, sendToSession, show, enqueue]);
  useEffect(() => {
    if (suspended || busy.current || !queued.length || !catalog?.ready) return;
    const [share, ...rest] = queued;
    busy.current = true;
    setQueued(rest);
    void process(share).finally(() => { busy.current = false; setQueued(list => [...list]); });
  }, [queued, catalog, process, suspended]);
  return { toast, dismiss: () => setToast(null) };
}

// A pending message handed to the open chat; settles false when the chat
// does not take it in time (closed, disconnected or replaced).
export function useShareOutbox() {
  const [outgoing, setOutgoing] = useState(null);
  const send = useCallback((session, text) => new Promise(resolve => {
    setOutgoing(createShareOutgoing({
      key: crypto.randomUUID(), session, text, timeout: sendTimeout,
      onSettle: (item, ok) => { setOutgoing(current => current === item ? null : current); resolve(ok); },
    }));
  }), []);
  return [outgoing, send];
}

export function ShareToast({ toast, onDismiss }) {
  if (!toast) return null;
  return <div className={"share-toast " + toast.tone} role={toast.tone === "error" ? "alert" : "status"}>
    {toast.tone === "progress" && <LoaderCircle size={15} className="spin" aria-hidden="true" />}
    <span className="share-toast-text">{toast.text}{toast.detail && <small>{toast.detail}</small>}</span>
    {toast.retry && <button type="button" onClick={() => { onDismiss(); toast.retry(); }}><RefreshCw size={14} />{mobileText("重试")}</button>}
    {toast.tone === "error" && <button type="button" className="share-toast-close" aria-label={mobileText("关闭提示")} onClick={onDismiss}><X size={15} /></button>}
  </div>;
}
