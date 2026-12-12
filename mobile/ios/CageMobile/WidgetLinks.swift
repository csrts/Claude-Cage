// cagemobile://open?device=<id>[&session=<id>] — from the widgets and the Shortcuts intents.
// Selects (or connects) the device like ShareInbox does, then tells its page to open the session:
//   window.__cageOpenSession = {session:"<id>"};
//   window.dispatchEvent(new CustomEvent('cage-open-session', {detail:{session:"<id>"}}))
// The global covers pages that start listening after the event fired (the page should delete it once handled).
import Foundation
import SwiftUI
import WebKit

final class WidgetLinks {
    static let shared = WidgetLinks()
    private struct Request {let device: String; let session: String?; let review: Bool; let id = UUID()}
    /// Waiting for the app to be attached / unlocked.
    private var request: Request?
    /// Device selected, waiting for its page to finish loading.
    private var awaitingPage: Request?
    private(set) var isReviewing = false

    func beginReview() {isReviewing = true}
    func endReview() {
        isReviewing = false
        if request?.review == true {request = nil}
        if awaitingPage?.review == true {awaitingPage = nil}
    }

    private var reviewAttempt: UUID?

    @discardableResult
    func open(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "cagemobile", url.host == "open" else {return false}
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let device = items.first {$0.name == "device"}?.value ?? ""
        let session = items.first {$0.name == "session"}?.value
        if !device.isEmpty {request(device: device, session: session)}
        return true
    }

    func request(device: String, session: String?, review: Bool = false) {
        guard !device.isEmpty, device.count <= 512 else {return}
        let session = session.flatMap {Self.isValidSession($0) ? $0 : nil}
        if review {beginReview()} else {endReview()}
        request = Request(device: device, session: session, review: review)
        awaitingPage = nil
        process()
    }

    private static func isValidSession(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 128 && id.allSatisfy {$0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == ".")}
    }

    /// Called again by ShareInbox.process() (foreground, unlock) until it can be handled.
    func process() {
        guard let model = ShareInbox.shared.model, !AppLock.shared.locked else {return}
        guard let request else {
            if let pending = awaitingPage {
                if let device = model.devices.first(where: {$0.id == pending.device}) {
                    if !device.webView.isLoading, device.webView.url != nil {pageLoaded(device.id, device.webView)}
                } else if pending.review && !model.connecting {
                    endReview()
                    Task { @MainActor in CagePushCenter.shared.fallback = true }
                }
            }
            return
        }
        if request.review, model.connecting, !model.devices.contains(where: {$0.id == request.device}) {return}
        self.request = nil
        if let device = model.devices.first(where: {$0.id == request.device}) {
            model.selectDevice(device.id)
            guard request.session != nil else {return}
            awaitingPage = request
            if !device.webView.isLoading, device.webView.url != nil {pageLoaded(device.id, device.webView)}
        } else if !request.review, model.trustedHostID == request.device {
            if request.session != nil {awaitingPage = request}
            if !model.connecting {model.connect()}
        } else if let access = try? HostKeychain.readAll().first(where: {$0.host.relay + "|" + $0.host.pin == request.device}) {
            if request.session != nil {awaitingPage = request}
            if !model.connecting {model.connectSavedHost(access.host)}
        } else if Self.isPreviewDevice(request.device) {
            #if targetEnvironment(simulator)
            if request.session != nil {awaitingPage = request}
            model.startPreview()
            model.selectDevice(request.device)
            #endif
        } else {
            model.status = String(localized: "请先连接这台电脑")
        }
    }

    /// From ShareInbox.pageLoaded.
    func pageLoaded(_ deviceID: String, _ webView: WKWebView) {
        guard let pending = awaitingPage, pending.device == deviceID, let session = pending.session, !AppLock.shared.locked else {return}
        guard let data = try? JSONSerialization.data(withJSONObject: ["session": session]) else {return}
        let detail = String(decoding: data, as: UTF8.self)
        if pending.review {
            dispatchReview(pending, detail: detail, to: webView, retries: 10)
        } else {
            awaitingPage = nil
            webView.evaluateJavaScript("window.__cageOpenSession=\(detail);window.dispatchEvent(new CustomEvent('cage-open-session',{detail:\(detail)}))")
        }
    }

    private func dispatchReview(_ pending: Request, detail: String, to webView: WKWebView, retries: Int) {
        guard awaitingPage?.id == pending.id, reviewAttempt != pending.id, !AppLock.shared.locked,
              UIApplication.shared.applicationState == .active,
              let model = ShareInbox.shared.model, model.selectedDeviceID == pending.device,
              model.devices.contains(where: {$0.id == pending.device && $0.webView === webView}) else {return}
        reviewAttempt = pending.id
        // No fallback to a normal session-open event. An older or broken page
        // must never turn a notification tap into a normal (auto-send) session.
        webView.evaluateJavaScript("typeof window.__cageOpenReview === 'function' && window.__cageOpenReview(\(detail)) === true") { [weak self, weak webView] value, _ in
            guard let self else {return}
            if self.reviewAttempt == pending.id {self.reviewAttempt = nil}
            guard self.awaitingPage?.id == pending.id else {return}
            if value as? Bool == true {self.awaitingPage = nil; return}
            if AppLock.shared.locked || UIApplication.shared.applicationState != .active {return}
            guard retries > 0, let webView else {
                self.endReview()
                Task { @MainActor in CagePushCenter.shared.fallback = true }
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                self.dispatchReview(pending, detail: detail, to: webView, retries: retries - 1)
            }
        }
    }

    private static func isPreviewDevice(_ id: String) -> Bool {
        #if targetEnvironment(simulator)
        return id == "preview-mac" || id == "preview-linux"
        #else
        return false
        #endif
    }

    /// Marks the connected computers as online "now" so the widgets show what the app last saw.
    static func recordConnected(_ ids: [String]) {
        guard var snapshot = ShareStore.readSnapshot() else {ShareStore.reloadWidgets(force: true); return}
        let now = Date().timeIntervalSince1970
        for index in snapshot.devices.indices where ids.contains(snapshot.devices[index].id) {
            snapshot.devices[index].lastOnline = now
        }
        ShareStore.writeSnapshot(snapshot)
        ShareStore.reloadWidgets(force: true)
    }
}

