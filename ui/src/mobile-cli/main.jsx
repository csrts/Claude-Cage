import { mobileBackendText, mobileLocale, mobileText } from "./language.mjs";
import React, { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { createPortal } from "react-dom";
import { createRoot } from "react-dom/client";
import { Archive, ArrowLeft, ArrowUp, LoaderCircle, Menu, Monitor, RefreshCw, Square, Terminal, X } from "lucide-react";
import { RemoteDisplay } from "./remote-browser";
import { CodeNavigation, ProjectTree, WorkspaceDrawer, WorkspaceSidebar, workspaceTools } from "./workspace-drawer";
import { deviceCommand } from "./device-navigation.mjs";
import cageLogo from "../logo.png";
import { accessDenied, request, sessionPath } from "./transport.mjs";
import { recoverPendingMessage, retryableSessionError, sessionFailureMessage, sessionRetryDelay, sessionRetryLimit } from "./session-recovery.mjs";
import { activeTurn as active, activeTurnIdForQueue, canDrainQueue, canEditDraft, canSendImmediately, dequeueMessage, enqueueMessage, reconcileDispatchError, reconcileQueueWithSnapshot, removeQueuedMessage, shouldRetryOnQueueAction } from "./message-queue.mjs";
import { SessionActionDialog, sortSessions } from "./session-row";
import { ArchivedSessions } from "../cli-sessions";
import { SessionAccount } from "../session-account";
import { PausedSession } from "../paused-session";
import { useTranslation } from "../interface-language.mjs";
import "./mobile.css";
import { IconHints } from "../icon-hints.jsx";
import { MessageBody, ToolActivity, ToolChanges, TranscriptContext, UserMessageBody } from "./transcript";
import { ShareToast, useShareInbox, useShareOutbox } from "./share-session";
import { ChatHeaderExtras } from "./chat-header-extras";
import { ChangesPage, useSessionChanges } from "./session-changes-view";
import { hostFeatures, hostState } from "./session-changes.mjs";

const labels = {
	queued: mobileText("消息已送达"),
  running: mobileText("正在运行"), stopping: mobileText("正在停止"), completed: mobileText("已完成"),
  failed: mobileText("运行失败"), stopped: mobileText("已停止"), interrupted: mobileText("运行中断"),
};
const nativePhone = navigator.userAgent.includes("CageMobile/1");
const phoneWorkspace = nativePhone || location.pathname === "/";
// Two columns by available size, not by device: iPad, iPhone Duo open in any pose and
// wide browser windows; iPhones and the Duo outer display stay single-column. The design
// says 700 wide, but the Duo's inner display held upright is 669 pt and must get two columns.
const tabletMedia = "(min-width: 660px) and (min-height: 500px)";
const matchesTabletWorkspace = () => phoneWorkspace && typeof matchMedia === "function" && matchMedia(tabletMedia).matches;
const dateFormat = new Intl.DateTimeFormat(mobileLocale, { month: "numeric", day: "numeric", hour: "2-digit", minute: "2-digit" });
function displayTime(value) {
  if (!value) return "";
  const date = new Date(value);
  return Number.isNaN(date.valueOf()) ? "" : dateFormat.format(date);
}
function route() {
  const value = history.state?.cageCLI || (new URLSearchParams(location.search).get("page") === "archived" ? {tool:"archived"} : null);
  const id = value?.displayID || value?.browser;
  const displayID = typeof id === "string" && /^[a-f0-9-]{36}$/.test(id) ? id : "";
  const tool = ["settings", "archived"].includes(value?.tool) ? value.tool : displayID && ["browser", "claude", "desktop"].includes(value.tool) ? value.tool : displayID ? "browser" : "code";
  return {tool, displayID, project: typeof value?.project === "string" ? value.project : "", session: typeof value?.session === "string" ? value.session : "", review: value?.review === true};
}
function saveRoute(next, push) {
  history[push ? "pushState" : "replaceState"]({ ...history.state, cageCLI: next }, "");
}

const stateLabels = {
  running: mobileText("正在运行"), waiting: mobileText("等待审批"), done: mobileText("已完成"), error: mobileText("出错"), idle: mobileText("就绪"),
};
// Header status: the host's `state` when it reports one, else the last turn.
function statusLabel(session) {
  const last = session.turns?.at(-1);
  if (session.paused) return mobileText("已暂停");
  const state = hostState(session);
  if (state) return stateLabels[state];
  return last?.status === "running" && last.approval ? mobileText("等待审批") : labels[last?.status] || mobileText("就绪");
}
function Notice({ children, onRetry, label = mobileText("重新读取") }) {
  return <div className="notice" role="alert">{children}
    {onRetry && <button type="button" className="action secondary" onClick={onRetry}><RefreshCw size={15} />{label}</button>}
  </div>;
}
function Empty({ icon: Icon, title, children }) {
  return <div className="center-message"><Icon size={25} strokeWidth={1.6} /><strong>{title}</strong>{children && <p className="note">{children}</p>}</div>;
}

function App() {
  const [current, setCurrent] = useState(route);
  const [openRequest, setOpenRequest] = useState(null);
  const [reviewMissing, setReviewMissing] = useState(false);
  const inReview = current.review || openRequest?.review === true || reviewMissing;
  const [addressSlot, setAddressSlot] = useState(null);
  const [headerSlot, setHeaderSlot] = useState(null);
  const [wideWorkspace, setWideWorkspace] = useState(matchesTabletWorkspace);
  const [sidebarOpen, setSidebarOpen] = useState(true);
  // iPhone Duo half folded like a book: the native shell reports the crease ({start, end} in CSS px).
  const [fold, setFold] = useState(() => window.__cageFold || null);
  useEffect(() => {
    const update = () => setFold(window.__cageFold || null);
    window.addEventListener("cage-fold", update);
    update();
    return () => window.removeEventListener("cage-fold", update);
  }, []);
  const [drawer, setDrawer] = useState(() => phoneWorkspace && !matchesTabletWorkspace() && !history.state?.cageCLI && route().tool === "code");
  const drafts = useRef(new Map());
  const [expanded, setExpanded] = useState(() => new Map());
  const [catalog, setCatalog] = useState(null);
  const [error, setError] = useState("");
  const [gate, setGate] = useState("");
  const [refresh, setRefresh] = useState(0);
  const [visible, setVisible] = useState(!document.hidden);
  const [creating, setCreating] = useState(false);
  const [sessionAction, setSessionAction] = useState(null);
  const [actionBusy, setActionBusy] = useState(false);
  const [sessionActionError, setSessionActionError] = useState("");
  const mutationBusy = useRef(false);
  const catalogGeneration = useRef(0);
  const archivedSessions = useRef(new Set());
  const [devices, setDevices] = useState(() => window.__cageDevices || { current: "", devices: [] });
  // Sessions whose last snapshot was waiting for an approval; the session list does not carry it.
  const [waiting, setWaiting] = useState(() => new Set());
  const createRequest = useRef(null);
  const openBrowserRequest = useRef(null);
  const browserControls = useRef(null);
  const createBusy = useRef(false);
  const pageGeneration = useRef(0);
  const accessGeneration = useRef(0);
  const refreshAll = useCallback(() => setRefresh((n) => n + 1), []);
  useEffect(() => {
    const update = event => setDevices(event.detail);
    window.addEventListener("cage-devices", update);
    // Native bridges may become available after the document starts loading.
    if (window.__cageDevices) setDevices(window.__cageDevices);
    return () => window.removeEventListener("cage-devices", update);
  }, []);
  useEffect(() => {
    if (catalog?.host && devices.current) deviceCommand("name", { id: devices.current, name: catalog.host });
  }, [catalog?.host, devices.current]);
  const restricted = useCallback((error) => {
    pageGeneration.current++;
    accessGeneration.current++;
    drafts.current.clear();
    setSessionAction(null);
    if (route().displayID) {
      const next = {...route(), tool: "code", displayID: ""};
      saveRoute(next, false);
      setCurrent(next);
    }
    setGate(error.message); setCatalog(null); setError("");
  }, []);
  useEffect(() => {
    if (!phoneWorkspace || typeof matchMedia !== "function") return;
    const query = matchMedia(tabletMedia);
    const update = () => {
      const next = query.matches;
      setWideWorkspace(next);
      if (next) setDrawer(false);
    };
    update();
    query.addEventListener("change", update);
    return () => query.removeEventListener("change", update);
  }, []);
  useEffect(() => {
    const goBack = () => { openBrowserRequest.current = null; pageGeneration.current++; setCurrent(route()); setDrawer(phoneWorkspace && !matchesTabletWorkspace() && !history.state?.cageCLI); setError(""); };
    const visibility = () => setVisible(!document.hidden);
    const viewport = window.visualViewport;
    const resize = () => {
      if (viewport?.scale === 1) document.documentElement.style.setProperty("--mobile-height", viewport.height + "px");
    };
    resize();
    window.addEventListener("popstate", goBack);
    window.addEventListener("online", refreshAll);
    document.addEventListener("visibilitychange", visibility);
    viewport?.addEventListener("resize", resize);
    return () => {
      window.removeEventListener("popstate", goBack);
      window.removeEventListener("online", refreshAll);
      document.removeEventListener("visibilitychange", visibility);
      viewport?.removeEventListener("resize", resize);
    };
  }, [refreshAll]);
  const sidebarVisible = wideWorkspace ? sidebarOpen : drawer;
  useEffect(() => {
    if (!visible) return;
    const controller = new AbortController();
    const options = { signal: controller.signal };
    const expectedAccess = accessGeneration.current;
    let timer;
    const load = async () => {
      const expectedCatalog = catalogGeneration.current;
      try {
        const [info, list] = await Promise.all([request("/projects", options), request("/sessions", options)]);
        if (controller.signal.aborted || expectedAccess !== accessGeneration.current || expectedCatalog !== catalogGeneration.current) return;
        for (const session of list.sessions || []) archivedSessions.current.delete(session.id);
        setCatalog({ ...info, sessions: (list.sessions || []).map(session => list.notice ? {...session, active:false} : session) }); setGate(""); setError(mobileBackendText(list.notice) || "");
      } catch (error) {
        if (controller.signal.aborted) return;
        if (accessDenied(error)) { restricted(error); return; }
        setError(error.message);
        setCatalog(previous => previous && ({...previous, sessions:previous.sessions.map(session => ({...session, active:false}))}));
      }
      if (!controller.signal.aborted && (sidebarVisible || current.tool !== "code" || !current.session)) timer = setTimeout(load, 5000);
    };
    void load();
    return () => { clearTimeout(timer); controller.abort(); };
  }, [refresh, visible, restricted, current.session, current.tool, sidebarVisible]);
  const open = (project, session = "", push = false, review = false) => {
    if (!review && route().review) deviceCommand("endReview");
    const next = {tool: "code", displayID: "", project, session, review};
    pageGeneration.current++;
    saveRoute(next, push); setCurrent(next); setError("");
  };
  const updateSession = useCallback((snapshot) => {
    const last = snapshot.turns?.at(-1);
    const asks = Boolean(last && last.status === "running" && last.approval);
    setWaiting(old => {
      if (old.has(snapshot.id) === asks) return old;
      const next = new Set(old);
      if (asks) next.add(snapshot.id); else next.delete(snapshot.id);
      return next;
    });
    setCatalog((old) => {
      if (!old) return old;
      const { id, workspace, title, revision, updated_at, generation, pinned, custom_title, metadata_set, active, paused, state, waiting_tool, state_since } = snapshot;
      if (archivedSessions.current.has(id)) return old;
      const previous = old.sessions.find((s) => s.id === id);
      if (previous && previous.generation === generation && (previous.revision > revision || previous.revision === revision && previous.paused === paused && previous.state === state && previous.waiting_tool === waiting_tool)) return old;
      const states = state === undefined ? {} : { state, waiting_tool, state_since };
      return { ...old, sessions: [{ ...previous, id, workspace, title, revision, updated_at, generation, pinned, custom_title, metadata_set, active, paused, ...states }, ...old.sessions.filter((s) => s.id !== id)] };
    });
  }, []);
  const projects = catalog?.projects || [];
  const features = useMemo(() => hostFeatures(catalog), [catalog?.changes, catalog?.usage, catalog?.states]);
  const project = projects.find((p) => p.path === current.project || p.folders?.includes(current.project)) || projects[0];
  const sessions = catalog?.sessions.filter((s) => (project?.folders || [project?.path]).includes(s.workspace))
    .sort(sortSessions) || [];
  const missingSession = useCallback(() => {
    const selected = route();
    if (selected.review) setReviewMissing(true);
    else drafts.current.delete(selected.session);
    const next = {...selected, session:""};
    saveRoute(next, false); setCurrent(next);
    if (matchesTabletWorkspace()) setSidebarOpen(true);
    else setDrawer(phoneWorkspace);
    refreshAll();
  }, [refreshAll]);
  const mutateSession = async (kind, target, body) => {
    if (mutationBusy.current) return;
    mutationBusy.current = true; setActionBusy(true); setSessionActionError("");
    catalogGeneration.current++;
    try {
      const result = await request(sessionPath(target.id) + (kind === "archive" ? "/archive" : "/metadata"), {body});
      if (kind === "archive") {
        archivedSessions.current.add(target.id);
        drafts.current.delete(target.id);
        setCatalog(old => old && ({...old, sessions:old.sessions.filter(s => s.id !== target.id)}));
        if (route().session === target.id) missingSession();
      } else updateSession(result);
      setSessionAction(null);
    } catch (error) {
      if (accessDenied(error)) restricted(error);
      else if (kind === "pin") setError(error.message);
      else setSessionActionError(error.message);
    } finally {
      catalogGeneration.current++;
      mutationBusy.current = false; setActionBusy(false); refreshAll();
    }
  };
  const chooseSessionAction = (kind, target) => {
    if (mutationBusy.current) return;
    if (kind === "pin") void mutateSession(kind, target, {pinned:!target.pinned});
    else { setSessionActionError(""); setSessionAction({kind, session:target}); }
  };
  const start = async target => {
    if (!target || createBusy.current || !catalog.ready) return;
    createBusy.current = true; setCreating(true); setError("");
    const generation = pageGeneration.current;
    try {
      if (createRequest.current?.workspace !== target.path) createRequest.current = {
        id: crypto.randomUUID(), workspace: target.path, ...(catalog.shared_sessions ? {shared:true} : {}),
      };
      const session = await request("/sessions", { body: createRequest.current });
      createRequest.current = null;
      if (generation !== pageGeneration.current) return;
      updateSession(session);
      setExpanded(previous => new Map(previous).set(target.path, true));
      open(target.path, session.id, true); setDrawer(false);
      return session;
    } catch (error) {
      if (generation !== pageGeneration.current) return;
      if (error.status && error.status < 500) createRequest.current = null;
      if (accessDenied(error)) restricted(error); else setError(error.message);
    } finally { createBusy.current = false; setCreating(false); }
  };
  const [shareOutgoing, sendShare] = useShareOutbox();
  const shareInbox = useShareInbox({
    catalog,
    suspended: inReview,
    openSession: useCallback(target => {
      if (route().displayID) browserControls.current?.close();
      open(target.workspace, target.id, true); setDrawer(false);
    }, []),
    createSession: start,
    sendToSession: sendShare,
  });
  const session = current.session;
  const selectTool = (tool, push = true, url = "") => {
    if (tool !== current.tool || !push) {
      const id = crypto.randomUUID();
      openBrowserRequest.current = {id, url};
      const next = {...current, tool, displayID:id};
      pageGeneration.current++;
      saveRoute(next, push); setCurrent(next);
    }
    setDrawer(false);
  };
  const leaveDisplay = () => {
    browserControls.current?.close();
    open(current.project, session);
    if (!openBrowserRequest.current?.url) {
      if (wideWorkspace) setSidebarOpen(true);
      else setDrawer(true);
    }
  };
  const exitWorkspace = () => {
    if (current.displayID) leaveDisplay();
    return deviceCommand("home");
  };
  const codeNavigation = <CodeNavigation catalog={catalog} project={project} sessions={sessions} current={session}
    creating={creating || actionBusy} onAction={chooseSessionAction} onProject={path => open(path)} onNew={() => start(project)} formatTime={displayTime}
    onSession={id => {open(sessions.find(session => session.id === id)?.workspace || project.path, id, true); setDrawer(false);}} />;
  const activeTool = workspaceTools.find(entry => entry.id === current.tool);
  const settingsPage = tool => {
    browserControls.current?.close();
    const next = {tool, displayID:"", project:current.project, session:""};
    pageGeneration.current++;
    saveRoute(next, true); setCurrent(next); setDrawer(false);
  };
  const leaveSettings = () => {
    if (current.tool === "archived") settingsPage("settings");
    else {
      open(current.project);
      if (wideWorkspace) setSidebarOpen(true);
      else setDrawer(true);
    }
  };
  // Native deep links and widgets ask for a session by id. Push review opens
  // the same transcript and approval prompt, but never auto-connects a terminal
  // or dispatches pending drafts/shares just because an alert was tapped.
  // window.__cageOpenSession covers a request made before this page listened; it is cleared once taken.
  useEffect(() => {
    const ask = (detail, review = false) => {
      const id = detail?.session;
      if (typeof id !== "string" || !id) return false;
      setReviewMissing(false);
      setOpenRequest({id, review});
      return true;
    };
    if (window.__cageOpenSession) {
      ask(window.__cageOpenSession);
      delete window.__cageOpenSession;
    }
    const listener = event => {delete window.__cageOpenSession; ask(event.detail);};
    const review = detail => ask(detail, true);
    window.__cageOpenReview = review;
    window.addEventListener("cage-open-session", listener);
    return () => {
      if (window.__cageOpenReview === review) delete window.__cageOpenReview;
      window.removeEventListener("cage-open-session", listener);
    };
  }, []);
  useEffect(() => {
    if (!openRequest || !catalog) return;
    const target = catalog.sessions.find(s => s.id === openRequest.id && !s.archived && !s.deleted);
    setOpenRequest(null);
    if (!target) {
      if (openRequest.review) {setReviewMissing(true); setDrawer(false);}
      else setError(mobileText("这个会话已不在电脑上。"));
      return;
    }
    if (route().displayID && !openRequest.review) browserControls.current?.close();
    if (route().session !== target.id || route().tool !== "code" || route().review !== openRequest.review) open(target.workspace, target.id, true, openRequest.review);
    setDrawer(false);
  }, [openRequest, catalog]);
  useEffect(() => {
    const openArchives = () => settingsPage("archived");
    window.addEventListener("cage-open-archives", openArchives);
    return () => window.removeEventListener("cage-open-archives", openArchives);
  }, [current.project]);
  const sidebarProps = {
    active: current.tool,
    name: catalog?.host || devices.devices.find(d => d.id === devices.current)?.name,
    onTool: selectTool,
    onSettings: () => settingsPage("settings"),
    nativePhone,
    onExit: exitWorkspace,
    devices,
    onDevice: nativePhone ? id => deviceCommand("select", { id }) : undefined,
    onPair: nativePhone ? () => deviceCommand("pair") : undefined,
  };
  const sidebarChildren = <>
    {error && <Notice onRetry={refreshAll}>{error}</Notice>}
    {gate ? <Notice onRetry={refreshAll}>{gate}</Notice> : <ProjectTree catalog={catalog} projectPath={current.project}
      sessionID={current.tool === "code" ? session : ""} creating={creating || actionBusy} onNew={start} onAction={chooseSessionAction} formatTime={displayTime}
      onSession={(path,id) => {open(path,id,true); setDrawer(false);}} expanded={expanded} waiting={waiting}
      toggle={(path,next) => setExpanded(previous => new Map(previous).set(path,next))} />}
  </>;
  // The sidebar ends where the fold starts and the main column starts after it, as a split view does.
  const foldSplit = wideWorkspace && sidebarOpen && fold && fold.start >= 240 && fold.end <= window.innerWidth - 320;
  return <main className={["mobile-app", phoneWorkspace && "phone-workspace", nativePhone && "native-phone", wideWorkspace && "tablet-workspace", foldSplit && "fold-split"].filter(Boolean).join(" ")}
    style={foldSplit ? {"--fold-start": fold.start + "px", "--fold-gap": (fold.end - fold.start) + "px"} : undefined}>
    <div className="workspace-body">
      {wideWorkspace && sidebarOpen && <WorkspaceSidebar {...sidebarProps}>{sidebarChildren}</WorkspaceSidebar>}
      <div className="workspace-pane">
        <header className="topbar workspace-topbar">
          {phoneWorkspace
            ? !wideWorkspace && <button type="button" className="icon-button drawer-toggle" aria-haspopup="dialog" aria-expanded={drawer}
              aria-label={mobileText("展开侧栏")} onClick={() => setDrawer(true)}><Menu size={18} /></button>
            : <a className="icon-button" href="/" aria-label={mobileText("返回工作台")}><img className="brand-mark" src={cageLogo} alt="Cage" /></a>}
          {phoneWorkspace ? (
            current.tool === "browser" || current.tool === "claude"
              ? <div className="workspace-address-slot" ref={setAddressSlot} />
              : current.tool === "code" && session
                ? <div className="topbar-chat-slot" ref={setHeaderSlot} />
                : <div className="topbar-title-slot"><span>{current.tool === "archived" ? mobileText("已归档会话") : current.tool === "settings" ? mobileText("设置") : activeTool?.name || "Claude Code"}</span></div>
          ) : (
            <div className="top-actions"><div className="connection-host"><Monitor size={16} /><span>{catalog?.host || mobileText("连接电脑")}</span></div></div>
          )}
        </header>
        {reviewMissing ? <section className="page-scroll">
          <Notice>{mobileText("这个会话已不在电脑上。")}</Notice>
          <button className="action secondary" type="button" onClick={() => {
            deviceCommand("endReview"); setReviewMissing(false); open(current.project); setDrawer(phoneWorkspace && !wideWorkspace);
          }}>{mobileText("返回会话列表")}</button>
        </section> : gate ? <Notice onRetry={refreshAll}>{gate}</Notice> : !catalog
          ? <section className="page-scroll">{error ? <Notice onRetry={refreshAll}>{error}</Notice> : <Empty icon={LoaderCircle} title={mobileText("正在读取项目…")} />}</section>
          : openRequest?.review ? <Empty icon={LoaderCircle} title={mobileText("正在读取项目…")} />
          : current.tool === "settings" || current.tool === "archived"
            ? <section className="page-scroll mobile-session-settings" aria-label={mobileText("会话设置")}>
              <button className="action" onClick={leaveSettings}><ArrowLeft size={17} />{current.tool === "archived" ? mobileText("返回设置") : mobileText("返回会话")}</button>
              {current.tool === "archived" ? <ArchivedSessions request={request} ready={catalog.ready}
                onRestored={id => {archivedSessions.current.delete(id); refreshAll();}} />
                : <><h1>{mobileText("设置")}</h1><button className="action secondary" onClick={() => settingsPage("archived")}><Archive size={18} />{mobileText("已归档会话")}</button></>}
            </section>
          : current.displayID
            ? <RemoteDisplay controls={browserControls} key={current.displayID} id={current.displayID} tool={current.tool} addressSlot={addressSlot}
              start={openBrowserRequest.current?.id === current.displayID} initialURL={openBrowserRequest.current?.url || ""} visible={visible}
              onBack={leaveDisplay} onReopen={() => selectTool(current.tool, false, openBrowserRequest.current?.url)} />
          : session
            ? <Chat key={session + (current.review ? ":review" : "")} id={session} drafts={drafts.current} ready={catalog.ready} visible={visible} refresh={refresh}
              review={current.review} onLeaveReview={() => {open(current.project); setDrawer(phoneWorkspace && !wideWorkspace);}}
              headerSlot={phoneWorkspace ? headerSlot : null} wide={wideWorkspace} features={features}
              projectName={workspace => (projects.find(p => (p.folders || [p.path]).includes(workspace)) || project)?.name || ""}
              outgoing={shareOutgoing?.session === session ? shareOutgoing : null}
              onOpenWeb={url => selectTool("browser", true, url)} onDenied={restricted} onMissing={missingSession} onSnapshot={updateSession} onBack={phoneWorkspace ? undefined : () => open(current.project)} />
          : phoneWorkspace
            ? <div className="workspace-placeholder"><Terminal size={28} /><p>{project ? mobileText("在侧栏选择或新建会话") : mobileText("请选择远程工具")}</p></div>
            : <section className="page-scroll">{error && <Notice onRetry={refreshAll}>{error}</Notice>}{codeNavigation}</section>}
      </div>
    </div>
    {phoneWorkspace && !wideWorkspace && <WorkspaceDrawer open={drawer} onClose={() => setDrawer(false)} {...sidebarProps}>{sidebarChildren}</WorkspaceDrawer>}
    {sessionAction && <SessionActionDialog key={sessionAction.kind + sessionAction.session.id} action={sessionAction} busy={actionBusy}
      error={sessionActionError} onCancel={() => setSessionAction(null)} onSubmit={body => mutateSession(sessionAction.kind, sessionAction.session, body)}/>}
    <ShareToast toast={shareInbox.toast} onDismiss={shareInbox.dismiss} />
  </main>;
}

function Chat({ id, drafts, ready, visible, refresh, review, onLeaveReview, headerSlot, wide, features, projectName, outgoing, onOpenWeb, onDenied, onMissing, onSnapshot, onBack }) {
  const tr = useTranslation();
  const [session, setSession] = useState(null);
  const [readError, setReadError] = useState("");
  const [connectionError, setConnectionError] = useState("");
  const [actionError, setActionError] = useState("");
  const [readProgress, setReadProgress] = useState("");
  const [connectionProgress, setConnectionProgress] = useState("");
  const [sendProgress, setSendProgress] = useState("");
  const [confirming, setConfirming] = useState(false);
  const [draft, setDraft] = useState(() => drafts.get(id)?.text || "");
  const [queue, setQueue] = useState(() => drafts.get(id)?.queue || []);
  const [queuePaused, setQueuePaused] = useState(() => Boolean(drafts.get(id)?.paused && drafts.get(id)?.queue?.length));
  const [waitingSync, setWaitingSync] = useState(false);
  const [pendingMessage, setPendingMessage] = useState(() => drafts.get(id)?.pending || null);
  const [busy, setBusy] = useState(false);
  const [uncertain, setUncertain] = useState(() => !!drafts.get(id)?.pending);
  const [reload, setReload] = useState(0);
  const [approvalFeedback, setApprovalFeedback] = useState(null);
  const checkApproval = useRef(null);
  const readFailures = useRef(0);
  const live = useRef(true);
  const latest = useRef(null);
  const draftRef = useRef(draft);
  const queueRef = useRef(queue);
  const queuePausedRef = useRef(queuePaused);
  const waitingTurnIdRef = useRef(drafts.get(id)?.queue?.length && !drafts.get(id)?.paused ? drafts.get(id)?.waitingTurnId || null : null);
  const conflictIdRef = useRef(null);
  const submission = useRef(drafts.get(id)?.pending || null);
  const actionBusy = useRef(false);
  const transcript = useRef(null);
  const changes = useSessionChanges(id, session, features?.changes);
  // The "本次改动" page: null, or {path} to scroll to ("" = top).
  const [changesView, setChangesView] = useState(null);
  const refreshChanges = changes.refresh;
  const openChanges = useCallback(path => { setChangesView({path: path || ""}); refreshChanges(); }, [refreshChanges]);
  const transcriptContext = useMemo(() => ({sessionID:id, openWeb:onOpenWeb, changes:features?.changes ? changes.data : null, openChanges:features?.changes ? openChanges : null}),
    [id, onOpenWeb, features?.changes, changes.data, openChanges]);
  const composerInput = useRef(null);
  const follow = useRef(true);
  const last = session?.turns?.at(-1);
  const running = active(last?.status);
  const persistDraftState = useCallback((nextText, nextPending, nextQueue, nextPaused, nextWaitingTurnId) => {
    const queueList = nextQueue || [];
    const paused = Boolean(nextPaused && queueList.length > 0);
    const waitingTurnId = queueList.length > 0 && !paused ? nextWaitingTurnId || null : null;
    if (nextText || nextPending || queueList.length > 0) {
      drafts.set(id, { text: nextText, pending: nextPending || null, queue: queueList, paused, waitingTurnId });
    } else {
      drafts.delete(id);
    }
  }, [id, drafts]);
  useEffect(() => {
    live.current = true;
    return () => { live.current = false; };
  }, []);
  const accept = useCallback((snapshot, expectedGeneration) => {
    if (!live.current || snapshot?.id !== id) return;
    const current = latest.current;
    if (current && snapshot.generation !== current.generation && expectedGeneration !== current.generation) return;
    const stale = Boolean(current && snapshot.generation === current.generation && snapshot.revision < current.revision);
    const acked = !review && Boolean(submission.current && (snapshot.acknowledged_request_id === submission.current.request_id || snapshot.turns?.some((turn) => turn.id === submission.current.request_id)));
    if (acked) {
      submission.current = null;
      conflictIdRef.current = null;
      setPendingMessage(null);
      setUncertain(false); setActionError(""); setSendProgress("");
    }
    let nextPaused = queuePausedRef.current;
    let nextWaitingTurnId = waitingTurnIdRef.current;
    let queueStateChanged = false;
    if (!stale && !review) {
      const reconciled = reconcileQueueWithSnapshot({
        prevTurn: current?.turns?.at(-1) || null,
        snapshot,
        queueLength: queueRef.current.length,
        paused: queuePausedRef.current,
        waitingTurnId: waitingTurnIdRef.current,
        pendingRequestId: submission.current?.request_id || null,
      });
      if (reconciled.paused !== queuePausedRef.current) {
        nextPaused = reconciled.paused;
        queuePausedRef.current = reconciled.paused;
        setQueuePaused(reconciled.paused);
        queueStateChanged = true;
      }
      if (reconciled.waitingTurnId !== waitingTurnIdRef.current) {
        nextWaitingTurnId = reconciled.waitingTurnId;
        waitingTurnIdRef.current = reconciled.waitingTurnId;
        queueStateChanged = true;
      }
    }
    if (acked || queueStateChanged) {
      persistDraftState(draftRef.current, submission.current, queueRef.current, nextPaused, nextWaitingTurnId);
    }
    if (stale) return;
    latest.current = snapshot; setSession(snapshot); onSnapshot(snapshot);
    const pending = snapshot.turns?.at(-1)?.approval?.id;
    if (checkApproval.current && pending !== checkApproval.current.id) checkApproval.current = null;
    setApprovalFeedback((old) => old?.id === pending ? old : null);
  }, [id, persistDraftState, onSnapshot, review]);
  const fetchSession = useCallback(async (signal, incremental) => {
    const checking = checkApproval.current;
    const generation = latest.current?.generation;
    const after = incremental && !checking && latest.current ? "?after=" + encodeURIComponent(latest.current.revision)
      + (generation ? "&epoch=" + encodeURIComponent(generation) : "") : "";
    try {
      const snapshot = await request(sessionPath(id) + after, { signal });
      if (signal.aborted || !live.current) return;
      if (snapshot) accept(snapshot, generation);
      if (snapshot && checking && checkApproval.current === checking && latest.current?.turns?.at(-1)?.approval?.id === checking.id) {
        checkApproval.current = null;
        setApprovalFeedback({ id: checking.id, message: mobileText("主机仍在等待这次审批。请核对参数后再次选择。") });
      }
      setWaitingSync(false);
      setReadError("");
      readFailures.current = 0; setReadProgress("");
      return active(latest.current?.turns?.at(-1)?.status) ? 1000 : 4000;
    } catch (error) {
      if (signal.aborted || !live.current) return;
      if (accessDenied(error)) onDenied(error); else if (error.status === 404 || error.status === 410) onMissing();
      else if (retryableSessionError(error) && ++readFailures.current <= sessionRetryLimit) {
        setReadError(""); setReadProgress(mobileText("{0} 正在自动重连（{1}/{2}）…", sessionFailureMessage(error), readFailures.current, sessionRetryLimit));
        return sessionRetryDelay(readFailures.current);
      } else {
        setReadProgress("");
        setReadError(sessionFailureMessage(error) + (retryableSessionError(error) ? mobileText(" 已自动重连5次，仍未恢复。可以稍后再次连接。") : ""));
      }
      return null;
    }
  }, [id, accept, onDenied, onMissing]);
  useEffect(() => {
    if (!visible || (!review && uncertain && !session?.paused)) return;
    readFailures.current = 0;
    const controller = new AbortController();
    let timer, incremental = false;
    const poll = async () => {
      const delay = await fetchSession(controller.signal, incremental);
      incremental = true;
      if (!controller.signal.aborted && delay != null) timer = setTimeout(poll, delay);
    };
    void poll();
    return () => { clearTimeout(timer); controller.abort(); };
  }, [fetchSession, visible, refresh, reload, uncertain, session?.paused, review]);
  useEffect(() => {
    if (review || !uncertain || !visible || !ready || session?.paused) return;
    const controller = new AbortController();
    setConfirming(true); setActionError(""); setReadError(""); setReadProgress("");
    const recovering = recoverPendingMessage({
      signal:controller.signal, pending:() => submission.current,
      progress:attempt => setSendProgress(mobileText("正在重连并确认消息是否送达（{0}/{1}）…", attempt, sessionRetryLimit)),
      read:async () => {
        const generation = latest.current?.generation;
        const snapshot = await request(sessionPath(id), {signal:controller.signal});
        if (!controller.signal.aborted) { accept(snapshot, generation); setReadError(""); setReadProgress(""); readFailures.current = 0; }
        return latest.current;
      },
      send:async message => {
        const generation = latest.current?.generation;
        const snapshot = await request(sessionPath(id) + "/messages", {body:message, signal:controller.signal});
        if (!controller.signal.aborted) accept(snapshot, generation);
      },
    });
    void recovering.then(confirmed => {
      if (!controller.signal.aborted && !confirmed) setActionError(mobileText("消息是否送达仍未确认。已自动重连5次，原消息已保留。再次连接后会继续确认，避免重复执行。"));
    }).catch(error => {
      if (controller.signal.aborted) return;
      if (accessDenied(error)) onDenied(error); else if ([404,410].includes(error.status)) onMissing(); else setActionError(sessionFailureMessage(error));
    }).finally(() => { if (!controller.signal.aborted) { setConfirming(false); setSendProgress(""); } });
    return () => { controller.abort(); setConfirming(false); setSendProgress(""); };
  }, [id, uncertain, visible, ready, session?.paused, accept, onDenied, onMissing, refresh, reload, review]);
  const needsConnection = !review && ready && visible && session?.terminal_available && !session.paused && session.can_send === false;
  useEffect(() => {
    if (!needsConnection) { setConnectionError(""); setConnectionProgress(""); return; }
    setConnectionError("");
    const controller = new AbortController();
    let timer;
    let started = Date.now();
    let failures = 0;
    const connect = async () => {
      let delay = 1000;
      try {
        const generation = latest.current?.generation;
        const snapshot = await request(sessionPath(id) + "/open", { body: {automatic:true}, signal:controller.signal });
        if (controller.signal.aborted) return;
        if (snapshot) accept(snapshot, generation);
        failures = 0; setConnectionProgress(snapshot?.connection_waiting ? snapshot.connection_notice || "" : "");
        if (snapshot?.paused || snapshot?.can_send) return;
        if (snapshot?.connection_waiting) started = Date.now();
        if (!snapshot?.connection_waiting && Date.now() - started > 60000) {
          setConnectionError(mobileText("会话连接暂未就绪，请重试。"));
          return;
        }
      } catch (error) {
        if (controller.signal.aborted) return;
        if (accessDenied(error)) { onDenied(error); return; }
        if (retryableSessionError(error) && ++failures <= sessionRetryLimit) {
          setConnectionProgress(mobileText("正在恢复会话连接（{0}/{1}）…", failures, sessionRetryLimit));
          delay = sessionRetryDelay(failures);
        } else if (error.status !== 409 || Date.now() - started > 60000) {
          setConnectionProgress("");
          setConnectionError(sessionFailureMessage(error) + (retryableSessionError(error) ? mobileText(" 已自动重连5次，可以稍后再次连接。") : "")); return;
        }
      }
      timer = setTimeout(connect, delay);
    };
    void connect();
    return () => { controller.abort(); clearTimeout(timer); };
  }, [id, needsConnection, accept, onDenied, refresh, reload]);
  useEffect(() => {
    if (follow.current && transcript.current) transcript.current.scrollTop = transcript.current.scrollHeight;
  }, [session?.revision, queue.length, pendingMessage?.request_id]);
  useEffect(() => {
    const input = composerInput.current;
    if (!input) return;
    input.style.height = "24px";
    input.style.height = Math.min(input.scrollHeight, 144) + "px";
  }, [draft]);
  // Resolves true once the message was sent, is being confirmed or waits in
  // the queue; false when it came back (shared messages leave the draft as is).
  const dispatchMessage = useCallback(async (item, shared = false) => {
    if (actionBusy.current) return false;
    actionBusy.current = true; setBusy(true); setActionError("");
    setSendProgress(mobileText("正在发送消息…"));
    try {
      follow.current = true;
      const generation = latest.current?.generation;
      submission.current = item;
      setPendingMessage(item);
      if (queueRef.current.length > 0 && !queuePausedRef.current) {
        waitingTurnIdRef.current = item.request_id;
      }
      persistDraftState(draftRef.current, item, queueRef.current, queuePausedRef.current, waitingTurnIdRef.current);
      const snapshot = await request(sessionPath(id) + "/messages", { body: item });
      if (live.current) { conflictIdRef.current = null; accept(snapshot, generation); setReload(n => n + 1); }
      return true;
    } catch (error) {
      if (!live.current) return false;
      if (accessDenied(error)) onDenied(error);
      else if (submission.current) {
        const reconciled = reconcileDispatchError({
          error,
          item,
          draft: draftRef.current,
          queue: queueRef.current,
          previousConflictId: conflictIdRef.current,
        });
        const next = shared && reconciled.draft === item.text && draftRef.current !== item.text ? {...reconciled, draft: draftRef.current} : reconciled;
        conflictIdRef.current = next.conflictId;
        if (!next.keepPending) {
          submission.current = null;
          setPendingMessage(null);
        }
        if (next.draft !== draftRef.current) {
          draftRef.current = next.draft;
          setDraft(next.draft);
        }
        if (next.queue !== queueRef.current) {
          queueRef.current = next.queue;
          setQueue(next.queue);
        }
        const nextPaused = next.paused || queuePausedRef.current;
        if (next.paused && !queuePausedRef.current) {
          queuePausedRef.current = true;
          setQueuePaused(true);
        }
        if (nextPaused || queueRef.current.length === 0) {
          waitingTurnIdRef.current = null;
        } else if (next.keepPending) {
          waitingTurnIdRef.current = item.request_id;
        } else {
          waitingTurnIdRef.current = activeTurnIdForQueue(latest.current, submission.current);
        }
        setWaitingSync(next.waitingSync);
        persistDraftState(draftRef.current, submission.current, queueRef.current, nextPaused, waitingTurnIdRef.current);
        setUncertain(next.uncertain);
        setActionError(next.actionError);
        if (!next.uncertain) setSendProgress("");
        if (next.reload) setReload((n) => n + 1);
        return next.keepPending || next.queue.some(queued => queued.request_id === item.request_id);
      }
      return false;
    } finally { actionBusy.current = false; if (live.current) setBusy(false); }
  }, [id, accept, onDenied, persistDraftState]);
  const removeQueued = useCallback((requestId) => {
    const nextQueue = removeQueuedMessage(queueRef.current, requestId);
    queueRef.current = nextQueue;
    setQueue(nextQueue);
    let nextPaused = queuePausedRef.current;
    if (nextQueue.length === 0) {
      nextPaused = false;
      queuePausedRef.current = false;
      waitingTurnIdRef.current = null;
      conflictIdRef.current = null;
      setQueuePaused(false);
      setWaitingSync(false);
    }
    persistDraftState(draftRef.current, submission.current, nextQueue, nextPaused, waitingTurnIdRef.current);
  }, [persistDraftState]);
  const retry = useCallback((waitForSync = false) => {
    readFailures.current = 0;
    setReadError("");
    setConnectionError("");
    if (waitForSync) setWaitingSync(true);
    setReload((n) => n + 1);
  }, []);
  const resumeQueue = useCallback(() => {
    conflictIdRef.current = null;
    queuePausedRef.current = false;
    waitingTurnIdRef.current = queueRef.current.length > 0 ? activeTurnIdForQueue(latest.current, submission.current) : null;
    setQueuePaused(false);
    setWaitingSync(false);
    setActionError("");
    persistDraftState(draftRef.current, submission.current, queueRef.current, false, waitingTurnIdRef.current);
    if (shouldRetryOnQueueAction({ readError, connectionError, uncertain, confirming })) {
      retry(!uncertain);
    }
  }, [persistDraftState, readError, connectionError, uncertain, confirming, retry]);
  useEffect(() => {
    if (review || !canDrainQueue({
      visible,
      ready,
      session,
      running,
      busy: busy || actionBusy.current,
      confirming,
      uncertain,
      readProgress,
      readError,
      waitingSync,
      queueLength: queue.length,
      queuePaused,
    })) return;
    const { head, rest } = dequeueMessage(queueRef.current);
    if (!head) return;
    queueRef.current = rest;
    setQueue(rest);
    waitingTurnIdRef.current = rest.length > 0 ? head.request_id : null;
    persistDraftState(draftRef.current, submission.current, rest, queuePausedRef.current, waitingTurnIdRef.current);
    void dispatchMessage(head);
  }, [visible, ready, session, running, busy, confirming, uncertain, readProgress, readError, waitingSync, queue, queuePaused, dispatchMessage, persistDraftState, review]);
  const send = async (event) => {
    event?.preventDefault();
    const text = draft.trim();
    if (!text || !ready || !session || session.single_turn || session.paused || session.can_send === false) return;
    draftRef.current = "";
    setDraft("");
    await submitText(text);
  };
  // Sends now or queues, like the composer; the draft stays untouched.
  const submitText = async (text, shared = false) => {
    const item = { request_id: crypto.randomUUID(), text };
    follow.current = true;
    if (canSendImmediately({
      running,
      busy: actionBusy.current || busy,
      confirming,
      uncertain,
      readProgress,
      readError,
      waitingSync,
      queueLength: queueRef.current.length,
      queuePaused: queuePausedRef.current,
    })) {
      return dispatchMessage(item, shared);
    }
    const nextQueue = enqueueMessage(queueRef.current, item);
    queueRef.current = nextQueue;
    setQueue(nextQueue);
    if (!waitingTurnIdRef.current && !queuePausedRef.current) {
      waitingTurnIdRef.current = activeTurnIdForQueue(latest.current, submission.current);
    }
    persistDraftState(draftRef.current, submission.current, nextQueue, queuePausedRef.current, waitingTurnIdRef.current);
    if (shouldRetryOnQueueAction({
      readError,
      connectionError,
      uncertain,
      confirming,
      queuePaused: queuePausedRef.current,
    })) {
      retry(!uncertain);
    }
    return true;
  };
  // A message shared from another app, sent once the session can take it.
  const takenOutgoing = useRef("");
  useEffect(() => {
    if (review || !outgoing || takenOutgoing.current === outgoing.key || !ready || !session) return;
    if (session.single_turn || session.paused) { takenOutgoing.current = outgoing.key; outgoing.settle(false); return; }
    if (session.can_send === false) return;
    takenOutgoing.current = outgoing.key;
    outgoing.take();
    void submitText(outgoing.text, true).then(ok => outgoing.settle(ok), () => outgoing.settle(false));
  });
  const stop = async () => {
    if (actionBusy.current || latest.current?.paused || last?.status !== "running") return;
    if (queueRef.current.length > 0 && !queuePausedRef.current) {
      queuePausedRef.current = true;
      waitingTurnIdRef.current = null;
      setQueuePaused(true);
      persistDraftState(draftRef.current, submission.current, queueRef.current, true, null);
    }
    actionBusy.current = true; setBusy(true); setActionError("");
    const generation = latest.current?.generation;
    try { accept(await request(sessionPath(id) + "/stop", { body: { request_id: last.id } }), generation); }
    catch (error) {
      if (!live.current) return;
      if (accessDenied(error)) onDenied(error);
      else { setActionError(error.message); setReload((n) => n + 1); }
    } finally { actionBusy.current = false; if (live.current) setBusy(false); }
  };
  const decide = async (turnId, approvalId, allow) => {
    const turn = latest.current?.turns?.at(-1);
    if (actionBusy.current || latest.current?.paused || checkApproval.current?.id === approvalId || turn?.id !== turnId || turn?.status !== "running" || turn.approval?.id !== approvalId) return;
    actionBusy.current = true; setBusy(true); setApprovalFeedback(null);
    try {
      const generation = latest.current?.generation;
      accept(await request(sessionPath(id) + "/approval", { body: { request_id: turnId, approval_id: approvalId, allow } }), generation);
    } catch (error) {
      if (!live.current) return;
      if (accessDenied(error)) onDenied(error);
      else if (latest.current?.turns?.at(-1)?.approval?.id === approvalId) {
        const checking = { id: approvalId, checking: true, message: error.status === 409 ? mobileText("这次请求的状态已变化，正在重新读取。") : mobileText("审批结果尚未确认，正在重新读取主机状态。") };
        checkApproval.current = checking; setApprovalFeedback(checking); retry();
      }
    } finally { actionBusy.current = false; if (live.current) setBusy(false); }
  };
  const showPending = Boolean(pendingMessage && !session?.turns?.some((turn) => turn.id === pendingMessage.request_id));
  const willQueue = !canSendImmediately({
    running,
    busy,
    confirming,
    uncertain,
    readProgress,
    readError,
    waitingSync,
    queueLength: queue.length,
    queuePaused,
  });
  const chatTitle = session?.title || mobileText("Claude Code 会话");
  const headerContent = <>
    <div className="chat-header chat-header--inline">
      {onBack && <button type="button" className="icon-button" aria-label={mobileText("返回会话列表")} onClick={onBack}><ArrowLeft size={18} /></button>}
      <div className="chat-title">
        <h1 title={session?.workspace ? `${chatTitle} — ${session.workspace}` : chatTitle}>{chatTitle}</h1>
        {session && <small role="status">{[projectName?.(session.workspace), statusLabel(session)].filter(Boolean).join(" · ")}</small>}
      </div>
    </div>
    {session && <SessionAccount id={id} request={request} paused={session.paused} onChanged={() => setReload(n => n + 1)} inline minimal />}
    <ChatHeaderExtras session={session} wide={wide} features={features} changes={changes.data} onChanges={() => openChanges("")} />
  </>;
  return <>
    {headerSlot ? createPortal(headerContent, headerSlot) : <section className="chat-header chat-header--bar">{headerContent}</section>}
    {!uncertain && (readError || connectionError) && <Notice onRetry={() => retry(true)} label={mobileText("再次连接")}>{readError || connectionError}</Notice>}
    {(sendProgress || connectionProgress || readProgress) && <p className="note" role="status">{sendProgress || tr(connectionProgress) || readProgress}</p>}
    {session?.connection_notice && session.connection_notice !== connectionProgress && <Notice>{mobileBackendText(session.connection_notice)}</Notice>}
    {session?.history_truncated && <p className="note">{mobileText("手机显示的历史已截断，完整内容保存在电脑 Claude Code 中。")}</p>}
    <section className="transcript" ref={transcript} aria-label={mobileText("会话消息")} onScroll={(e) => {
      const box = e.currentTarget; follow.current = box.scrollHeight - box.scrollTop - box.clientHeight < 64;
    }}>
      {!session && !readError && <Empty icon={LoaderCircle} title={mobileText("正在读取会话…")} />}
      {session && !session.turns?.length && !showPending && !queue.length && <Empty icon={Terminal} title={mobileText("发送第一条消息")}>{mobileText("Claude Code 会在所选项目中处理你的请求。")}</Empty>}
      <TranscriptContext.Provider value={transcriptContext}>{session?.turns?.map((turn) => <React.Fragment key={turn.id}>
        <article className="message user" aria-label={mobileText("你的消息")}><UserMessageBody text={turn.prompt} /></article>
        <article className="message" aria-label={mobileText("回复")}>
          <ToolActivity tools={turn.tools} />
          <ToolChanges tools={turn.tools} />
          {turn.text && <MessageBody text={turn.text} />}
          {turn.truncated && <p className="note">{mobileText("本轮输出超过记录上限，仅显示已保存的部分。")}</p>}
          {!turn.text && !turn.approval && active(turn.status) && <p className="note">{mobileText("等待输出…")}</p>}
          {turn.id === last.id && turn.status === "running" && turn.approval?.id && <Approval
            key={turn.approval.id} approval={turn.approval} busy={busy || session.paused} feedback={approvalFeedback?.id === turn.approval.id ? approvalFeedback : null}
            onDecide={(allow) => decide(turn.id, turn.approval.id, allow)} />}
          {turn.error && <div className="turn-error">{turn.error}</div>}
          {turn.denied_tools?.length > 0 && <div className="turn-tools">{mobileText("以下工具需要授权，本次调用已拒绝。")}<span>{turn.denied_tools.join("、")}</span></div>}
          {["failed", "interrupted", "stopped"].includes(turn.status) && <p className="note">{labels[turn.status]}</p>}
        </article>
      </React.Fragment>)}
      {!review && showPending && <article className="message user queued" aria-label={mobileText("正在发送的消息")}>
        <div className="queued-meta">
          <span>{uncertain ? (confirming ? mobileText("确认送达中…") : mobileText("送达未确认")) : mobileText("发送中…")}</span>
        </div>
        <UserMessageBody text={pendingMessage.text} pending />
      </article>}
      {!review && queue.map((item, index) => <article key={item.request_id} className="message user queued" aria-label={mobileText("排队待发消息")}>
        <div className="queued-meta">
          <span>{queuePaused ? mobileText("已暂停排队 · 第 {0} 条", index + 1) : mobileText("排队中 · 第 {0} 条", index + 1)}</span>
          <div className="queued-actions">
            {queuePaused && index === 0 && <button type="button" className="queued-resume" onClick={resumeQueue}>{mobileText("继续发送")}</button>}
            <button type="button" className="queued-cancel" aria-label={mobileText("取消排队消息")} title={mobileText("取消发送")} onClick={() => removeQueued(item.request_id)}><X size={14} /></button>
          </div>
        </div>
        <UserMessageBody text={item.text} pending />
      </article>)}</TranscriptContext.Provider>
    </section>
    {review ? <div className="compose">
      <button className="action secondary" type="button" onClick={onLeaveReview}>{mobileText("返回会话列表")}</button>
    </div> : <form className="compose" onSubmit={send}>
      {actionError && <Notice onRetry={uncertain ? () => retry(false) : undefined} label={mobileText("再次连接")}>{tr(actionError)}</Notice>}
      {session?.single_turn && <p className="note">{mobileText("当前凭据或路由只能验证本轮。请返回会话列表，新建会话后继续。")}</p>}
      {!ready && <p className="note">{mobileText("请在电脑上启动 Cage 环境。")}</p>}
      {session?.paused && <PausedSession id={id} request={request} disabled={!ready || busy}
        onContinued={snapshot => accept(snapshot, session.generation)} />}
      <div className="composer-field">
        <textarea ref={composerInput} aria-label={mobileText("消息")} rows="1" placeholder={session?.paused ? tr("Claude 已暂停") : running ? mobileText("正在运行，可继续输入排队发送") : willQueue ? mobileText("可继续输入，将按顺序排队发送") : mobileText("给 Claude Code 发消息")} value={draft} disabled={!canEditDraft({ ready, session })}
          onChange={(e) => {
            const value = e.target.value;
            draftRef.current = value;
            persistDraftState(value, submission.current, queueRef.current, queuePausedRef.current, waitingTurnIdRef.current);
            setDraft(value);
          }} onKeyDown={(e) => {
            if (e.key === "Enter" && !e.nativeEvent.isComposing && (e.ctrlKey || e.metaKey)) { e.preventDefault(); void send(); }
          }} />
        {running && !session?.paused && <button type="button" className={draft.trim() ? "composer-action secondary" : "composer-action"} aria-label={last.status === "stopping" ? mobileText("正在停止") : mobileText("停止运行")} title={last.status === "stopping" ? mobileText("正在停止") : mobileText("停止运行")} disabled={busy || last.status !== "running"} onClick={stop}><Square size={17} /></button>}
        {(!running || draft.trim()) && <button type="submit" className="composer-action" aria-label={willQueue ? mobileText("加入待发队列") : mobileText("发送")} title={willQueue ? mobileText("加入待发队列") : mobileText("发送")} disabled={!ready || !session || session.single_turn || session.paused || session.can_send === false || !draft.trim()}><ArrowUp size={21} /></button>}
      </div>
    </form>}
    {changesView && <ChangesPage changes={changes.data} error={changes.error} loading={changes.loading} focus={changesView.path} wide={wide}
      onBack={() => setChangesView(null)} onRetry={refreshChanges} />}
  </>;
}

function Approval({ approval, busy, feedback, onDecide }) {
  let input = null;
  if (approval.input && typeof approval.input === "object" && !Array.isArray(approval.input)) {
    try {
      // Keep direction-control characters visible when reviewing command text.
      input = JSON.stringify(approval.input, null, 2).replace(/[\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069]/g, c => "\\u" + c.charCodeAt(0).toString(16).padStart(4, "0"));
    } catch { /* An unreadable argument object cannot be approved. */ }
  }
  return <section className="approval" aria-label={mobileText("工具审批")}>
    <h2>{mobileText("允许使用 {0}？", approval.tool)}</h2>
    {input === null ? <p className="note">{mobileText("无法显示完整参数，请拒绝或重新读取。")}</p>
      : <pre tabIndex={0} aria-label={approval.preview ? mobileText("工具参数预览") : mobileText("完整工具参数")}>{input}</pre>}
    {approval.preview && <p className="note">{mobileText("参数预览由 Claude Code 提供。若显示省略内容，请在电脑查看完整参数后处理。")}</p>}
    {feedback && <p className="note" role="status">{feedback.message}</p>}
    <div className="approval-actions">
      <button type="button" className="action secondary" disabled={busy || feedback?.checking} onClick={() => onDecide(false)}>{mobileText("拒绝")}</button>
      <button type="button" className="action primary" disabled={busy || feedback?.checking || input === null} onClick={() => onDecide(true)}>{mobileText("允许一次")}</button>
    </div>
  </section>;
}

createRoot(document.getElementById("root")).render(<><IconHints /><App /></>);
