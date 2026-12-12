import ActivityKit
import SwiftUI
import WidgetKit

struct CageLiveWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: CageActivityAttributes.self) { context in
            let content = context.isStale ? CageActivityAttributes.ContentState(state: "stale", since: 0) : context.state
            let review = context.isStale ? nil : context.attributes.reviewURL
            CageActivityCard(content: content, reviewURL: review)
                .activityBackgroundTint(.black.opacity(0.72))
                .activitySystemActionForegroundColor(.white)
                .widgetURL(review)
        } dynamicIsland: { context in
            let content = context.isStale ? CageActivityAttributes.ContentState(state: "stale", since: 0) : context.state
            let review = context.isStale ? nil : context.attributes.reviewURL
            let display = CageActivityDisplay(content: content)
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {CageActivityHeader(display: display, badge: false)}
                DynamicIslandExpandedRegion(.trailing) {display.badge}
                DynamicIslandExpandedRegion(.bottom) {
                    CageActivityDetail(display: display, url: review, buttonHeight: 42)
                }
            } compactLeading: {
                CageActivityMark(size: 22)
            } compactTrailing: {
                display.compact
            } minimal: {
                CageActivityMark(size: 22, outline: display.waiting ? display.ink : .clear)
            }.widgetURL(review)
        }
    }
}
