import { mobileLocale, mobileText } from "./language.mjs";
import React, { useEffect, useRef, useState } from "react";
import { Gauge } from "lucide-react";
import { request } from "./transport.mjs";
import { changesTotals, formatTokens, quotaPercent, quotaTone, resetTime, sessionTokens } from "./session-changes.mjs";
import { ChangeCounts, numberFormat } from "./session-changes-view";

// Right side of the 52pt chat header: the "changes" (+48 −12) and "usage"
// (31.2k tokens) pills.
//   session:  the current session snapshot (may be null while loading)
//   wide:     true in the two-column layout (show "+48 −12 改动" / "31.2k tokens");
//             false in the single column (show "+48 −12" and the gauge icon only)
//   features: host capability flags {changes, usage}; a missing flag (older
//             host) keeps the pills but explains that the computer needs an update
//   changes:  the session's changes (GET /sessions/{id}/changes) or null
//   onChanges: opens the "本次改动" page
// Pills are 32pt tall with a 44pt hit area.
export function ChatHeaderExtras({ session, wide, features, changes, onChanges }) {
  const [popover, setPopover] = useState("");
  const root = useRef(null);
  useEffect(() => {
    if (!popover) return;
    const outside = event => { if (!root.current?.contains(event.target)) setPopover(""); };
    const escape = event => { if (event.key === "Escape") setPopover(""); };
    document.addEventListener("click", outside, true);
    document.addEventListener("keydown", escape);
    return () => { document.removeEventListener("click", outside, true); document.removeEventListener("keydown", escape); };
  }, [popover]);
  if (!session) return null;
  const totals = changesTotals(changes);
  const showCounts = features?.changes && totals.files > 0;
  const tokens = features?.usage ? sessionTokens(session.usage) : null;
  const toggle = kind => setPopover(old => old === kind ? "" : kind);
  return <div className="chat-header-extras" ref={root}>
    <button type="button" className={"header-pill" + (showCounts ? "" : " quiet")}
      aria-label={showCounts ? mobileText("改动：{0} 个文件，新增 {1} 行，删除 {2} 行", totals.files, totals.added, totals.removed) : mobileText("改动")}
      aria-expanded={features?.changes ? undefined : popover === "update"}
      onClick={() => features?.changes ? (setPopover(""), onChanges()) : toggle("update")}>
      {showCounts ? <><ChangeCounts added={totals.added} removed={totals.removed} />{wide && <span className="pill-word">{mobileText("改动")}</span>}</>
        : mobileText("改动")}
    </button>
    <button type="button" className={"header-pill" + (wide && tokens !== null ? "" : " icon")} aria-haspopup="dialog" aria-expanded={popover === "usage" || popover === "update-usage"}
      aria-label={tokens !== null ? mobileText("用量：{0} tokens", formatTokens(tokens)) : mobileText("用量")}
      onClick={() => toggle(features?.usage ? "usage" : "update-usage")}>
      {wide && tokens !== null ? mobileText("{0} tokens", formatTokens(tokens)) : <Gauge size={16} aria-hidden="true" />}
      {wide && tokens === null && <span className="pill-word">{mobileText("用量")}</span>}
    </button>
    {popover === "usage" && <UsagePopover session={session} />}
    {(popover === "update" || popover === "update-usage") && <div className="header-popover" role="dialog" aria-label={mobileText("需要更新电脑端")}>
      <p className="popover-note">{mobileText("请更新电脑端 Cage 后才能查看改动和用量")}</p>
    </div>}
  </div>;
}

function UsagePopover({ session }) {
  const [quota, setQuota] = useState(null);
  const [error, setError] = useState("");
  useEffect(() => {
    const controller = new AbortController();
    let timer;
    const load = async again => {
      try {
        const value = await request("/usage?session=" + encodeURIComponent(session.id), { signal: controller.signal });
        if (controller.signal.aborted) return;
        setQuota(value || { available: false }); setError("");
        if (value?.refreshing && again) timer = setTimeout(() => load(false), 3000);
      } catch (failure) {
        if (!controller.signal.aborted) setError(failure.message);
      }
    };
    void load(true);
    return () => { controller.abort(); clearTimeout(timer); };
  }, [session.id]);
  const usage = session.usage;
  const count = value => usage && Number.isFinite(value) ? numberFormat.format(value) : "—";
  const five = quota?.available ? quota.five_hour : null;
  const percent = five && Number.isFinite(five.used_percentage) ? five.used_percentage : null;
  const reset = five?.resets_at ? resetTime(five.resets_at, Date.now(), mobileLocale) : "";
  return <div className="header-popover usage-popover" role="dialog" aria-label={mobileText("用量")}>
    <h2>{mobileText("本次会话")}</h2>
    <dl className="usage-counts">
      <dt>{mobileText("输入")}</dt><dd>{count(usage?.input)}</dd>
      <dt>{mobileText("输出")}</dt><dd>{count(usage?.output)}</dd>
    </dl>
    <h2>{mobileText("账号额度（5 小时）")}</h2>
    {!quota && !error ? <p className="popover-note" role="status">{mobileText("正在读取额度…")}</p>
      : error && !quota ? <p className="popover-note" role="alert">{error}</p>
      : percent === null ? <p className="popover-note">{mobileText("电脑端没有提供额度信息")}</p>
      : <>
        <div className={"quota-bar " + quotaTone(percent)} role="progressbar" aria-valuemin={0} aria-valuemax={100} aria-valuenow={quotaPercent(percent)}
          aria-label={mobileText("账号额度（5 小时）")}><span style={{ width: quotaPercent(percent) + "%" }} /></div>
        <p className="quota-line">{reset ? mobileText("已用 {0}% · {1} 重置", quotaPercent(percent), reset) : mobileText("已用 {0}%", quotaPercent(percent))}</p>
      </>}
  </div>;
}
