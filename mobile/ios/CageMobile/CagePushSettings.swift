import ActivityKit
import SwiftUI
import OSLog
import UserNotifications

extension CagePushCenter.HostStatus {
    var label: LocalizedStringKey {
        switch self {
        case .unknown: return "未连接电脑"
        case .unreachable: return "连接失败"
        case .locked: return "电脑已锁定"
        case .unsupported: return "电脑版本不支持推送"
        case .unconfigured: return "未配置推送"
        case .ready: return "已配置 · 未注册"
        case .registered: return "已连接"
        }
    }
    var tint: Color {
        switch self {
        case .registered: return .green
        case .unreachable: return .red
        default: return .secondary
        }
    }
}

struct CagePushSettings: View {
    @ObservedObject var center: CagePushCenter
    @ObservedObject var model: ConnectionModel
    @Environment(\.openURL) private var openURL
    @State private var width: CGFloat = 0
    @State private var demo = CagePushPreferences(enabled: true, quiet: true)
    var preview = false

    private var device: ConnectedDevice? {model.selectedDevice ?? model.devices.first}
    private var status: CagePushCenter.HostStatus {
        if preview {return .registered}
        return device.flatMap {center.statuses[$0.id]} ?? .unknown
    }

    private var preferences: CagePushPreferences {preview ? demo : center.preferences}

    private func update<T>(_ key: WritableKeyPath<CagePushPreferences, T>, _ value: T) {
        if preview {demo[keyPath: key] = value} else {center.update(key, value)}
    }

    private func setting(_ path: WritableKeyPath<CagePushPreferences, Bool>) -> Binding<Bool> {
        Binding(get: {preferences[keyPath: path]}, set: {update(path, $0)})
    }
    private func time(_ path: WritableKeyPath<CagePushPreferences, Int>) -> Binding<Date> {
        Binding(get: {
            let minutes = preferences[keyPath: path]
            let calendar = Calendar.current
            return calendar.date(bySettingHour: minutes / 60, minute: minutes % 60, second: 0, of: Date()) ?? Date()
        }, set: {
            let parts = Calendar.current.dateComponents([.hour, .minute], from: $0)
            update(path, (parts.hour ?? 0) * 60 + (parts.minute ?? 0))
        })
    }

    var body: some View {
        Form {
            Section {
                if center.authorization == .denied && !preview {
                    Button {
                        if let url = URL(string: UIApplication.openNotificationSettingsURLString) {openURL(url)}
                    } label: {Label("去系统设置打开", systemImage: "arrow.up.forward.app")}
                } else {
                    Toggle("允许通知", isOn: Binding(get: {preferences.enabled}, set: {value in
                        if preview {demo.enabled = value} else {Task {await center.setEnabled(value)}}
                    })).tint(.green).accessibilityIdentifier("cage-push-enabled")
                }
            } footer: {
                Text("在锁屏上只会显示会话状态。要批准操作，请打开 Cage 查看完整请求。")
            }
            Section("提醒我") {
                row("等你批准", tint: .orange, binding: setting(\.waiting), subtitle: "打开 Cage 查看完整请求。")
                row("一轮完成", tint: .green, binding: setting(\.done))
                row("出错", tint: .red, binding: setting(\.error))
                row("锁屏实时活动和灵动岛", tint: .blue, binding: setting(\.activities),
                    subtitle: center.systemActivities || preview ? nil : "系统已关闭实时活动。")
            }
            Section {
                Toggle("勿扰时段", isOn: setting(\.quiet)).tint(.green)
                VStack {
                    DatePicker("开始", selection: time(\.start), displayedComponents: .hourAndMinute)
                    Divider()
                    DatePicker("结束", selection: time(\.end), displayedComponents: .hourAndMinute)
                }.disabled(!preferences.quiet).opacity(preferences.quiet ? 1 : 0.45)
            } footer: {
                Text(preferences.quiet && preferences.start == preferences.end
                     ? "请设置不同的开始和结束时间。" : "勿扰时段内只发送「等你批准」的静音通知。")
            }
            Section {
                if status != .registered && status != .ready {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("在电脑上配置推送", systemImage: "bell.badge").font(.headline)
                        Text(status == .unsupported ? "请更新电脑上的 Cage，再重新连接。" : "在配对电脑的 Cage 中配置推送，然后重新连接。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                        .background(.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
                        .listRowBackground(Color.clear)
                }
                HStack(spacing: 10) {
                    Image(systemName: "point.3.connected.trianglepath.dotted").foregroundStyle(.secondary).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("配对中继")
                        Text(verbatim: preview ? "https://relay.example.com" : (device?.host?.relay ?? CMConnection.defaultRelay()))
                            .font(.footnote.monospaced()).foregroundStyle(.secondary).lineLimit(2)
                    }
                    Spacer(minLength: 8)
                    Text(status.label).font(.footnote).foregroundStyle(.secondary)
                    Circle().fill(status.tint).frame(width: 8, height: 8).accessibilityHidden(true)
                }.accessibilityElement(children: .combine)
            } header: {Text("推送连接")} footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("通知由配对电脑发送。命令、参数、路径和会话名称不会经过苹果的推送服务。")
                    Text("关闭后，配对电脑会在下次连接时停止发送通知。")
                }
            }
        }
        .navigationTitle("通知").navigationBarTitleDisplayMode(.inline)
        .contentMargins(.horizontal, max(0, (width - 680) / 2), for: .scrollContent)
        .onGeometryChange(for: CGFloat.self, of: {$0.size.width}) {width = $0}
        .task {if !preview {await center.readAuthorization(); center.refresh()}}
    }

    private func row(_ title: LocalizedStringKey, tint: Color, binding: Binding<Bool>, subtitle: LocalizedStringKey? = nil) -> some View {
        Toggle(isOn: binding) {
            HStack(alignment: .top, spacing: 12) {
                Circle().fill(tint).frame(width: 10, height: 10).padding(.top, 5).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                    if let subtitle {Text(subtitle).font(.footnote).foregroundStyle(.secondary)}
                }
            }
        }.tint(.green)
    }
}

