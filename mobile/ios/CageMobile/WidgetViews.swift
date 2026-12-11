// Widget model and views, shared by the CageWidgets extension and the app (simulator widget gallery).
// Data comes from the App Group snapshot.json (.airbuild/share-contract.md); see cage-design-b12.md §2.
import Foundation
import SwiftUI
import WidgetKit

// MARK: - Model

struct WidgetComputer: Identifiable {
    let id: String
    let name: String
    let online: Bool
    let lastOnline: Date?
    /// Waiting sessions, the one that has waited longest first.
    let waiting: [ShareSnapshot.Session]
    let running: Int
    var urgent: ShareSnapshot.Session? {waiting.first}
    var link: URL {CageLink.open(device: id, session: online ? urgent?.id : nil)}
}

struct WidgetState {
    var updated: Date?
    var computers: [WidgetComputer]
    /// App lock on: session titles stay out of widgets.
    var hideTitles: Bool

    /// A computer counts as online if it was connected when the app last wrote the snapshot.
    static let onlineSlack: TimeInterval = 10 * 60

    init(snapshot: ShareSnapshot?, hideTitles: Bool) {
        self.hideTitles = hideTitles
        guard let snapshot else {updated = nil; computers = []; return}
        updated = Date(timeIntervalSince1970: snapshot.updated)
        computers = snapshot.devices.map {device in
            let online = (device.lastOnline ?? 0) >= snapshot.updated - Self.onlineSlack
            return WidgetComputer(id: device.id, name: device.name, online: online,
                                  lastOnline: device.lastOnline.map {Date(timeIntervalSince1970: $0)},
                                  waiting: device.sessions.filter {$0.status == "waiting"}.sorted {$0.updated < $1.updated},
                                  running: device.sessions.filter {$0.status == "running"}.count)
        }
        // Waiting first, then online, then most recently seen.
        computers.sort {a, b in
            let wa = a.online ? a.waiting.count : 0, wb = b.online ? b.waiting.count : 0
            if (wa > 0) != (wb > 0) {return wa > 0}
            if a.online != b.online {return a.online}
            return (a.lastOnline ?? .distantPast) > (b.lastOnline ?? .distantPast)
        }
    }

    static func load() -> WidgetState {
        WidgetState(snapshot: ShareStore.readSnapshot(), hideTitles: ShareStore.lockEnabled)
    }

    /// The configured computer, or the most relevant one when none is configured (or it is gone).
    func computer(_ id: String?) -> WidgetComputer? {
        if let id, let match = computers.first(where: {$0.id == id}) {return match}
        return computers.first
    }
}

enum CageLink {
    /// cagemobile://open?device=<id>[&session=<id>]
    static func open(device: String?, session: String?) -> URL {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        func q(_ value: String) -> String {value.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""}
        var query: [String] = []
        if let device, !device.isEmpty {query.append("device=" + q(device))}
        if let session, !session.isEmpty {query.append("session=" + q(session))}
        return URL(string: "cagemobile://open" + (query.isEmpty ? "" : "?" + query.joined(separator: "&")))!
    }
}

enum WidgetText {
    static var locale: Locale {Locale(identifier: Bundle.main.preferredLocalizations.first ?? "zh-Hans")}
    static var zh: Bool {(Bundle.main.preferredLocalizations.first ?? "zh-Hans").hasPrefix("zh")}

