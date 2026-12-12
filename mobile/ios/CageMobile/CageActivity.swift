import ActivityKit
import SwiftUI

// APNs v1 wire format: do not add host names, titles, tools, commands, paths or request IDs.
struct CageActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        let state: String
        let since: Double
    }
    let route: String
    let sessionID: String
    var reviewURL: URL? {CagePushTarget(route: route, session: sessionID)?.reviewURL}
}

struct CageActivityDisplay {
    let content: CageActivityAttributes.ContentState
    var waiting: Bool {content.state == "waiting"}
    var running: Bool {content.state == "running"}
    var label: LocalizedStringKey {
        switch content.state {
        case "waiting": return "等你批准"
        case "running": return "运行中"
        case "done": return "已完成"
        case "error": return "出错"
        default: return "查看会话"
        }
    }
    var detail: LocalizedStringKey {
        switch content.state {
        case "waiting": return "打开 Cage 查看完整请求。"
        case "running": return "会话正在运行。"
        case "done": return "这一轮完成了。"
        case "error": return "会话出错了。打开 Cage 查看详情。"
        default: return "打开 Cage 查看会话状态。"
        }
    }
    var ink: Color {
        switch content.state {
        case "waiting": return Color(red: 0.95, green: 0.78, blue: 0.47)
        case "running": return Color(red: 0.61, green: 0.88, blue: 0.67)
        case "error": return Color(red: 1, green: 0.64, blue: 0.61)
        default: return Color(white: 0.87)
        }
    }
    var tint: Color {
        switch content.state {
        case "waiting": return Color(red: 0.83, green: 0.61, blue: 0.22).opacity(0.28)
        case "running": return Color(red: 0.50, green: 0.80, blue: 0.57).opacity(0.22)
        case "error": return Color(red: 1, green: 0.47, blue: 0.43).opacity(0.25)
        default: return .white.opacity(0.14)
        }
    }
    var timer: some View {
        // Keep a bounded, sensible timer even if the remote date is invalid or futuristic.
        let now = Date()
        let value = content.since.isFinite ? Date(timeIntervalSince1970: content.since) : now
        let start = max(now.addingTimeInterval(-8 * 3600), min(now, value))
        return Text(timerInterval: start...max(now.addingTimeInterval(1), start.addingTimeInterval(8 * 3600)), countsDown: false, showsHours: false)
            .monospacedDigit()
    }
    var badge: some View {
        HStack(spacing: 4) {
            Text(label)
            if running {Text(verbatim: "·"); timer}
        }.lineLimit(1).font(.caption.weight(.semibold)).foregroundStyle(ink)
            .padding(.horizontal, 9).padding(.vertical, 4).background(tint, in: Capsule())
            .accessibilityElement(children: .combine)
    }
    var compact: some View {
        Group {
            switch content.state {
            case "waiting":
                Text(verbatim: "1").font(.caption.weight(.semibold)).frame(width: 22, height: 22)
                    .background(Circle().strokeBorder(ink, lineWidth: 1))
            case "running": timer.font(.caption.weight(.semibold)).frame(width: 40).minimumScaleFactor(0.8)
            case "done": Image(systemName: "checkmark").font(.caption.weight(.semibold))
            case "error": Image(systemName: "exclamationmark").font(.caption.weight(.bold))
            default: Image(systemName: "ellipsis")
            }
        }.foregroundStyle(ink).accessibilityLabel(Text(label))
    }
}

struct CageActivityMark: View {
    let size: CGFloat
    var outline: Color = .clear
    var body: some View {
        Image("CageMark").resizable().scaledToFit().frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: size * 0.23))
            .padding(2).overlay(Circle().strokeBorder(outline, lineWidth: 1))
            .accessibilityHidden(true)
    }
}

struct CageActivityHeader: View {
    let display: CageActivityDisplay
    var badge = true
    var body: some View {
        HStack(spacing: 8) {
            CageActivityMark(size: badge ? 22 : 30)
            VStack(alignment: .leading, spacing: 2) {
                Text("Cage").font(.subheadline.weight(.semibold))
                Text("配对电脑上的会话").font(.caption).foregroundStyle(.white.opacity(0.65))
            }.lineLimit(1)
            if badge {Spacer(minLength: 4); display.badge}
        }.foregroundStyle(.white).accessibilityElement(children: .combine)
    }
}

struct CageActivityDetail: View {
    let display: CageActivityDisplay
    let url: URL?
    var buttonHeight: CGFloat = 40
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(display.detail).font(.system(.footnote, design: .monospaced)).foregroundStyle(.white.opacity(0.90))
            if display.running {
                ProgressView().tint(display.ink).controlSize(.small).accessibilityLabel(Text(display.label))
            }
            // v1 never carries both exact approval IDs. Only open the locked Cage review.
            if display.waiting, let url {
                Link(destination: url) {
                    Label("在 Cage 中查看", systemImage: "arrow.up.forward.app")
                        .font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity, minHeight: buttonHeight)
                        .foregroundStyle(.black).background(.white, in: Capsule())
                }.buttonStyle(.plain).accessibilityLabel("在 Cage 中查看完整审批请求")
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct CageActivityCard: View {
    let content: CageActivityAttributes.ContentState
    let reviewURL: URL?
    var body: some View {
        let display = CageActivityDisplay(content: content)
        VStack(alignment: .leading, spacing: 8) {
            CageActivityHeader(display: display)
            CageActivityDetail(display: display, url: reviewURL)
        }.padding(.horizontal, 16).padding(.vertical, 14)
    }
}