struct CagePushIntro: View {
    @ObservedObject var center: CagePushCenter
    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                Image("PairDevices").resizable().scaledToFit().frame(height: 156).accessibilityHidden(true)
                Text("电脑有进展，Cage 告诉你").font(.title.bold()).multilineTextAlignment(.center)
                Text("接收待审批、完成和出错的提醒。锁屏只显示状态；批准始终在 Cage 中进行。")
                    .foregroundStyle(.secondary).multilineTextAlignment(.center)
                Button {Task {await center.setEnabled(true)}} label: {ActionLabel(title: "开启通知", symbol: "bell")}
                Button("稍后再说") {center.dismissIntro()}.frame(minHeight: 44)
            }.padding(32).frame(maxWidth: 460).frame(maxWidth: .infinity)
        }.background(CageStyle.paper)
    }
}

#if targetEnvironment(simulator)
enum CagePushPreview {
    static let route = "628f9db6-448f-46ba-af18-06ee743545a2"
    static let attributes = CageActivityAttributes(route: route, sessionID: "83e18643-35aa-470c-8f55-29148657fa7a")
    static var args: [String] {(ProcessInfo.processInfo.environment["CAGE_TEST_ARGS"] ?? "").split(separator: " ").map(String.init)}
    static var enabled: Bool {args.contains {$0.hasPrefix("-push")}}
    static func isFixture(_ attributes: CageActivityAttributes) -> Bool {attributes.route == route}
    static func content(_ state: String) -> CageActivityAttributes.ContentState {
        .init(state: state, since: Date().addingTimeInterval(-65).timeIntervalSince1970)
    }
    static func start() async {
        if args.contains("-pushalert") {
            let center = UNUserNotificationCenter.current()
            guard (try? await center.requestAuthorization(options: [.alert])) == true else {return}
            let notification = UNMutableNotificationContent()
            notification.title = String(localized: "CAGE_PUSH_WAITING_TITLE")
            notification.body = String(localized: "CAGE_PUSH_WAITING_BODY")
            notification.categoryIdentifier = CagePushAlert.Category.review.rawValue
            notification.userInfo = ["route": route, "session_id": attributes.sessionID]
            try? await center.add(.init(identifier: "cage-simulator-waiting", content: notification,
                                        trigger: UNTimeIntervalNotificationTrigger(timeInterval: 5, repeats: false)))
        }
        guard let flag = args.first(where: {$0.hasPrefix("-pushlive-")}) else {return}
        let state = String(flag.dropFirst("-pushlive-".count))
        guard ["running", "waiting", "done", "error"].contains(state) else {return}
        for activity in Activity<CageActivityAttributes>.activities where isFixture(activity.attributes) {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
        do {
            _ = try Activity.request(attributes: attributes, content: .init(state: content(state), staleDate: Date().addingTimeInterval(120)), pushType: nil)
        } catch {
            Logger(subsystem: "CageMobile", category: "SimulatorFixture").error("Local Activity fixture unavailable: \(String(describing: error), privacy: .public)")
        }
    }
}
#endif