// MARK: - App wiring

private struct WidgetLinksModifier: ViewModifier {
    @ObservedObject var model: ConnectionModel
    @Environment(\.scenePhase) private var scenePhase
    @State private var gallery = false

    func body(content: Content) -> some View {
        content
            .onAppear {
                #if targetEnvironment(simulator)
                let args = (ProcessInfo.processInfo.environment["CAGE_TEST_ARGS"] ?? "").split(separator: " ").map(String.init)
                gallery = args.contains {$0.hasPrefix("-widgetgallery")}
                #endif
                WidgetLinks.shared.process()
            }
            .onChange(of: scenePhase) {_, phase in
                if phase == .background {WidgetLinks.recordConnected(model.devices.map(\.id))}
            }
            #if targetEnvironment(simulator)
            .fullScreenCover(isPresented: $gallery) {
                WidgetGallery(close: {gallery = false})
            }
            #endif
    }
}

extension View {
    func cageWidgetLinks(_ model: ConnectionModel) -> some View {modifier(WidgetLinksModifier(model: model))}
}

// MARK: - Simulator fixtures

#if targetEnvironment(simulator)
/// CAGE_TEST_ARGS="-widgetgallery": every widget size with demo data, for screenshots. Rows are real Links,
/// so tapping one exercises cagemobile://open in this app.
struct WidgetGallery: View {
    let close: () -> Void
    @Environment(\.colorScheme) private var scheme

    private static func demo() -> WidgetState {
        let zh = WidgetText.zh
        let now = Date()
        let today = Calendar.current.date(bySettingHour: 10, minute: 42, second: 0, of: now) ?? now
        let updated = min(today, now).timeIntervalSince1970
        let yesterday = (Calendar.current.date(byAdding: .day, value: -1, to: Calendar.current.date(bySettingHour: 23, minute: 10, second: 0, of: now) ?? now) ?? now).timeIntervalSince1970
        typealias S = ShareSnapshot.Session
        var approval = S(id: "preview-approval", title: zh ? "修复登录页的样式问题" : "Fix the login page styles", project: "/示例项目/cage", status: "waiting", updated: updated - 60)
        approval.tool = "Bash"
        let mac = ShareSnapshot.Device(id: "preview-mac", name: "MacBook Pro", lastOnline: updated, uploads: true, projects: [], sessions: [
            approval,
            S(id: "preview-ui", title: zh ? "检查移动端界面" : "Check the mobile layout", project: "/示例项目/cage", status: "running", updated: updated - 30),
            S(id: "preview-website", title: zh ? "调整首页排版" : "Adjust the home page", project: "/示例项目/website", status: "running", updated: updated - 90),
        ])
        let linux = ShareSnapshot.Device(id: "preview-linux", name: zh ? "家里的 Linux" : "Home Linux", lastOnline: yesterday, uploads: true, projects: [], sessions: [])
        let idle = ShareSnapshot.Device(id: "preview-idle", name: "Mac mini", lastOnline: updated, uploads: true, projects: [], sessions: [])
        let busy = ShareSnapshot.Device(id: "preview-busy", name: "iMac", lastOnline: updated, uploads: true, projects: [], sessions: [
            S(id: "b1", title: "", project: "", status: "running", updated: updated),
            S(id: "b2", title: "", project: "", status: "running", updated: updated),
        ])
        return WidgetState(snapshot: ShareSnapshot(version: 1, updated: updated, lastTarget: nil, devices: [mac, linux, idle, busy]),
                           hideTitles: false)
    }

