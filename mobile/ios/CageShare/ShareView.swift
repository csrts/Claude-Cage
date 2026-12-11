// "分享到会话" UI. Compiled into the CageShare extension and (for the simulator preview hook) the app.
import ImageIO
import LocalAuthentication
import SwiftUI
import UIKit
import UniformTypeIdentifiers

@MainActor
final class ShareComposer: ObservableObject, Identifiable {
    enum Kind {case image, file, link}
    struct Item: Identifiable {
        let id = UUID()
        var kind: Kind
        var name: String
        var size: Int64 = 0
        var mime = "application/octet-stream"
        var thumbnail: UIImage?
        var staged: String?
        var link: URL?
        var title: String?
        var oversize: Bool {kind != .link && size > ShareStore.maxFileSize}
    }
    enum Loaded {case item(Item), text(String)}

    /// Also the share ID.
    nonisolated let id = UUID().uuidString
    @Published var items: [Item] = []
    @Published var loading = false
    @Published var caption = ""
    @Published var snapshot: ShareSnapshot?
    @Published var deviceID: String?
    @Published var target: ShareManifest.Target?
    @Published var failure: String?
    /// The app lock is on: session titles stay hidden and Send stays off until the user authenticates.
    @Published var locked = ShareStore.lockEnabled
    @Published var lockMessage: String?
    private var authenticating = false
    let staging: URL

    init() {
        staging = ShareStore.sharesURL?.appendingPathComponent(".staging-" + id, isDirectory: true)
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("cage-share-" + id, isDirectory: true)
    }

    // MARK: Derived state

