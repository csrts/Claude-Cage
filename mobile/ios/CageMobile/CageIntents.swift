// Shortcuts: 连接电脑 / 打开会话 / 给会话发消息. All open the app; the app lock still applies there
// (WidgetLinks and ShareInbox do nothing while Cage is locked and pick the request up after unlocking).
import AppIntents
import Foundation

struct ConnectComputerIntent: AppIntent {
    static var title: LocalizedStringResource = "连接电脑"
    static var description = IntentDescription("打开 Cage 并连接这台电脑。")
    static var openAppWhenRun = true

    @Parameter(title: "电脑") var computer: ComputerEntity

    static var parameterSummary: some ParameterSummary {Summary("连接 \(\.$computer)")}

    @MainActor func perform() async throws -> some IntentResult {
        WidgetLinks.shared.request(device: computer.id, session: nil)
        return .result()
    }
}

struct OpenSessionIntent: AppIntent {
    static var title: LocalizedStringResource = "打开会话"
    static var description = IntentDescription("在 Cage 里打开这个会话。")
    static var openAppWhenRun = true

    @Parameter(title: "会话") var session: SessionEntity

    static var parameterSummary: some ParameterSummary {Summary("打开 \(\.$session)")}

    @MainActor func perform() async throws -> some IntentResult {
        WidgetLinks.shared.request(device: session.device, session: session.session)
        return .result()
    }
}

struct SendMessageIntent: AppIntent {
    static var title: LocalizedStringResource = "给会话发消息"
    static var description = IntentDescription("打开 Cage，把这段文字作为一条消息发到会话。")
    static var openAppWhenRun = true

    @Parameter(title: "会话") var session: SessionEntity
    @Parameter(title: "消息", inputOptions: String.IntentInputOptions(multiline: true)) var text: String

    static var parameterSummary: some ParameterSummary {Summary("把 \(\.$text) 发到 \(\.$session)")}

    @MainActor func perform() async throws -> some IntentResult {
        let message = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else {throw $text.needsValueError()}
        try ShareStore.writeTextShare(device: session.device, session: session.session, text: message,
                                      source: String(localized: "快捷指令"))
        ShareInbox.shared.process()
        return .result()
    }
}

struct CageShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: ConnectComputerIntent(), phrases: [
            "用\(.applicationName)连接电脑",
            "\(.applicationName)连接电脑",
        ], shortTitle: "连接电脑", systemImageName: "desktopcomputer")
        AppShortcut(intent: OpenSessionIntent(), phrases: [
            "用\(.applicationName)打开会话",
            "\(.applicationName)打开会话",
        ], shortTitle: "打开会话", systemImageName: "text.bubble")
        AppShortcut(intent: SendMessageIntent(), phrases: [
            "用\(.applicationName)给会话发消息",
            "\(.applicationName)发消息",
        ], shortTitle: "给会话发消息", systemImageName: "paperplane")
    }
}

extension ShareStore {
    /// A text-only share, written exactly like the CageShare extension does (shares/<id>/share.json);
    /// ShareInbox then opens the device and hands it to the page.
    static func writeTextShare(device: String, session: String, text: String, source: String) throws {
        let id = UUID().uuidString
        guard !device.isEmpty, !session.isEmpty, let shares = sharesURL, let dir = shareDirectory(id) else {
            throw CocoaError(.fileWriteNoPermission)
        }
        let manifest = ShareManifest(id: id, created: Date().timeIntervalSince1970, device: device,
                                     target: .init(session: session, newSessionIn: nil), text: text, source: source, files: [])
        let fm = FileManager.default
        try fm.createDirectory(at: shares, withIntermediateDirectories: true)
        // Stage next to the final folder and move it in, so the inbox never sees a half-written share.
        let staging = shares.appendingPathComponent(".staging-" + id, isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        do {
            try JSONEncoder().encode(manifest).write(to: staging.appendingPathComponent("share.json"), options: .atomic)
            try fm.moveItem(at: staging, to: dir)
        } catch {
            try? fm.removeItem(at: staging)
            throw error
        }
    }
}
