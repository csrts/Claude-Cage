// Main-app half of "share to session" (.airbuild/share-contract.md): picks up shares written by the
// CageShare extension, opens the target device and serves the "cageShare" bridge to its web page.
import Foundation
import SwiftUI
import WebKit

final class ShareInbox {
    static let shared = ShareInbox()
    weak var model: ConnectionModel?
    private let files = DispatchQueue(label: "CageMobile.shareInbox", qos: .userInitiated)
    private static let maxAge: TimeInterval = 24 * 3600
    /// Shares the page reported as failed in this run. They stay on disk (the page offers "重试") but no longer
    /// block newer shares; they come back first again on the next launch.
    private var failed: Set<String> = []

    func attach(_ model: ConnectionModel) {self.model = model}

    // MARK: Pending shares

    /// Valid pending shares, oldest first. Shares and abandoned staging folders older than 24 h are deleted.
    func pending() -> [ShareManifest] {
        guard let root = ShareStore.sharesURL else {return []}
        let fm = FileManager.default
        let now = Date().timeIntervalSince1970
        var result: [ShareManifest] = []
        let entries = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.creationDateKey], options: [])) ?? []
        for url in entries {
            let name = url.lastPathComponent
            let manifest = ShareStore.isValidID(name) ? ShareStore.readManifest(name) : nil
            let created = manifest?.created
                ?? (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate)?.timeIntervalSince1970 ?? now
            if now - created > Self.maxAge {try? fm.removeItem(at: url); continue}
            if let manifest {result.append(manifest)}
        }
        return result.sorted {
            let a = failed.contains($0.id), b = failed.contains($1.id)
            return a != b ? !a : $0.created < $1.created
        }
    }

    /// cagemobile://share/<id>
    @discardableResult
    func open(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "cagemobile" else {return false}
        // cagemobile://share/<id> only wakes the inbox; shares are always handled oldest first.
        if url.host == "share" {process()}
        if url.host == "open" {WidgetLinks.shared.open(url)}
        return true
    }

    /// Opens the device of the oldest pending share (preferring one whose device is reachable).
    /// Nothing about shares moves while the app lock is up; AppLock calls process() again after unlocking.
    private var locked: Bool {AppLock.shared.locked}

    func process() {
        guard let model, !locked else {return}
        WidgetLinks.shared.process()
        guard !WidgetLinks.shared.isReviewing else {return}
        let shares = pending()
        guard !shares.isEmpty else {return}
        let reachable = shares.first {share in
            model.devices.contains {$0.id == share.device} || model.trustedHostID == share.device || Self.isPreviewDevice(share.device)
        }
        guard let share = reachable else {
            model.status = String(localized: "请先连接这台电脑")
            return
        }
        if let device = model.devices.first(where: {$0.id == share.device}) {
            model.selectDevice(device.id)
            if !device.webView.isLoading, device.webView.url != nil, !failed.contains(share.id) {deliver(share.id, to: device.webView)}
        } else if model.trustedHostID == share.device {
            // The page asks for the share ("pending") and gets the event once it has loaded.
            if !model.connecting {model.connect()}
        } else if Self.isPreviewDevice(share.device) {
            #if targetEnvironment(simulator)
            model.startPreview()
            model.selectDevice(share.device)
            #endif
        }
    }

    private static func isPreviewDevice(_ id: String) -> Bool {
        #if targetEnvironment(simulator)
        return id == "preview-mac" || id == "preview-linux"
        #else
        return false
        #endif
    }

    private func oldest(for device: String) -> ShareManifest? {
        pending().first {$0.device == device}
    }

    /// share.json as the web page sees it (file entries are names inside the share, never absolute paths).
    private func object(_ id: String) -> [String: Any]? {
        guard ShareStore.readManifest(id) != nil, let dir = ShareStore.shareDirectory(id),
              let data = try? Data(contentsOf: dir.appendingPathComponent("share.json")) else {return nil}
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private func deliver(_ id: String, to webView: WKWebView) {
        guard !locked, !WidgetLinks.shared.isReviewing, let value = object(id), let data = try? JSONSerialization.data(withJSONObject: value) else {return}
        let json = String(decoding: data, as: UTF8.self)
        webView.evaluateJavaScript("window.dispatchEvent(new CustomEvent('cage-share',{detail:\(json)}))")
    }

    /// Called by the workspace navigation delegates once a device page has finished loading.
    func pageLoaded(_ webView: WKWebView) {
        guard !locked, let device = model?.devices.first(where: {$0.webView === webView}) else {return}
        touch(device.id)
        WidgetLinks.shared.pageLoaded(device.id, webView)
        if let share = oldest(for: device.id) {deliver(share.id, to: webView)}
    }

    // MARK: snapshot.json

    private func touch(_ deviceID: String) {
        guard var snapshot = ShareStore.readSnapshot(),
              let index = snapshot.devices.firstIndex(where: {$0.id == deviceID}) else {return}
        snapshot.devices[index].lastOnline = Date().timeIntervalSince1970
        ShareStore.writeSnapshot(snapshot)
    }

    private func merge(_ deviceID: String, name: String, projects: [ShareSnapshot.Project], sessions: [ShareSnapshot.Session], uploads: Bool?) {
        var snapshot = ShareStore.readSnapshot() ?? ShareSnapshot()
        let sorted = Array(sessions.sorted {$0.updated > $1.updated}.prefix(ShareSnapshot.maxSessions))
        let device = ShareSnapshot.Device(id: deviceID, name: name, lastOnline: Date().timeIntervalSince1970,
                                          uploads: uploads, projects: projects, sessions: sorted)
        if let index = snapshot.devices.firstIndex(where: {$0.id == deviceID}) {snapshot.devices[index] = device}
        else {snapshot.devices.append(device)}
        ShareStore.writeSnapshot(snapshot)
    }

    private func recordTarget(_ manifest: ShareManifest) {
        guard let session = manifest.target.session else {return}
        var snapshot = ShareStore.readSnapshot() ?? ShareSnapshot()
        snapshot.lastTarget = .init(device: manifest.device, session: session)
        ShareStore.writeSnapshot(snapshot)
    }

    // MARK: Bridge ops

    func handle(_ body: [String: Any], device: ConnectedDevice, reply: @escaping (Any?, String?) -> Void) {
        guard !locked else {reply(nil, "locked"); return}
        switch body["op"] as? String {
        case "pending":
            guard !WidgetLinks.shared.isReviewing else {reply(NSNull(), nil); return}
            reply(oldest(for: device.id).flatMap {object($0.id)} ?? NSNull(), nil)
        case "chunk":
            guard !WidgetLinks.shared.isReviewing else {reply(nil, "review in progress"); return}
            guard let id = body["id"] as? String, let manifest = ShareStore.readManifest(id), manifest.device == device.id,
                  let index = (body["index"] as? NSNumber)?.intValue, manifest.files.indices.contains(index),
                  let offset = (body["offset"] as? NSNumber)?.int64Value, offset >= 0,
                  let length = (body["length"] as? NSNumber)?.intValue, (1...ShareStore.chunkLimit).contains(length),
                  let dir = ShareStore.shareDirectory(id) else {reply(nil, "invalid chunk request"); return}
            let name = manifest.files[index].file
            guard !name.contains("/"), !name.hasPrefix(".") else {reply(nil, "invalid file"); return}
            let url = dir.appendingPathComponent(name)
            files.async {
                let result: Result<[String: Any], Error> = Result {
                    let handle = try FileHandle(forReadingFrom: url)
                    defer {try? handle.close()}
                    let size = try handle.seekToEnd()
                    try handle.seek(toOffset: UInt64(offset))
                    let data = try handle.read(upToCount: length) ?? Data()
                    return ["data": data.base64EncodedString(), "eof": UInt64(offset) + UInt64(data.count) >= size]
                }
                DispatchQueue.main.async {
                    switch result {
                    case .success(let value): reply(value, nil)
                    case .failure: reply(nil, "unreadable")
                    }
                }
            }
        case "done":
            guard let id = body["id"] as? String, let manifest = ShareStore.readManifest(id), manifest.device == device.id else {
                reply(NSNull(), nil); return
            }
            if (body["ok"] as? Bool) == true {
                if let dir = ShareStore.shareDirectory(id) {try? FileManager.default.removeItem(at: dir)}
                failed.remove(id)
                recordTarget(manifest)
            } else {
                failed.insert(id)
            }
            // Hand over the next share for this device, if any.
            if let next = oldest(for: device.id), !failed.contains(next.id) {deliver(next.id, to: device.webView)}
            reply(true, nil)
        case "snapshot":
            func decode<T: Decodable>(_ value: Any?, _ type: T.Type) -> T? {
                guard let value, JSONSerialization.isValidJSONObject(value),
                      let data = try? JSONSerialization.data(withJSONObject: value) else {return nil}
                return try? JSONDecoder().decode(type, from: data)
            }
            guard let projects = decode(body["projects"], [ShareSnapshot.Project].self),
                  let sessions = decode(body["sessions"], [ShareSnapshot.Session].self) else {reply(nil, "invalid snapshot"); return}
            merge(device.id, name: device.name, projects: projects, sessions: sessions, uploads: body["uploads"] as? Bool)
            reply(true, nil)
        default:
            reply(nil, "unknown op")
        }
    }
}

