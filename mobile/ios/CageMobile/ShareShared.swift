// Shared by the app and the CageShare extension: App Group layout, snapshot.json and share.json.
// See .airbuild/share-contract.md.
import Foundation
import SwiftUI
import UIKit
import WidgetKit

struct ShareSnapshot: Codable {
    struct Target: Codable, Equatable {var device: String; var session: String}
    struct Project: Codable, Hashable {var path: String; var name: String}
    struct Session: Codable, Hashable, Identifiable {
        var id: String
        var title: String
        var project: String
        var status: String
        var updated: Double
        /// Tool a waiting session wants to run (name only, e.g. "Bash"); optional, shown by the widgets.
        var tool: String? = nil
    }
    struct Device: Codable, Identifiable {
        var id: String
        var name: String
        var lastOnline: Double?
        var uploads: Bool?
        var projects: [Project]
        var sessions: [Session]
    }
    var version = 1
    var updated: Double = Date().timeIntervalSince1970
    var lastTarget: Target?
    var devices: [Device] = []
    static let maxSessions = 50
}

struct ShareManifest: Codable, Identifiable {
    struct Target: Codable, Equatable {
        var session: String?
        var newSessionIn: String?
    }
    struct File: Codable {
        var file: String
        var name: String
        var mime: String
        var size: Int64
    }
    var version = 1
    var id: String
    var created: Double
    var device: String
    var target: Target
    var text: String
    var source: String
    var files: [File]
}

enum ShareStore {
    static let maxFileSize: Int64 = 48 << 20
    static let chunkLimit = 45056

    static var groupID: String? {
        (Bundle.main.object(forInfoDictionaryKey: "CageAppGroup") as? String).flatMap {$0.hasPrefix("group.") ? $0 : nil}
    }
    static var container: URL? {
        groupID.flatMap {FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0)}
    }
    static var snapshotURL: URL? {container?.appendingPathComponent("snapshot.json")}
    static var sharesURL: URL? {container?.appendingPathComponent("shares", isDirectory: true)}

    /// Share IDs are UUID strings; anything else is never turned into a path.
    static func isValidID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 64 && id.allSatisfy {$0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-")}
    }
    static func shareDirectory(_ id: String) -> URL? {
        guard isValidID(id) else {return nil}
        return sharesURL?.appendingPathComponent(id, isDirectory: true)
    }

    static func readSnapshot() -> ShareSnapshot? {
        guard let url = snapshotURL, let data = try? Data(contentsOf: url) else {return nil}
        return try? JSONDecoder().decode(ShareSnapshot.self, from: data)
    }
    static func writeSnapshot(_ snapshot: ShareSnapshot) {
        guard let url = snapshotURL else {return}
        var value = snapshot
        value.updated = Date().timeIntervalSince1970
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(value) else {return}
        try? data.write(to: url, options: [.atomic])
        reloadWidgets()
    }

    /// Widgets follow snapshot.json. Reloads are throttled to one per 10 s (plus a trailing one);
    /// `force` reloads right away, e.g. when the app goes to the background.
    private static var lastReload: TimeInterval = 0
    private static var reloadScheduled = false
    static func reloadWidgets(force: Bool = false) {
        guard Thread.isMainThread else {DispatchQueue.main.async {reloadWidgets(force: force)}; return}
        let now = Date().timeIntervalSince1970, gap: TimeInterval = 10
        if force || now - lastReload >= gap {
            lastReload = now
            WidgetCenter.shared.reloadAllTimelines()
        } else if !reloadScheduled {
            reloadScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + gap - (now - lastReload)) {
                reloadScheduled = false
                lastReload = Date().timeIntervalSince1970
                WidgetCenter.shared.reloadAllTimelines()
            }
        }
    }
    /// Mirrors the app lock setting so the extension can ask for authentication before showing session titles.
    static let lockEnabledKey = "lockEnabled"
    static var groupDefaults: UserDefaults? {groupID.flatMap {UserDefaults(suiteName: $0)}}
    static var lockEnabled: Bool {
        get {groupDefaults?.bool(forKey: lockEnabledKey) ?? false}
        set {groupDefaults?.set(newValue, forKey: lockEnabledKey)}
    }
    static func readManifest(_ id: String) -> ShareManifest? {
        guard let dir = shareDirectory(id), let data = try? Data(contentsOf: dir.appendingPathComponent("share.json")),
              let manifest = try? JSONDecoder().decode(ShareManifest.self, from: data), manifest.id == id else {return nil}
        return manifest
    }
}

/// "纸上墨水" design tokens (light / dark), shared with the extension.
enum ShareInk {
    private static func pair(_ light: UInt32, _ dark: UInt32) -> Color {
        func ui(_ v: UInt32) -> UIColor {
            UIColor(red: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: 1)
        }
        return Color(uiColor: UIColor {$0.userInterfaceStyle == .dark ? ui(dark) : ui(light)})
    }
    static let paper = pair(0xFAF9F7, 0x131313)
    static let card = pair(0xFFFFFF, 0x1E201E)
    static let soft = pair(0xF3F4F0, 0x292D29)
    static let ink = pair(0x303231, 0xE6E7E3)
    static let muted = pair(0x626661, 0xABB0A8)
    static let line = pair(0xDEDFD9, 0x414640)
    static let selected = pair(0xE9EDE6, 0x364438)
    static let green = pair(0x426745, 0xA0C8A4)
    static let greenDot = pair(0x3E8E56, 0x7FCB91)
    static let amberDot = pair(0xD49B38, 0xE3B566)
    static let amberText = pair(0xB7791F, 0xE3B566)
    static let error = pair(0xA23228, 0xFFA49B)
}
