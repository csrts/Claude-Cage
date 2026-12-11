import React from "react";

// Right side of the 52pt chat header. Reserved for the "changes" (+48 −12) and
// "usage" (31.2k tokens) pills of the changes & usage feature; it renders
// nothing until that feature fills it in.
//   session: the current session snapshot (may be null while loading)
//   wide:    true in the two-column layout (show "+48 −12 改动" / "31.2k tokens");
//            false in the single column (show "+48 −12" and the gauge icon only)
// Pills are 32pt tall with a 44pt hit area; wrap them in
// <div className="chat-header-extras">…</div> so they keep the header's spacing.
export function ChatHeaderExtras({ session, wide }) {
  void session; void wide;
  return null;
}