/// window.webkit.messageHandlers.cageShare — same origin checks as DeviceWebBridge.
final class ShareBridge: NSObject, WKScriptMessageHandlerWithReply {
    weak var model: ConnectionModel?
    let id: String
    let origin: URL
    init(model: ConnectionModel, id: String, origin: URL) {self.model = model; self.id = id; self.origin = origin}
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        guard let model, let device = model.devices.first(where: {$0.id == id && $0.webView === message.webView}),
              message.frameInfo.isMainFrame, let url = message.frameInfo.request.url,
              url.scheme == origin.scheme, url.host == origin.host, url.port == origin.port,
              let body = message.body as? [String: Any] else {replyHandler(nil, "forbidden"); return}
        ShareInbox.shared.handle(body, device: device, reply: replyHandler)
    }
}

// MARK: - App wiring

private struct ShareInboxModifier: ViewModifier {
    @ObservedObject var model: ConnectionModel
    @Environment(\.scenePhase) private var scenePhase
    @State private var preview: ShareComposer?

    func body(content: Content) -> some View {
        content
            .onAppear {
                ShareInbox.shared.attach(model)
                #if targetEnvironment(simulator)
                let args = (ProcessInfo.processInfo.environment["CAGE_TEST_ARGS"] ?? "").split(separator: " ").map(String.init)
                if args.contains("-seedshare") {
                    // Demo reset: fresh snapshot, no pending shares.
                    if let shares = ShareStore.sharesURL {try? FileManager.default.removeItem(at: shares)}
                    ShareStore.writeSnapshot(.demo())
                }
                if ShareComposer.previewArgs(args) {preview = ShareComposer.preview(args)}
                #endif
            }
            .onOpenURL {ShareInbox.shared.open($0)}
            .onChange(of: scenePhase) {_, phase in
                if phase == .active {ShareInbox.shared.process()}
            }
            .sheet(item: $preview) {composer in
                // Simulator preview of the extension UI; "发送" goes through the same inbox as the real extension.
                ShareRootView(composer: composer, cancel: {
                    composer.discard(); preview = nil
                }, send: {
                    do {
                        _ = try composer.commit()
                        preview = nil
                        ShareInbox.shared.process()
                    } catch {composer.failure = String(localized: "没能保存要发送的内容，请重试。")}
                }, openApp: {
                    composer.discard(); preview = nil
                }).interactiveDismissDisabled()
            }
    }
}

extension View {
    func cageShareInbox(_ model: ConnectionModel) -> some View {modifier(ShareInboxModifier(model: model))}
}