    /// "10:42", "昨天 23:10", "12月9日 23:10".
    static func clock(_ date: Date, now: Date = Date()) -> String {
        let calendar = Calendar.current
        let time = DateFormatter()
        time.locale = locale
        time.dateFormat = "HH:mm"
        let hm = time.string(from: date)
        if calendar.isDate(date, inSameDayAs: now) {return hm}
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            return String(localized: "昨天 \(hm)")
        }
        let day = DateFormatter()
        day.locale = locale
        day.setLocalizedDateFormatFromTemplate("MMMd")
        return day.string(from: date) + " " + hm
    }
    static func updated(_ date: Date?, now: Date = Date()) -> String {
        guard let date else {return ""}
        let time = clock(date, now: now)
        return String(localized: "\(time) 更新")
    }
    static func seen(_ date: Date?, now: Date = Date()) -> String {
        guard let date else {return String(localized: "还没有在线记录")}
        let time = clock(date, now: now)
        return String(localized: "\(time) 在线")
    }
    static func running(_ count: Int) -> String {String(localized: "\(count) 个运行中")}
    static func waitingShort(_ count: Int) -> String {String(localized: "\(count) 个等批准")}
    static func waitingLong(_ count: Int) -> String {String(localized: "\(count) 个会话等你批准")}
    static func status(_ value: String) -> String {
        switch value {
        case "waiting": return String(localized: "等待审批")
        case "running": return String(localized: "运行中")
        case "done": return String(localized: "已完成")
        default: return String(localized: "空闲")
        }
    }
    static func join(_ parts: [String]) -> String {parts.filter {!$0.isEmpty}.joined(separator: zh ? "，" : ", ")}

    /// VoiceOver: "MacBook Pro，1 个会话等你批准，2 个运行中，10:42 更新".
    static func label(_ computer: WidgetComputer, updated: Date?, now: Date) -> String {
        guard computer.online else {return join([computer.name, String(localized: "电脑不在线"), seen(computer.lastOnline, now: now)])}
        var parts = [computer.name]
        if !computer.waiting.isEmpty {parts.append(waitingLong(computer.waiting.count))}
        if computer.running > 0 {parts.append(running(computer.running))}
        if computer.waiting.isEmpty, computer.running == 0 {parts.append(String(localized: "没有进行中的会话"))}
        parts.append(self.updated(updated, now: now))
        return join(parts)
    }
    static func waitingLine(_ session: ShareSnapshot.Session, hideTitle: Bool) -> String {
        let action: String
        if let tool = session.tool?.trimmingCharacters(in: .whitespacesAndNewlines), !tool.isEmpty {
            let name = String(tool.prefix(40))
            action = String(localized: "要运行 \(name)")
        } else {
            action = String(localized: "等你批准")
        }
        if hideTitle {return action}
        return session.title + " · " + action
    }
}

enum WidgetInk {
    static let grayDot = Color(uiColor: UIColor {
        $0.userInterfaceStyle == .dark ? UIColor(red: 0.43, green: 0.45, blue: 0.42, alpha: 1)
            : UIColor(red: 0.71, green: 0.72, blue: 0.69, alpha: 1)
    })
    static func dot(_ computer: WidgetComputer) -> Color {
        computer.online ? ShareInk.greenDot : grayDot
    }
}

private struct StatusDot: View {
    let color: Color
    var body: some View {Circle().fill(color).frame(width: 8, height: 8)}
}

// MARK: - Small: one computer

struct WidgetSmallView: View {
    let state: WidgetState
    let computer: WidgetComputer?
    var now = Date()

    var body: some View {
        if let computer {
            content(computer)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(WidgetText.label(computer, updated: state.updated, now: now))
        } else {
            WidgetEmptyView(compact: true)
        }
    }

    private func content(_ computer: WidgetComputer) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                StatusDot(color: WidgetInk.dot(computer))
                Text(computer.name).font(.system(size: 12, weight: .semibold)).foregroundStyle(ShareInk.muted).lineLimit(1)
            }
            Spacer(minLength: 4)
            if !computer.online {
                Image(systemName: "desktopcomputer").font(.system(size: 26)).foregroundStyle(ShareInk.muted)
                    .padding(.bottom, 6)
                Text("电脑不在线").font(.system(size: 13, weight: .semibold)).foregroundStyle(ShareInk.ink)
                Text(WidgetText.seen(computer.lastOnline, now: now)).font(.system(size: 12)).foregroundStyle(ShareInk.muted)
                    .lineLimit(1).minimumScaleFactor(0.8).padding(.top, 3)
            } else if !computer.waiting.isEmpty {
                big(computer.waiting.count, color: ShareInk.amberText)
                Text("个会话等你批准").font(.system(size: 13, weight: .semibold)).foregroundStyle(ShareInk.ink).lineLimit(1)
                footer(computer.running > 0 ? WidgetText.running(computer.running) + " · " + WidgetText.updated(state.updated, now: now)
                       : WidgetText.updated(state.updated, now: now))
            } else if computer.running > 0 {
                big(computer.running, color: ShareInk.ink)
                Text("个会话运行中").font(.system(size: 13, weight: .semibold)).foregroundStyle(ShareInk.ink).lineLimit(1)
                footer(WidgetText.updated(state.updated, now: now))
            } else {
                Text("没有进行中的会话").font(.system(size: 15, weight: .semibold)).foregroundStyle(ShareInk.ink)
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                footer(WidgetText.updated(state.updated, now: now))
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
    private func big(_ value: Int, color: Color) -> some View {
        Text("\(value)").font(.system(size: 40, weight: .bold, design: .rounded)).foregroundStyle(color)
            .lineLimit(1).minimumScaleFactor(0.6).widgetAccentable()
    }
    private func footer(_ text: String) -> some View {
        Text(text).font(.system(size: 12)).foregroundStyle(ShareInk.muted).lineLimit(1).minimumScaleFactor(0.8).padding(.top, 3)
    }
}