    var paired: Bool {!(snapshot?.devices.isEmpty ?? true)}
    var device: ShareSnapshot.Device? {snapshot?.devices.first {$0.id == deviceID}}
    var uploadsBlocked: Bool {device?.uploads == false}
    var attachments: [Item] {items.filter {$0.kind != .link}}
    var sendable: [Item] {uploadsBlocked ? [] : attachments.filter {!$0.oversize && $0.staged != nil}}
    var text: String {caption.trimmingCharacters(in: .whitespacesAndNewlines)}
    var canSend: Bool {!locked && !loading && device != nil && target != nil && (!sendable.isEmpty || !text.isEmpty)}
    var session: ShareSnapshot.Session? {
        guard let id = target?.session else {return nil}
        return device?.sessions.first {$0.id == id}
    }
    func projectName(_ path: String) -> String {
        device?.projects.first {$0.path == path}?.name ?? (path as NSString).lastPathComponent
    }
    /// Project used by the "新建会话" row.
    var newSessionProject: String? {
        target?.newSessionIn ?? session?.project ?? device?.projects.first?.path ?? device?.sessions.first?.project
    }
    var source: String {
        if items.contains(where: {$0.kind == .link}) {return String(localized: "网页")}
        if !items.isEmpty, items.allSatisfy({$0.kind == .image}) {return String(localized: "照片")}
        if items.isEmpty {return String(localized: "文字")}
        return String(localized: "文件")
    }
    var summary: String {
        var parts: [String] = []
        let images = items.filter {$0.kind == .image}.count
        let files = items.filter {$0.kind == .file}.count
        let links = items.filter {$0.kind == .link}.count
        if images > 0 {parts.append(String(localized: "\(images) 张图片"))}
        if files > 0 {parts.append(String(localized: "\(files) 个文件"))}
        if links > 0 {parts.append(String(localized: "\(links) 个链接"))}
        let bytes = attachments.reduce(Int64(0)) {$0 + $1.size}
        if bytes > 0 {parts.append(Self.size(bytes))}
        return parts.joined(separator: " · ")
    }
    static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .binary)
    }

    // MARK: Target selection

    func chooseDefaults() {
        guard let snapshot, !snapshot.devices.isEmpty else {deviceID = nil; target = nil; return}
        if let last = snapshot.lastTarget, let device = snapshot.devices.first(where: {$0.id == last.device}) {
            deviceID = device.id
            target = device.sessions.contains(where: {$0.id == last.session}) ? .init(session: last.session) : Self.defaultTarget(device)
            return
        }
        let recent = snapshot.devices.max {
            ($0.sessions.map(\.updated).max() ?? $0.lastOnline ?? 0) < ($1.sessions.map(\.updated).max() ?? $1.lastOnline ?? 0)
        }
        deviceID = recent?.id
        target = recent.flatMap(Self.defaultTarget)
    }
    func selectDevice(_ id: String) {
        guard id != deviceID, let device = snapshot?.devices.first(where: {$0.id == id}) else {return}
        deviceID = id
        target = Self.defaultTarget(device)
    }
    static func defaultTarget(_ device: ShareSnapshot.Device) -> ShareManifest.Target? {
        if let session = device.sessions.max(by: {$0.updated < $1.updated}) {return .init(session: session.id)}
        if let project = device.projects.first {return .init(newSessionIn: project.path)}
        return nil
    }

    // MARK: App lock

    func unlock() {
        guard locked, !authenticating else {return}
        let context = LAContext()
        var error: NSError?
        lockMessage = nil
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            // Same as the app: without a device passcode the lock can't be satisfied.
            if (error as? LAError)?.code == .passcodeNotSet {locked = false}
            else {lockMessage = error?.localizedDescription}
            return
        }
        authenticating = true
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: String(localized: "解锁 Cage")) {success, error in
            Task {@MainActor in
                self.authenticating = false
                if success {self.locked = false; return}
                switch (error as? LAError)?.code {
                case .userCancel?, .systemCancel?, .appCancel?, .notInteractive?: self.lockMessage = nil
                default: self.lockMessage = error?.localizedDescription
                }
            }
        }
    }

    // MARK: Loading the shared items

    func load(_ inputs: [NSExtensionItem]) async {
        loading = true
        defer {loading = false}
        var texts: [String] = []
        var index = 0
        for input in inputs {
            let title = (input.attributedTitle ?? input.attributedContentText)?.string
            for provider in input.attachments ?? [] where items.count < 20 {
                switch await Self.loadItem(provider, index: index, staging: staging, title: title) {
                case .item(let item)?: items.append(item); index += 1
                case .text(let text)?: texts.append(text)
                case nil: break
                }
            }
        }
        var lines = items.compactMap {$0.link?.absoluteString}
        for text in texts {
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty, !lines.contains(value) {lines.append(value)}
        }
        if caption.isEmpty {caption = lines.joined(separator: "\n")}
    }

    nonisolated static func loadItem(_ provider: NSItemProvider, index: Int, staging: URL, title: String?) async -> Loaded? {
        let types = provider.registeredContentTypes
        if let type = types.first(where: {$0.conforms(to: .image)}) {
            if let item = await loadFile(provider, type: type, index: index, staging: staging, image: true) {return .item(item)}
            // Some apps only hand over an in-memory UIImage.
            return await loadImage(provider, index: index, staging: staging).map(Loaded.item)
        }
        let isFile = types.contains {$0.conforms(to: .fileURL)}
        if !isFile, types.contains(where: {$0.conforms(to: .url)}), let url = await loadObject(provider, URL.self) {
            if ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
                let name = title.flatMap {$0.isEmpty || $0 == url.absoluteString ? nil : $0}
                return .item(Item(kind: .link, name: url.host ?? url.absoluteString, link: url, title: name))
            }
            if !url.isFileURL {return .text(url.absoluteString)}
        }
        // Plain text from a text field has no file name; a .txt/.md from Files has one and stays a file.
        let named = provider.suggestedName.map {!($0 as NSString).pathExtension.isEmpty} ?? false
        if !isFile, !named, types.contains(where: {$0.conforms(to: .plainText)}), let text = await loadObject(provider, String.self) {
            return .text(text)
        }
        guard let type = types.first(where: {$0.conforms(to: .data) && !$0.conforms(to: .url)}) ?? types.first(where: {!$0.conforms(to: .url)})
                ?? types.first else {return nil}
        return await loadFile(provider, type: type, index: index, staging: staging, image: false).map(Loaded.item)
    }

    nonisolated private static func loadObject<T: _ObjectiveCBridgeable>(_ provider: NSItemProvider, _ type: T.Type) async -> T?
    where T._ObjectiveCType: NSItemProviderReading {
        await withCheckedContinuation {continuation in
            _ = provider.loadObject(ofClass: type) {value, _ in continuation.resume(returning: value)}
        }
    }

    /// Fallback for providers without a file representation. Loads the encoded bytes and lets ImageIO downsample them,
    /// so a full-size bitmap is never decoded (share extensions have a tight memory limit).
    nonisolated private static func loadImage(_ provider: NSItemProvider, index: Int, staging: URL) async -> Item? {
        for type in provider.registeredContentTypes where type.conforms(to: .image) {
            let data: Data? = await withCheckedContinuation {continuation in
                _ = provider.loadDataRepresentation(for: type) {data, _ in continuation.resume(returning: data)}
            }
            guard let data, !data.isEmpty else {continue}
            try? FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            let source = staging.appendingPathComponent("\(index).source")
            defer {try? FileManager.default.removeItem(at: source)}
            do {try data.write(to: source)} catch {return nil}
            let dest = staging.appendingPathComponent("\(index).jpg")
            guard convertToJPEG(source, dest) else {continue}
            let base = provider.suggestedName.map {($0 as NSString).deletingPathExtension} ?? "IMG_\(index + 1)"
            var item = Item(kind: .image, name: (base.isEmpty ? "IMG_\(index + 1)" : base) + ".jpg", size: fileSize(dest), mime: "image/jpeg",
                            thumbnail: thumbnail(dest), staged: dest.lastPathComponent)
            if item.oversize {try? FileManager.default.removeItem(at: dest); item.staged = nil}
            return item
        }
        return nil
    }

    nonisolated private static func loadFile(_ provider: NSItemProvider, type: UTType, index: Int, staging: URL, image: Bool) async -> Item? {
        let suggested = provider.suggestedName
        return await withCheckedContinuation {continuation in
            // The URL only lives for the duration of this callback, so stage the copy here.
            _ = provider.loadFileRepresentation(for: type, openInPlace: false) {url, _, _ in
                continuation.resume(returning: url.flatMap {stage($0, type: type, suggested: suggested, index: index, staging: staging, image: image)})
            }
        }
    }

    nonisolated private static func stage(_ url: URL, type: UTType, suggested: String?, index: Int, staging: URL, image: Bool) -> Item? {
        let fm = FileManager.default
        var ext = url.pathExtension.isEmpty ? (type.preferredFilenameExtension ?? "bin") : url.pathExtension
        ext = String(ext.lowercased().filter {$0.isASCII && ($0.isLetter || $0.isNumber)}.prefix(10))
        if ext.isEmpty {ext = "bin"}
        var name = suggested ?? url.lastPathComponent
        if (name as NSString).pathExtension.isEmpty {name += "." + ext}
        var item = Item(kind: image ? .image : .file, name: name, size: fileSize(url),
                        mime: UTType(filenameExtension: ext)?.preferredMIMEType ?? type.preferredMIMEType ?? "application/octet-stream",
                        thumbnail: image ? thumbnail(url) : nil)
        try? fm.createDirectory(at: staging, withIntermediateDirectories: true)
        if image, !["png", "jpg", "jpeg", "gif", "webp"].contains(ext) {
            // HEIC and friends become JPEG, which every host can read.
            let dest = staging.appendingPathComponent("\(index).jpg")
            if convertToJPEG(url, dest) {
                item.staged = dest.lastPathComponent; item.size = fileSize(dest); item.mime = "image/jpeg"
                item.name = (name as NSString).deletingPathExtension + ".jpg"
                if item.oversize {try? fm.removeItem(at: dest); item.staged = nil}
                return item
            }
        }
        guard !item.oversize else {return item}
        let dest = staging.appendingPathComponent("\(index).\(ext)")
        do {try fm.copyItem(at: url, to: dest)} catch {return nil}
        item.size = fileSize(dest)
        item.staged = item.oversize ? nil : dest.lastPathComponent
        return item
    }

    nonisolated static func fileSize(_ url: URL) -> Int64 {
        Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }
    nonisolated private static func thumbnail(_ url: URL) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {return nil}
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: 300]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary).map {UIImage(cgImage: $0)}
    }
    nonisolated static let maxImageEdge: CGFloat = 4096
    /// HEIC/HEIF/TIFF/RAW → upright JPEG (quality 0.9), long edge at most 4096 px.
    nonisolated private static func convertToJPEG(_ url: URL, _ dest: URL) -> Bool {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {return false}
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let width = (properties?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let height = (properties?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        let edge = min(Int(maxImageEdge), max(width, height, 1))
        // The thumbnail API applies the EXIF orientation and downsamples without decoding the full image.
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceShouldCacheImmediately: true,
                                        kCGImageSourceThumbnailMaxPixelSize: edge]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let output = CGImageDestinationCreateWithURL(dest as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {return false}
        CGImageDestinationAddImage(output, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        return CGImageDestinationFinalize(output)
    }

    // MARK: Commit

    /// Moves the staged files into shares/<id>/ with share.json and returns the share ID.
    func commit() throws -> String {
        guard canSend, let device, let target, let dir = ShareStore.shareDirectory(id), let shares = ShareStore.sharesURL else {
            throw CocoaError(.fileWriteNoPermission)
        }
        let fm = FileManager.default
        try fm.createDirectory(at: shares, withIntermediateDirectories: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        var files: [ShareManifest.File] = []
        for item in sendable {
            guard let file = item.staged else {continue}
            let size = Self.fileSize(staging.appendingPathComponent(file))
            guard size > 0, size <= ShareStore.maxFileSize else {continue}
            files.append(.init(file: file, name: item.name, mime: item.mime, size: size))
        }
        let keep = Set(files.map(\.file))
        for name in (try? fm.contentsOfDirectory(atPath: staging.path)) ?? [] where !keep.contains(name) {
            try? fm.removeItem(at: staging.appendingPathComponent(name))
        }
        let manifest = ShareManifest(id: id, created: Date().timeIntervalSince1970, device: device.id, target: target,
                                     text: text, source: source, files: files)
        try JSONEncoder().encode(manifest).write(to: staging.appendingPathComponent("share.json"), options: .atomic)
        if staging.deletingLastPathComponent().standardizedFileURL == shares.standardizedFileURL {
            try fm.moveItem(at: staging, to: dir)
        } else {
            try fm.copyItem(at: staging, to: dir); try? fm.removeItem(at: staging)
        }
        return id
    }
    func discard() {try? FileManager.default.removeItem(at: staging)}
}

// MARK: - Formatting

enum ShareFormat {
    /// Dates follow the language the strings resolved to, not only the system region.
    static var locale: Locale {Locale(identifier: Bundle.main.preferredLocalizations.first ?? "zh-Hans")}
    static func status(_ value: String) -> String {
        switch value {
        case "waiting": return String(localized: "等待审批")
        case "running": return String(localized: "运行中")
        case "done": return String(localized: "已完成")
        default: return String(localized: "空闲")
        }
    }
    static func dot(_ value: String) -> Color {
        switch value {
        case "waiting": return ShareInk.amberDot
        case "running": return ShareInk.greenDot
        default: return ShareInk.muted.opacity(0.45)
        }
    }
    static func ago(_ time: Double) -> String {
        let date = Date(timeIntervalSince1970: time)
        let delta = Date().timeIntervalSince(date)
        if delta < 60 {return String(localized: "刚刚")}
        if delta < 6 * 86400 {
            let formatter = RelativeDateTimeFormatter()
            formatter.locale = locale
            formatter.dateTimeStyle = .named
            return formatter.localizedString(for: date, relativeTo: Date())
        }
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.setLocalizedDateFormatFromTemplate("MMMd")
        return formatter.string(from: date)
    }
    static func online(_ time: Double?) -> String {
        guard let time else {return String(localized: "还没有在线记录")}
        let ago = ago(time)
        return String(localized: "\(ago)在线")
    }
    static func onlineDot(_ time: Double?) -> Color {
        guard let time, Date().timeIntervalSince1970 - time < 15 * 60 else {return ShareInk.muted.opacity(0.45)}
        return ShareInk.greenDot
    }
}

// MARK: - Views

enum SharePage: Hashable {case devices, sessions}

struct ShareRootView: View {
    @ObservedObject var composer: ShareComposer
    let cancel: () -> Void
    let send: () -> Void
    let openApp: () -> Void
    @State private var path: [SharePage] = []

    var body: some View {
        NavigationStack(path: $path) {
            ShareMainPage(composer: composer, cancel: cancel, send: send, openApp: openApp)
                .toolbar(.hidden, for: .navigationBar)
                .navigationDestination(for: SharePage.self) {page in
                    Group {
                        switch page {
                        case .devices: ShareDevicePage(composer: composer)
                        case .sessions: ShareSessionPage(composer: composer)
                        }
                    }.toolbar(.hidden, for: .navigationBar)
                }
        }.tint(ShareInk.ink)
    }
}

private struct SharePill: View {
    let title: LocalizedStringKey
    var primary = false
    var symbol: String?
    var body: some View {
        HStack(spacing: 3) {
            if let symbol {Image(systemName: symbol).font(.system(size: 13, weight: .semibold))}
            Text(title)
        }
        .font(.system(size: 15, weight: primary ? .semibold : .regular))
        .foregroundStyle(primary ? ShareInk.paper : ShareInk.ink)
        .padding(.horizontal, 13).frame(height: 32)
        .background(primary ? ShareInk.ink : ShareInk.soft, in: Capsule())
        .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
    }
}

private struct ShareIconBox: View {
    let symbol: String
    var size: CGFloat = 30
    var body: some View {
        Image(systemName: symbol).font(.system(size: size * 0.47)).foregroundStyle(ShareInk.ink)
            .frame(width: size, height: size).background(ShareInk.soft, in: RoundedRectangle(cornerRadius: size * 0.27))
            .accessibilityHidden(true)
    }
}

private struct ShareDot: View {
    let color: Color
    var body: some View {Circle().fill(color).frame(width: 8, height: 8).accessibilityHidden(true)}
}

/// card background, 1pt line stroke, radius 16, rows separated by hairlines.
private struct ShareCard<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        VStack(spacing: 0) {content}
            .background(ShareInk.card, in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(ShareInk.line, lineWidth: 1))
    }
}

private struct ShareDivider: View {
    var inset: CGFloat = 12
    var body: some View {Rectangle().fill(ShareInk.line).frame(height: 1).padding(.leading, inset)}
}

private struct ShareNote: View {
    enum Tone {case info, warning, error}
    let tone: Tone
    let text: String
    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: tone == .info ? "info.circle" : tone == .warning ? "exclamationmark.triangle" : "exclamationmark.circle")
                .font(.system(size: 13)).padding(.top, 1).accessibilityHidden(true)
            Text(text).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(tone == .info ? ShareInk.muted : tone == .warning ? ShareInk.amberText : ShareInk.error)
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(tone == .info ? ShareInk.soft : tone == .warning ? ShareInk.amberDot.opacity(0.14) : ShareInk.error.opacity(0.10),
                    in: RoundedRectangle(cornerRadius: 14))
        .accessibilityElement(children: .combine)
    }
}

