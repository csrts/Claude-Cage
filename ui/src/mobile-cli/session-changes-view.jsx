import { mobileLocale, mobileText } from "./language.mjs";
import React, { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { ChevronLeft, LoaderCircle, RefreshCw } from "lucide-react";
import { request, sessionPath } from "./transport.mjs";
import { changesRefreshKey, changesTotals, diffRows } from "./session-changes.mjs";

// The last changes read for each session, so reopening a session shows them at once.
const changesCache = new Map();

// GET /sessions/{id}/changes on open and again whenever a turn settles
// (done / waiting / idle / error). Only on hosts with the "changes" flag.
export function useSessionChanges(id, session, enabled) {
  const [state, setState] = useState(() => ({ data: changesCache.get(id) || null, error: "", loading: false }));
  const [reload, setReload] = useState(0);
  const fetched = useRef(false);
  const key = changesRefreshKey(session);
  const hasSession = Boolean(session);
  useEffect(() => {
    if (!enabled || !hasSession || (!key && fetched.current && !reload)) return;
    fetched.current = true;
    const controller = new AbortController();
    setState(old => ({ ...old, loading: true }));
    request(sessionPath(id) + "/changes", { signal: controller.signal }).then(data => {
      if (controller.signal.aborted) return;
      const value = data && Array.isArray(data.files) ? data : { files: [], added: 0, removed: 0, truncated: false };
      changesCache.set(id, value);
      setState({ data: value, error: "", loading: false });
    }, error => {
      if (!controller.signal.aborted) setState(old => ({ ...old, error: error.message, loading: false }));
    });
    return () => controller.abort();
  }, [id, enabled, hasSession, key, reload]);
  const refresh = useCallback(() => setReload(n => n + 1), []);
  return { ...state, refresh };
}

export function ChangeCounts({ added, removed }) {
  return <span className="change-counts"><span className="change-add">+{added}</span> <span className="change-del">−{removed}</span></span>;
}

function rowLabel(row) {
  const text = row.text || " ";
  if (row.kind === "add") return row.number === null ? mobileText("新增，{0}", text) : mobileText("第 {0} 行，新增，{1}", row.number, text);
  if (row.kind === "del") return row.number === null ? mobileText("删除，{0}", text) : mobileText("第 {0} 行，删除，{1}", row.number, text);
  return row.number === null ? text : mobileText("第 {0} 行，{1}", row.number, text);
}

function FileCard({ file, register }) {
  const rows = useMemo(() => diffRows(file), [file]);
  const bare = file.binary || file.truncated || !rows.length;
  return <article className="diff-file" ref={node => register(file.path, node)}>
    <header className="diff-file-head">
      <span className="diff-path" title={file.path}>{file.path}</span>
      {!file.binary && <ChangeCounts added={file.added || 0} removed={file.removed || 0} />}
    </header>
    {bare ? <p className="diff-bare">{mobileText("已修改（文件太大或是二进制，不显示内容）")}</p>
      : <div className="diff-lines" role="list" aria-label={file.path} tabIndex={0}><div className="diff-inner">
        {rows.map((row, index) => row.kind === "gap"
          ? <div key={index} className="diff-gap" role="listitem">{row.hidden ? mobileText("⋯ 省略 {0} 行", row.hidden) : "⋯"}</div>
          : <div key={index} className={"diff-row " + row.kind} role="listitem" aria-label={rowLabel(row)}>
            <span className="diff-num" aria-hidden="true">{row.number ?? ""}</span>
            <span className="diff-sign" aria-hidden="true">{row.sign}</span>
            <span className="diff-text" aria-hidden="true">{row.text || " "}</span>
          </div>)}
      </div></div>}
  </article>;
}

// "本次改动": every changed file of the session as a diff card. Two columns
// put the file list on the left. `focus` is a path to scroll to.
export function ChangesPage({ changes, error, loading, focus, wide, onBack, onRetry }) {
  const files = changes?.files || [];
  const totals = changesTotals(changes);
  const cards = useRef(new Map());
  const scroller = useRef(null);
  const back = useRef(null);
  const scrolled = useRef(false);
  const [selected, setSelected] = useState(focus || "");
  const register = useCallback((path, node) => { if (node) cards.current.set(path, node); else cards.current.delete(path); }, []);
  const show = path => {
    setSelected(path);
    const card = cards.current.get(path), box = scroller.current;
    if (card && box) box.scrollTop = card.offsetTop - box.offsetTop - 12;
  };
  // The page covers the chat column: hide what lies under it from VoiceOver and taps.
  useEffect(() => {
    back.current?.focus({ preventScroll: true });
    const page = back.current?.closest(".changes-page");
    const covered = [...(page?.parentElement?.children || [])].filter(node => node !== page && !node.inert);
    for (const node of covered) node.inert = true;
    return () => { for (const node of covered) node.inert = false; };
  }, []);
  useEffect(() => {
    if (scrolled.current || !changes) return;
    scrolled.current = true;
    if (focus) show(focus);
  }, [changes, focus]);
  useEffect(() => {
    const escape = event => { if (event.key === "Escape") onBack(); };
    document.addEventListener("keydown", escape);
    return () => document.removeEventListener("keydown", escape);
  }, [onBack]);
  return <section className={"changes-page" + (wide ? " changes-page--wide" : "")} aria-label={mobileText("本次改动")}>
    <header className="changes-header">
      <button ref={back} type="button" className="changes-back" onClick={onBack}><ChevronLeft size={16} aria-hidden="true" />{mobileText("返回")}</button>
      <div className="changes-title">
        <h1>{mobileText("本次改动")}</h1>
        {changes && <small>{mobileText("{0} 个文件", totals.files)} · <ChangeCounts added={totals.added} removed={totals.removed} /></small>}
      </div>
      {loading && <LoaderCircle size={16} className="spin changes-loading" aria-label={mobileText("正在读取改动…")} />}
    </header>
    <div className="changes-body">
      {wide && files.length > 0 && <nav className="changes-files" aria-label={mobileText("改动的文件")}>
        {files.map(file => <button key={file.path} type="button" aria-current={selected === file.path ? "true" : undefined} onClick={() => show(file.path)}>
          <span className="diff-path" title={file.path}>{file.path}</span>
          {file.binary ? <small>{mobileText("已修改")}</small> : <ChangeCounts added={file.added || 0} removed={file.removed || 0} />}
        </button>)}
      </nav>}
      <div className="changes-scroll" ref={scroller}>
        {!changes && !error && <p className="changes-note" role="status">{mobileText("正在读取改动…")}</p>}
        {error && <div className="notice" role="alert">{error}
          <button type="button" className="action secondary" onClick={onRetry}><RefreshCw size={15} />{mobileText("重新读取")}</button></div>}
        {changes && !files.length && <p className="changes-note">{mobileText("这个会话还没有改动文件。")}</p>}
        {changes?.truncated && <p className="changes-note">{mobileText("改动太多，部分文件没有显示内容或没有列出。")}</p>}
        {files.map(file => <FileCard key={file.path} file={file} register={register} />)}
      </div>
    </div>
  </section>;
}

export const numberFormat = new Intl.NumberFormat(mobileLocale);