// MARK: - Medium: all computers

struct WidgetMediumView: View {
    let state: WidgetState
    var now = Date()
    private static let rowHeight: CGFloat = 28

    private enum Row: Identifiable {
        case computer(WidgetComputer)
        case waiting(WidgetComputer, ShareSnapshot.Session)
        var id: String {
            switch self {
            case .computer(let c): return "c:" + c.id
            case .waiting(let c, let s): return "w:" + c.id + ":" + s.id
            }
        }
    }

    /// Up to three computers; the most urgent waiting session gets its own line under its computer.
    private var rows: [Row] {
        let shown = Array(state.computers.prefix(3))
        let urgent = shown.filter {$0.online && $0.urgent != nil}
            .min {($0.urgent?.updated ?? 0) < ($1.urgent?.updated ?? 0)}
        var rows: [Row] = []
        for computer in shown {
            rows.append(.computer(computer))
            if computer.id == urgent?.id, let session = computer.urgent {rows.append(.waiting(computer, session))}
        }
        return rows
    }

    var body: some View {
        if state.computers.isEmpty {
            VStack(alignment: .leading, spacing: 0) {header; WidgetEmptyView(compact: false)}
        } else {
            VStack(alignment: .leading, spacing: 0) {
                header
                ForEach(rows) {row in
                    Rectangle().fill(ShareInk.line).frame(height: 1).opacity(0.7)
                    switch row {
                    case .computer(let computer): computerRow(computer)
                    case .waiting(let computer, let session): waitingRow(computer, session)
                    }
                }
                Spacer(minLength: 0)
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image("CageMark").resizable().scaledToFit().frame(width: 16, height: 16)
                .clipShape(RoundedRectangle(cornerRadius: 4)).accessibilityHidden(true)
            Text(verbatim: "Cage").font(.system(size: 13, weight: .semibold)).foregroundStyle(ShareInk.ink)
            Spacer(minLength: 8)
            Text(WidgetText.updated(state.updated, now: now)).font(.system(size: 12)).foregroundStyle(ShareInk.muted).lineLimit(1)
        }.frame(height: 22).padding(.bottom, 2)
    }

    private func computerRow(_ computer: WidgetComputer) -> some View {
        Link(destination: CageLink.open(device: computer.id, session: nil)) {
            HStack(spacing: 8) {
                StatusDot(color: WidgetInk.dot(computer))
                Text(computer.name).font(.system(size: 13, weight: .semibold)).foregroundStyle(ShareInk.ink).lineLimit(1)
                Spacer(minLength: 6)
                if !computer.online {
                    Text(WidgetText.seen(computer.lastOnline, now: now)).font(.system(size: 12)).foregroundStyle(ShareInk.muted).lineLimit(1)
                } else if computer.waiting.isEmpty && computer.running == 0 {
                    Text("没有进行中的会话").font(.system(size: 12)).foregroundStyle(ShareInk.muted).lineLimit(1)
                } else {
                    if !computer.waiting.isEmpty {
                        pill(WidgetText.waitingShort(computer.waiting.count), text: ShareInk.amberText, fill: ShareInk.amberDot.opacity(0.22))
                    }
                    if computer.running > 0 {
                        pill(WidgetText.running(computer.running), text: ShareInk.green, fill: ShareInk.greenDot.opacity(0.18))
                    }
                }
            }.frame(height: Self.rowHeight).contentShape(Rectangle())
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(WidgetText.label(computer, updated: state.updated, now: now))
    }

    private func waitingRow(_ computer: WidgetComputer, _ session: ShareSnapshot.Session) -> some View {
        let line = WidgetText.waitingLine(session, hideTitle: state.hideTitles)
        return Link(destination: CageLink.open(device: computer.id, session: session.id)) {
            HStack(spacing: 8) {
                StatusDot(color: ShareInk.amberDot)
                Text(line).font(.system(size: 13)).foregroundStyle(ShareInk.muted).lineLimit(1)
                Spacer(minLength: 0)
            }.frame(height: Self.rowHeight).contentShape(Rectangle())
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(WidgetText.join([computer.name, line]))
    }

    private func pill(_ title: String, text: Color, fill: Color) -> some View {
        Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(text).lineLimit(1)
            .padding(.horizontal, 7).frame(height: 20).background(Capsule().fill(fill))
            .widgetAccentable()
    }
}

struct WidgetEmptyView: View {
    let compact: Bool
    var body: some View {
        VStack(alignment: compact ? .leading : .center, spacing: 4) {
            Spacer(minLength: 0)
            Image(systemName: "desktopcomputer").font(.system(size: compact ? 24 : 22)).foregroundStyle(ShareInk.muted)
            Text("还没有连接电脑").font(.system(size: 13, weight: .semibold)).foregroundStyle(ShareInk.ink)
            Text("打开 Cage 连接电脑").font(.system(size: 12)).foregroundStyle(ShareInk.muted)
            Spacer(minLength: 0)
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: compact ? .leading : .center)
            .accessibilityElement(children: .combine)
    }
}

// MARK: - Lock screen

struct WidgetCircularView: View {
    let computer: WidgetComputer?
    var body: some View {
        ZStack {
            AccessoryWidgetBackground()
            VStack(spacing: 0) {
                Image(systemName: "desktopcomputer").font(.system(size: 10, weight: .semibold))
                if let computer, computer.online {
                    let waiting = computer.waiting.count
                    Text("\(waiting > 0 || computer.running == 0 ? waiting : computer.running)")
                        .font(.system(size: 20, weight: .bold, design: .rounded)).widgetAccentable()
                        .lineLimit(1).minimumScaleFactor(0.6)
                    (waiting > 0 || computer.running == 0 ? Text("待批准") : Text("运行中"))
                        .font(.system(size: 9, weight: .medium)).lineLimit(1).minimumScaleFactor(0.7)
                } else {
                    Text(verbatim: "–").font(.system(size: 20, weight: .bold, design: .rounded))
                    (computer == nil ? Text("未连接") : Text("离线")).font(.system(size: 9, weight: .medium)).lineLimit(1).minimumScaleFactor(0.7)
                }
            }.padding(.horizontal, 4)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(computer.map {WidgetText.label($0, updated: nil, now: Date())} ?? String(localized: "还没有连接电脑"))
    }
}

struct WidgetRectangularView: View {
    let state: WidgetState
    let computer: WidgetComputer?
    var now = Date()
    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(verbatim: "Cage" + (computer.map {" · " + $0.name} ?? "")).font(.system(size: 14, weight: .semibold)).lineLimit(1)
            Text(statusLine).font(.system(size: 13)).lineLimit(1).minimumScaleFactor(0.8).widgetAccentable()
            Text(computer?.online == false ? WidgetText.seen(computer?.lastOnline, now: now) : WidgetText.updated(state.updated, now: now))
                .font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
        }.frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(computer.map {WidgetText.label($0, updated: state.updated, now: now)} ?? String(localized: "还没有连接电脑"))
    }
    private var statusLine: String {
        guard let computer else {return String(localized: "还没有连接电脑")}
        guard computer.online else {return String(localized: "电脑不在线")}
        var parts: [String] = []
        if !computer.waiting.isEmpty {parts.append(WidgetText.waitingShort(computer.waiting.count))}
        if computer.running > 0 {parts.append(WidgetText.running(computer.running))}
        return parts.isEmpty ? String(localized: "没有进行中的会话") : parts.joined(separator: " · ")
    }
}