private struct ShareSectionTitle: View {
    let title: LocalizedStringKey
    var body: some View {
        Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(ShareInk.muted)
            .padding(.leading, 4).padding(.top, 18).padding(.bottom, 8).accessibilityAddTraits(.isHeader)
    }
}

private struct SharePageHeader: View {
    let title: LocalizedStringKey
    let back: () -> Void
    var body: some View {
        ZStack {
            Text(title).font(.system(size: 17, weight: .semibold)).accessibilityAddTraits(.isHeader)
            HStack {
                Button(action: back) {SharePill(title: "返回", symbol: "chevron.left")}.buttonStyle(.plain)
                Spacer()
            }
        }.foregroundStyle(ShareInk.ink).padding(.horizontal, 14).frame(height: 56)
    }
}

private struct ShareMainPage: View {
    @ObservedObject var composer: ShareComposer
    let cancel: () -> Void
    let send: () -> Void
    let openApp: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            header
            if composer.locked {
                lockedView
            } else if composer.snapshot == nil || !composer.paired {
                unpaired
            } else {
                ScrollView {content.padding(.horizontal, 16).padding(.bottom, 24)}
                    .scrollDismissesKeyboard(.interactively)
            }
        }.background(ShareInk.paper.ignoresSafeArea())
    }

    private var header: some View {
        ZStack {
            HStack(spacing: 7) {
                Image("CageMark").resizable().scaledToFit().frame(width: 22, height: 22)
                    .clipShape(RoundedRectangle(cornerRadius: 6)).accessibilityHidden(true)
                Text("发送到 Cage").font(.system(size: 17, weight: .semibold))
            }.accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
            HStack {
                Button(action: cancel) {SharePill(title: "取消")}.buttonStyle(.plain)
                Spacer()
                Button(action: send) {SharePill(title: "发送", primary: true)}.buttonStyle(.plain)
                    .disabled(!composer.canSend).opacity(composer.canSend ? 1 : 0.35)
                    .accessibilityLabel(composer.target == nil && composer.paired ? Text("请先选择会话") : Text("发送"))
            }
        }.foregroundStyle(ShareInk.ink).padding(.horizontal, 14).frame(height: 56)
    }

    private var lockedView: some View {
        VStack(spacing: 12) {
            Spacer()
            ShareIconBox(symbol: "lock", size: 64)
            Text("Cage 已锁定").font(.system(size: 18, weight: .semibold)).foregroundStyle(ShareInk.ink).padding(.top, 6)
            Text("验证身份后才能选择会话并发送。")
                .font(.system(size: 14)).foregroundStyle(ShareInk.muted).multilineTextAlignment(.center)
            Button {composer.unlock()} label: {
                Text("解锁").font(.headline).foregroundStyle(ShareInk.paper)
                    .frame(maxWidth: .infinity, minHeight: 52).background(ShareInk.ink, in: RoundedRectangle(cornerRadius: 16))
            }.buttonStyle(.plain).padding(.top, 12)
            if let message = composer.lockMessage {
                Text(message).font(.footnote).foregroundStyle(ShareInk.muted).multilineTextAlignment(.center)
            }
            Spacer(); Spacer()
        }.padding(.horizontal, 32).frame(maxWidth: 440)
    }

    private var unpaired: some View {
        VStack(spacing: 12) {
            Spacer()
            ShareIconBox(symbol: "desktopcomputer", size: 64)
            Text("还没有连接电脑").font(.system(size: 18, weight: .semibold)).foregroundStyle(ShareInk.ink).padding(.top, 6)
            Text("在 Cage 里扫码连接电脑后，就可以把图片、文件和链接发到会话。")
                .font(.system(size: 14)).foregroundStyle(ShareInk.muted).multilineTextAlignment(.center)
            Button(action: openApp) {
                Text("打开 Cage 去连接").font(.headline).foregroundStyle(ShareInk.paper)
                    .frame(maxWidth: .infinity, minHeight: 52).background(ShareInk.ink, in: RoundedRectangle(cornerRadius: 16))
            }.buttonStyle(.plain).padding(.top, 12)
            Spacer(); Spacer()
        }.padding(.horizontal, 32).frame(maxWidth: 440)
    }

    @ViewBuilder private var content: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !composer.items.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {ForEach(composer.items) {preview($0)}}.padding(.horizontal, 16).padding(.vertical, 2)
                }.padding(.horizontal, -16).padding(.top, 4)
                Text(composer.summary).font(.system(size: 13)).foregroundStyle(ShareInk.muted).padding(.leading, 4).padding(.top, 10)
            } else if composer.loading {
                ProgressView().frame(maxWidth: .infinity, minHeight: 84)
            }
            ShareSectionTitle(title: "发送到")
            ShareCard {
                NavigationLink(value: SharePage.devices) {deviceRow}.buttonStyle(.plain)
                ShareDivider(inset: 54)
                NavigationLink(value: SharePage.sessions) {sessionRow}.buttonStyle(.plain)
            }
            if composer.uploadsBlocked, !composer.attachments.isEmpty, let device = composer.device {
                ShareNote(tone: .warning, text: String(localized: "\(device.name) 上的 Cage 版本较旧，不能接收图片和文件。请在电脑上更新 Cage；这次只会发送附言文字。"))
                    .padding(.top, 10)
            }
            ShareSectionTitle(title: "附一句话（可选）")
            TextField("比如：按这两张截图改一下按钮间距", text: $composer.caption, axis: .vertical)
                .lineLimit(3...8).font(.system(size: 16)).foregroundStyle(ShareInk.ink)
                .padding(12).frame(minHeight: 76, alignment: .topLeading)
                .background(ShareInk.card, in: RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(ShareInk.line, lineWidth: 1))
            VStack(spacing: 8) {
                let oversize = composer.attachments.filter(\.oversize)
                if oversize.isEmpty || composer.uploadsBlocked {
                    ShareNote(tone: .info, text: String(localized: "点“发送”后会打开 Cage 完成发送。内容只经过你的加密连接，不上传别处。"))
                } else {
                    ForEach(oversize) {item in
                        let size = ShareComposer.size(item.size)
                        ShareNote(tone: .error, text: String(localized: "\(item.name) 有 \(size)，超过 48 MB 上限，不能发送。可以先压缩或分开发送。"))
                    }
                }
                if let failure = composer.failure {ShareNote(tone: .error, text: failure)}
            }.padding(.top, 14)
        }
    }

    private var deviceRow: some View {
        HStack(spacing: 12) {
            ShareIconBox(symbol: "desktopcomputer")
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: composer.device?.name ?? "").font(.system(size: 16)).lineLimit(1)
                HStack(spacing: 5) {
                    ShareDot(color: ShareFormat.onlineDot(composer.device?.lastOnline))
                    Text(ShareFormat.online(composer.device?.lastOnline)).font(.system(size: 13)).foregroundStyle(ShareInk.muted)
                }
            }
            Spacer(minLength: 8)
            Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(ShareInk.muted)
        }
        .foregroundStyle(ShareInk.ink).padding(.horizontal, 12).padding(.vertical, 6).frame(minHeight: 52).contentShape(Rectangle())
        .accessibilityElement(children: .combine).accessibilityHint(Text("选择电脑"))
    }

    private var sessionRow: some View {
        HStack(spacing: 12) {
            ShareIconBox(symbol: composer.target?.newSessionIn != nil ? "plus" : "text.bubble")
            VStack(alignment: .leading, spacing: 2) {
                if let session = composer.session {
                    Text(verbatim: session.title).font(.system(size: 16)).lineLimit(1)
                    Text(verbatim: composer.projectName(session.project) + " · " + ShareFormat.status(session.status))
                        .font(.system(size: 13)).foregroundStyle(ShareInk.muted).lineLimit(1)
                } else if let project = composer.target?.newSessionIn {
                    Text("新建会话").font(.system(size: 16))
                    let name = composer.projectName(project)
                    Text("在 \(name) 里开始").font(.system(size: 13)).foregroundStyle(ShareInk.muted).lineLimit(1)
                } else {
                    Text("选择会话").font(.system(size: 16)).foregroundStyle(ShareInk.muted)
                }
            }
            Spacer(minLength: 8)
            Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(ShareInk.muted)
        }
        .foregroundStyle(ShareInk.ink).padding(.horizontal, 12).padding(.vertical, 6).frame(minHeight: 52).contentShape(Rectangle())
        .accessibilityElement(children: .combine).accessibilityHint(Text("选择会话"))
    }

    @ViewBuilder private func preview(_ item: ShareComposer.Item) -> some View {
        let dimmed = composer.uploadsBlocked && item.kind != .link
        Group {
            switch item.kind {
            case .image:
                Group {
                    if let image = item.thumbnail {Image(uiImage: image).resizable().scaledToFill()}
                    else {ShareInk.soft.overlay(Image(systemName: "photo").foregroundStyle(ShareInk.muted))}
                }.frame(width: 84, height: 84).clipShape(RoundedRectangle(cornerRadius: 14))
            case .file:
                card(symbol: "doc", title: item.name, detail: ShareComposer.size(item.size))
            case .link:
                card(symbol: "link", title: item.title ?? item.link?.absoluteString ?? item.name, detail: item.link?.host ?? "")
            }
        }
        .overlay(alignment: .topTrailing) {
            if item.oversize {
                Image(systemName: "exclamationmark.circle.fill").font(.system(size: 20)).foregroundStyle(ShareInk.error)
                    .background(Circle().fill(ShareInk.paper).padding(2)).offset(x: 5, y: -5)
            }
        }
        .opacity(dimmed ? 0.35 : 1).padding(.top, 5).padding(.trailing, 5)
        .accessibilityElement(children: .ignore).accessibilityLabel(Text(verbatim: item.name))
    }

    private func card(symbol: String, title: String, detail: String) -> some View {
        HStack(spacing: 10) {
            ShareIconBox(symbol: symbol, size: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title).font(.system(size: 14, weight: .medium)).foregroundStyle(ShareInk.ink).lineLimit(1)
                Text(verbatim: detail).font(.system(size: 12)).foregroundStyle(ShareInk.muted).lineLimit(1)
            }
        }
        .padding(.horizontal, 12).frame(height: 64).frame(maxWidth: 230, alignment: .leading)
        .background(ShareInk.card, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(ShareInk.line, lineWidth: 1))
    }
}

