// CageWidgets: home screen (small, medium) and lock screen (circular, rectangular) widgets.
// Everything is read from the App Group snapshot.json the app writes; the app reloads the timelines.
import AppIntents
import SwiftUI
import WidgetKit

struct SelectComputerIntent: WidgetConfigurationIntent {
    static var title: LocalizedStringResource = "选择电脑"
    static var description = IntentDescription("选择小组件显示哪台电脑。")
    @Parameter(title: "电脑") var computer: ComputerEntity?
}

struct CageEntry: TimelineEntry {
    let date: Date
    let state: WidgetState
    let computerID: String?
    var computer: WidgetComputer? {state.computer(computerID)}
}

/// Times are relative to the entry date ("昨天 23:10"); refresh around midnight and every 30 minutes.
private func nextRefresh(after date: Date) -> Date {
    let midnight = Calendar.current.startOfDay(for: date.addingTimeInterval(86400))
    return min(date.addingTimeInterval(30 * 60), midnight.addingTimeInterval(5))
}

struct ComputerProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> CageEntry {
        CageEntry(date: Date(), state: WidgetState(snapshot: nil, hideTitles: true), computerID: nil)
    }
    func snapshot(for configuration: SelectComputerIntent, in context: Context) async -> CageEntry {
        CageEntry(date: Date(), state: .load(), computerID: configuration.computer?.id)
    }
    func timeline(for configuration: SelectComputerIntent, in context: Context) async -> Timeline<CageEntry> {
        let now = Date()
        return Timeline(entries: [CageEntry(date: now, state: .load(), computerID: configuration.computer?.id)],
                        policy: .after(nextRefresh(after: now)))
    }
}

struct OverviewProvider: TimelineProvider {
    func placeholder(in context: Context) -> CageEntry {
        CageEntry(date: Date(), state: WidgetState(snapshot: nil, hideTitles: true), computerID: nil)
    }
    func getSnapshot(in context: Context, completion: @escaping (CageEntry) -> Void) {
        completion(CageEntry(date: Date(), state: .load(), computerID: nil))
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<CageEntry>) -> Void) {
        let now = Date()
        completion(Timeline(entries: [CageEntry(date: now, state: .load(), computerID: nil)], policy: .after(nextRefresh(after: now))))
    }
}

struct ComputerWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: CageEntry
    var body: some View {
        let computer = entry.computer
        let link = computer?.link ?? CageLink.open(device: nil, session: nil)
        switch family {
        case .accessoryCircular:
            WidgetCircularView(computer: computer)
                .containerBackground(for: .widget) {Color.clear}
                .widgetURL(link)
        case .accessoryRectangular:
            WidgetRectangularView(state: entry.state, computer: computer, now: entry.date)
                .containerBackground(for: .widget) {Color.clear}
                .widgetURL(link)
        default:
            WidgetSmallView(state: entry.state, computer: computer, now: entry.date)
                .containerBackground(ShareInk.card, for: .widget)
                .widgetURL(link)
        }
    }
}

struct ComputerWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: "CageComputer", intent: SelectComputerIntent.self, provider: ComputerProvider()) {entry in
            ComputerWidgetView(entry: entry)
        }
        .configurationDisplayName("电脑状态")
        .description("一台电脑上等你批准和运行中的会话。")
        .supportedFamilies([.systemSmall, .accessoryCircular, .accessoryRectangular])
    }
}

struct OverviewWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "CageOverview", provider: OverviewProvider()) {entry in
            WidgetMediumView(state: entry.state, now: entry.date)
                .containerBackground(ShareInk.card, for: .widget)
                .widgetURL(CageLink.open(device: nil, session: nil))
        }
        .configurationDisplayName("所有电脑")
        .description("每台电脑的会话状态。")
        .supportedFamilies([.systemMedium])
    }
}

@main
struct CageWidgetBundle: WidgetBundle {
    var body: some Widget {
        ComputerWidget()
        OverviewWidget()
        CageLiveWidget()
    }
}