    var body: some View {
        let state = Self.demo()
        let medium = WidgetState(snapshot: nil, hideTitles: false).with(state.updated, state.computers.filter {["preview-mac", "preview-linux"].contains($0.id)})
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    HStack(spacing: 18) {
                        caption(Text(verbatim: "small · waiting")) {tile(WidgetSmallView(state: state, computer: state.computer("preview-mac")), 170, 170)}
                        caption(Text(verbatim: "small · running")) {tile(WidgetSmallView(state: state, computer: state.computer("preview-busy")), 170, 170)}
                    }
                    caption(Text(verbatim: "medium")) {tile(WidgetMediumView(state: medium), 364, 170)}
                    HStack(spacing: 18) {
                        caption(Text(verbatim: "small · idle")) {tile(WidgetSmallView(state: state, computer: state.computer("preview-idle")), 170, 170)}
                        caption(Text(verbatim: "small · offline")) {tile(WidgetSmallView(state: state, computer: state.computer("preview-linux")), 170, 170)}
                    }
                    caption(Text(verbatim: "lock screen")) {
                        HStack(spacing: 14) {
                            accessory(WidgetCircularView(computer: state.computer("preview-mac")), 72, 72, circle: true)
                            accessory(WidgetRectangularView(state: state, computer: state.computer("preview-mac")), 172, 72, circle: false)
                        }
                    }
                    HStack(spacing: 18) {
                        caption(Text(verbatim: "small · empty")) {tile(WidgetSmallView(state: WidgetState(snapshot: nil, hideTitles: false), computer: nil), 170, 170)}
                        caption(Text(verbatim: "lock · offline")) {
                            VStack(spacing: 10) {
                                accessory(WidgetCircularView(computer: state.computer("preview-linux")), 72, 72, circle: true)
                                accessory(WidgetCircularView(computer: state.computer("preview-busy")), 72, 72, circle: true)
                            }.frame(width: 170, height: 170)
                        }
                    }
                }.padding(.vertical, 20).frame(maxWidth: .infinity)
            }
            .background(LinearGradient(colors: scheme == .dark ? [Color(red: 0.16, green: 0.2, blue: 0.17), Color(red: 0.07, green: 0.09, blue: 0.08)]
                                       : [Color(red: 0.75, green: 0.8, blue: 0.73), Color(red: 0.36, green: 0.44, blue: 0.33)],
                                       startPoint: .top, endPoint: .bottom).ignoresSafeArea())
            .navigationTitle(Text(verbatim: "Widget gallery")).navigationBarTitleDisplayMode(.inline)
            .toolbar {Button {close()} label: {Image(systemName: "xmark")}}
        }
    }

    private func caption<C: View>(_ title: Text, @ViewBuilder _ content: () -> C) -> some View {
        VStack(spacing: 6) {content(); title.font(.caption2).foregroundStyle(.white.opacity(0.85))}
    }
    private func tile<C: View>(_ view: C, _ width: CGFloat, _ height: CGFloat) -> some View {
        view.padding(16).frame(width: width, height: height)
            .background(ShareInk.card, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .shadow(color: .black.opacity(0.08), radius: 8, y: 3)
    }
    private func accessory<C: View>(_ view: C, _ width: CGFloat, _ height: CGFloat, circle: Bool) -> some View {
        view.foregroundStyle(.white).environment(\.colorScheme, .dark)
            .padding(circle ? 0 : 8)
            .frame(width: width, height: height)
            .background(.white.opacity(0.18), in: RoundedRectangle(cornerRadius: circle ? width / 2 : 14, style: .continuous))
    }
}

private extension WidgetState {
    func with(_ updated: Date?, _ computers: [WidgetComputer]) -> WidgetState {
        var copy = self
        copy.updated = updated
        copy.computers = computers
        return copy
    }
}
#endif