private struct ShareDevicePage: View {
    @ObservedObject var composer: ShareComposer
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            SharePageHeader(title: "选择电脑") {dismiss()}
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ShareCard {
                        let devices = composer.snapshot?.devices ?? []
                        ForEach(Array(devices.enumerated()), id: \.element.id) {index, device in
                            if index > 0 {ShareDivider(inset: 32)}
                            Button {composer.selectDevice(device.id); dismiss()} label: {row(device)}.buttonStyle(.plain)
                        }
                    }
                    Text("在线状态是 Cage 最后一次打开时的情况。").font(.system(size: 13)).foregroundStyle(ShareInk.muted).padding(.horizontal, 4)
                }.padding(16)
            }
        }.background(ShareInk.paper.ignoresSafeArea())
    }

    private func row(_ device: ShareSnapshot.Device) -> some View {
        let count = device.sessions.count
        let detail = ShareFormat.online(device.lastOnline) + " · " + String(localized: "\(count) 个会话")
        return HStack(spacing: 12) {
            ShareDot(color: ShareFormat.onlineDot(device.lastOnline))
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: device.name).font(.system(size: 16)).lineLimit(1)
                Text(verbatim: detail).font(.system(size: 13)).foregroundStyle(ShareInk.muted)
            }
            Spacer(minLength: 8)
            if device.id == composer.deviceID {
                Image(systemName: "checkmark").font(.system(size: 16, weight: .semibold)).foregroundStyle(ShareInk.green)
            }
        }
        .foregroundStyle(ShareInk.ink).padding(.horizontal, 12).padding(.vertical, 6).frame(minHeight: 52).contentShape(Rectangle())
        .accessibilityElement(children: .combine).accessibilityAddTraits(device.id == composer.deviceID ? .isSelected : [])
    }
}

private struct ShareSessionPage: View {
    @ObservedObject var composer: ShareComposer
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private struct ProjectGroup: Identifiable {let id: String; let name: String; var sessions: [ShareSnapshot.Session]}
    private var groups: [ProjectGroup] {
        let sessions = (composer.device?.sessions ?? [])
            .filter {query.isEmpty || $0.title.localizedCaseInsensitiveContains(query)}
            .sorted {$0.updated > $1.updated}
        var result: [ProjectGroup] = []
        for session in sessions {
            if let index = result.firstIndex(where: {$0.id == session.project}) {result[index].sessions.append(session)}
            else {result.append(ProjectGroup(id: session.project, name: composer.projectName(session.project), sessions: [session]))}
        }
        return result
    }

    var body: some View {
        VStack(spacing: 0) {
            SharePageHeader(title: "选择会话") {dismiss()}
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 10) {
                        Image(systemName: "magnifyingglass").font(.system(size: 13)).foregroundStyle(ShareInk.muted)
                            .frame(width: 26, height: 26).background(ShareInk.soft, in: RoundedRectangle(cornerRadius: 7)).accessibilityHidden(true)
                        TextField("搜索会话", text: $query).font(.system(size: 16)).autocorrectionDisabled()
                    }
                    .padding(.horizontal, 10).frame(height: 46)
                    .background(ShareInk.card, in: RoundedRectangle(cornerRadius: 14))
                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(ShareInk.line, lineWidth: 1))
                    let groups = groups
                    if groups.isEmpty {
                        (query.isEmpty ? Text("这台电脑还没有会话") : Text("没有匹配的会话"))
                            .font(.system(size: 14)).foregroundStyle(ShareInk.muted).padding(.top, 18).padding(.leading, 4)
                    }
                    ForEach(groups) {group in
                        Text(verbatim: group.name).font(.system(size: 13, weight: .semibold)).foregroundStyle(ShareInk.muted)
                            .padding(.leading, 4).padding(.top, 16).padding(.bottom, 8).accessibilityAddTraits(.isHeader)
                        ShareCard {
                            ForEach(Array(group.sessions.enumerated()), id: \.element.id) {index, session in
                                if index > 0 {ShareDivider(inset: 32)}
                                Button {composer.target = .init(session: session.id); dismiss()} label: {row(session)}.buttonStyle(.plain)
                            }
                        }
                    }
                    if let project = composer.newSessionProject {
                        ShareCard {
                            Button {composer.target = .init(newSessionIn: project); dismiss()} label: {newRow(project)}.buttonStyle(.plain)
                        }.padding(.top, 14)
                    }
                }.padding(16)
            }.scrollDismissesKeyboard(.interactively)
        }.background(ShareInk.paper.ignoresSafeArea())
    }

    private func row(_ session: ShareSnapshot.Session) -> some View {
        let selected = composer.target?.session == session.id
        return HStack(spacing: 12) {
            ShareDot(color: ShareFormat.dot(session.status))
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: session.title).font(.system(size: 16)).lineLimit(1)
                Text(verbatim: ShareFormat.status(session.status) + " · " + ShareFormat.ago(session.updated))
                    .font(.system(size: 13)).foregroundStyle(ShareInk.muted)
            }
            Spacer(minLength: 8)
            if selected {Image(systemName: "checkmark").font(.system(size: 16, weight: .semibold)).foregroundStyle(ShareInk.green)}
        }
        .foregroundStyle(ShareInk.ink).padding(.horizontal, 12).padding(.vertical, 6).frame(minHeight: 52).contentShape(Rectangle())
        .accessibilityElement(children: .combine).accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func newRow(_ project: String) -> some View {
        let name = composer.projectName(project)
        let selected = composer.target?.newSessionIn == project
        return HStack(spacing: 12) {
            ShareIconBox(symbol: "plus")
            VStack(alignment: .leading, spacing: 2) {
                Text("新建会话").font(.system(size: 16))
                Text("在 \(name) 里开始").font(.system(size: 13)).foregroundStyle(ShareInk.muted).lineLimit(1)
            }
            Spacer(minLength: 8)
            if selected {Image(systemName: "checkmark").font(.system(size: 16, weight: .semibold)).foregroundStyle(ShareInk.green)}
        }
        .foregroundStyle(ShareInk.ink).padding(.horizontal, 12).padding(.vertical, 6).frame(minHeight: 52).contentShape(Rectangle())
        .accessibilityElement(children: .combine).accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: - Simulator fixtures

#if targetEnvironment(simulator)
extension ShareSnapshot {
    /// Demo data for screenshots. The IDs match the simulator preview workspaces ("preview-mac" / "preview-linux"),
    /// so a share sent to them opens the in-app preview.
    static func demo() -> ShareSnapshot {
        let zh = Bundle.main.preferredLocalizations.first?.hasPrefix("zh") ?? true
        let now = Date().timeIntervalSince1970
        func s(_ id: String, _ zhTitle: String, _ enTitle: String, _ project: String, _ status: String, _ ago: Double) -> Session {
            Session(id: id, title: zh ? zhTitle : enTitle, project: project, status: status, updated: now - ago)
        }
        // Projects and sessions mirror SimulatorWorkspacePreview's fixture, so a share reaches a real preview session.
        let cage = "/示例项目/cage", website = "/示例项目/website"
        let projects: [Project] = [.init(path: cage, name: "Cage"), .init(path: website, name: zh ? "个人网站" : "Website")]
        let sessions = [
            s("preview-ui", "检查移动端界面", "Check the mobile layout", cage, "done", 180),
            {var x = s("preview-approval", "工具审批示例", "Tool approval example", cage, "waiting", 20); x.tool = "Bash"; return x}(),
            s("preview-website", "调整首页排版", "Adjust the home page layout", website, "done", 26 * 3600),
        ]
        let mac = Device(id: "preview-mac", name: zh ? "我的电脑 · 模拟器预览" : "My Computer · Simulator Preview",
                         lastOnline: now - 120, uploads: true, projects: projects, sessions: sessions)
        let linux = Device(id: "preview-linux", name: zh ? "Linux 工作站 · 模拟器预览" : "Linux Workstation · Simulator Preview",
                           lastOnline: now - 20 * 3600, uploads: true, projects: projects, sessions: sessions)
        return ShareSnapshot(lastTarget: .init(device: mac.id, session: "preview-ui"), devices: [mac, linux])
    }
}

extension ShareComposer {
    /// CAGE_TEST_ARGS: -sharepreview | -sharepreview-unpaired | -sharepreview-oldhost | -sharepreview-big | -sharepreview-link
    static func previewArgs(_ args: [String]) -> Bool {args.contains {$0.hasPrefix("-sharepreview")}}
    static func preview(_ args: [String]) -> ShareComposer {
        let composer = ShareComposer()
        composer.locked = args.contains("-sharepreview-locked")
        if !args.contains("-sharepreview-unpaired") {
            var snapshot = ShareStore.readSnapshot() ?? .demo()
            if args.contains("-sharepreview-oldhost") {for index in snapshot.devices.indices {snapshot.devices[index].uploads = false}}
            composer.snapshot = snapshot
        }
        composer.chooseDefaults()
        if args.contains("-sharepreview-link") {
            let url = URL(string: "https://developer.apple.com/documentation/swiftui")!
            composer.items.append(Item(kind: .link, name: url.host!, link: url, title: "SwiftUI | Apple Developer Documentation"))
            composer.caption = url.absoluteString
        } else {
            composer.addSample(UIColor(red: 0.55, green: 0.48, blue: 0.40, alpha: 1), UIColor(red: 0.40, green: 0.35, blue: 0.29, alpha: 1), name: "IMG_0412.png")
            composer.addSample(UIColor(red: 0.36, green: 0.45, blue: 0.56, alpha: 1), UIColor(red: 0.20, green: 0.27, blue: 0.36, alpha: 1), name: "IMG_0413.png")
        }
        if args.contains("-sharepreview-big") {
            let zh = Bundle.main.preferredLocalizations.first?.hasPrefix("zh") ?? true
            composer.items.append(Item(kind: .file, name: zh ? "屏幕录制.mov" : "Screen Recording.mov", size: 63 << 20, mime: "video/quicktime"))
        }
        return composer
    }
    private func addSample(_ top: UIColor, _ bottom: UIColor, name: String) {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 600, height: 600)).image {context in
            let colors = [top.cgColor, bottom.cgColor] as CFArray
            let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1])!
            context.cgContext.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 600, y: 600), options: [])
        }
        guard let data = image.pngData() else {return}
        try? FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let file = "\(items.count).png"
        try? data.write(to: staging.appendingPathComponent(file))
        items.append(Item(kind: .image, name: name, size: Int64(data.count), mime: "image/png", thumbnail: image, staged: file))
    }
}
#endif
