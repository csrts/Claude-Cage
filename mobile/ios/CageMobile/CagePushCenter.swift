import ActivityKit
import CryptoKit
import Foundation
import Security
import SwiftUI
import UserNotifications

/// Reverse routing stays on this handset. Never store a lookup secret or APNs
/// token here (or in preferences), nor trust a host name/address from a push.
private enum CagePushRoutes {
    struct Entry: Codable {let route: String; let host: Host}
    static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "io.github.lee-xeo.claude-cage.mobile.push-routes",
        kSecAttrAccount as String: "v1", kSecAttrSynchronizable as String: false
    ]
    static func load() throws -> [Entry] {
        var q = query
        q[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        if status == errSecItemNotFound {return []}
        guard status == errSecSuccess, let data = result as? Data else {throw InputError.unavailable}
        return try JSONDecoder().decode([Entry].self, from: data)
    }
    static func ensure(for host: Host) throws -> String {
        var all = try load()
        if let entry = all.first(where: {$0.host == host}) {return entry.route}
        let entry = Entry(route: UUID().uuidString.lowercased(), host: host)
        all.append(entry)
        let values: [String: Any] = [kSecValueData as String: try JSONEncoder().encode(all),
                                    kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        var status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(values) {_, value in value} as CFDictionary, nil)
        }
        guard status == errSecSuccess else {throw InputError.unavailable}
        return entry.route
    }
    static func saved(_ route: String) throws -> HostAccess? {
        guard let host = try load().first(where: {$0.route == route})?.host else {return nil}
        return try HostKeychain.read(host: host)
    }
}

private struct PushHostStatus: Decodable {
    let configured: Bool
    let registered: Bool?
}

private struct PushReply<T: Decodable>: Decodable {
    let status: Int
    let body: T?
}

private struct PushSummary: Decodable {
    struct List: Decodable {let sessions: [PushSummary]; let notice: String?}
    let id: String
    let state: String?
    let state_since: Date?
    let updated_at: Date
    let paused: Bool?
    let archived: Bool?
    let deleted: Bool?
    var visible: Bool {paused != true && archived != true && deleted != true}
}

private struct PushActivityRegistration: Encodable {
    let session_id: String
    let token: String
    let enabled: Bool
}

extension Data {
    fileprivate var pushHex: String {map {String(format: "%02x", $0)}.joined()}
}

@MainActor
final class CagePushCenter: ObservableObject {
    static let shared = CagePushCenter()
    static let review = "CAGE_OPEN_REVIEW"
    private static let preferencesKey = "cage-push-preferences-v1"
    private static let introKey = "cage-push-explained-v1"
    private static let queue = DispatchQueue(label: "CageMobile.paired-push", qos: .userInitiated)

    enum HostStatus: Equatable {case unknown, unreachable, locked, unsupported, unconfigured, ready, registered}
    @Published private(set) var statuses: [String: HostStatus] = [:]
    @Published private(set) var authorization: UNAuthorizationStatus = .notDetermined
    @Published private(set) var preferences = (try? JSONDecoder().decode(CagePushPreferences.self,
        from: UserDefaults.standard.data(forKey: preferencesKey) ?? Data())) ?? CagePushPreferences()
    @Published var intro = false
    @Published var fallback = false
    @Published private(set) var reviewCount = 0
    private var token: String?
    private var tokenFailed = false
    private var sent: [String: SHA256.Digest] = [:]
    private var refreshTask: Task<Void, Never>?
    private var refreshAgain = false
    private var pendingReview: CagePushTarget?
    private var active = false
    private var tokenTasks: [String: Task<Void, Never>] = [:]
    private var activityTokens: [String: String] = [:]
    private var activitySent: [String: String] = [:]
    private var removals: [CagePushTargetKey: String] = [:]
    private var retired: [CagePushTargetKey: Date] = [:]
    weak var model: ConnectionModel?

    var permitted: Bool {[.authorized, .provisional, .ephemeral].contains(authorization)}
    var systemActivities: Bool {ActivityAuthorizationInfo().areActivitiesEnabled}

    func scene(_ phase: ScenePhase) {
        active = phase == .active
        if active {
            sent.removeAll(); activitySent.removeAll()
            processReview()
            WidgetLinks.shared.process()
            Task {
                await readAuthorization()
                refresh()
            }
        }
    }

    func update<T>(_ key: WritableKeyPath<CagePushPreferences, T>, _ value: T) {
        preferences[keyPath: key] = value
        if let data = try? JSONEncoder().encode(preferences) {UserDefaults.standard.set(data, forKey: Self.preferencesKey)}
        refresh()
    }

    func dismissIntro() {
        UserDefaults.standard.set(true, forKey: Self.introKey)
        intro = false
    }

    func setEnabled(_ enabled: Bool) async {
        if enabled, authorization == .notDetermined {
            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound])
            await readAuthorization()
        }
        update(\.enabled, enabled && permitted)
        if enabled, permitted {
            registerWithSystem()
        }
        dismissIntro()
    }

    func readAuthorization() async {
        authorization = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        if preferences.enabled, permitted {
            registerWithSystem()
        }
    }

    private func registerWithSystem() {
        #if !targetEnvironment(simulator)
        tokenFailed = false
        UIApplication.shared.registerForRemoteNotifications()
        #endif
    }

    func registered(_ data: Data) {
        guard !data.isEmpty, data.count <= 128 else {return}
        token = data.pushHex; tokenFailed = false
        refresh()
    }
    func registrationFailed() {
        tokenFailed = true
        refresh()
    }

    func refresh() {
        guard active, !AppLock.shared.locked else {return}
        #if targetEnvironment(simulator)
        guard !CagePushPreview.enabled else {return}
        #endif
        if refreshTask != nil {refreshAgain = true; return}
        refreshTask = Task {
            repeat {
                refreshAgain = false
                await sync()
            } while refreshAgain && active && !AppLock.shared.locked
            refreshTask = nil
        }
    }

    // CMConnection synchronizes its client pointer and the Go transport is concurrent-safe.
    private struct PairedConnection: @unchecked Sendable {let value: CMConnection}

    // None of these requests use the web view, its origin, or its cookies.
    private static func request<T: Decodable>(_ connection: CMConnection, _ operation: String,
                                               body: Data? = nil) async -> PushReply<T>? {
        let paired = PairedConnection(value: connection)
        let data: Data? = await withCheckedContinuation { continuation in
            queue.async {continuation.resume(returning: try? paired.value.push(operation, body: body))}
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let value = try container.decode(String.self)
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = iso.date(from: value) ?? ISO8601DateFormatter().date(from: value) {return date}
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid session date")
        }
        return data.flatMap {try? decoder.decode(PushReply<T>.self, from: $0)}
    }

    private func usable(_ device: ConnectedDevice, _ connection: CMConnection) -> Bool {
        active && !AppLock.shared.locked && model?.devices.contains(where: {$0.id == device.id && $0.connection === connection}) == true
            && device.host.flatMap {try? HostKeychain.read(host: $0)} != nil
    }

    private func sync() async {
        guard let model else {return}
        var catalogs: [String: [PushSummary]] = [:]
        var connections: [String: CMConnection] = [:]
        var inactiveRoutes = Set<String>()
        let connected = Set(model.devices.map(\.id))
        statuses = statuses.filter {connected.contains($0.key)}
        sent = sent.filter {connected.contains($0.key)}
        let wantActivities = preferences.enabled && preferences.activities && permitted && systemActivities
        if !wantActivities {await endAll()}
        for device in model.devices {
            guard let host = device.host, let connection = device.connection, connection.savedPair,
                  usable(device, connection) else {continue}
            let current: PushReply<PushHostStatus>? = await Self.request(connection, "status")
            guard usable(device, connection) else {continue}
            guard let current else {statuses[device.id] = .unreachable; continue}
            if [401, 403, 423, 404].contains(current.status) {
                statuses[device.id] = current.status == 404 ? .unsupported : .locked
                if let route = try? CagePushRoutes.load().first(where: {$0.host == host})?.route {inactiveRoutes.insert(route)}
                sent.removeValue(forKey: device.id)
                continue
            }
            guard let status = current.body else {statuses[device.id] = .unreachable; continue}
            guard status.configured else {
                statuses[device.id] = .unconfigured
                if let route = try? CagePushRoutes.load().first(where: {$0.host == host})?.route {inactiveRoutes.insert(route)}
                sent.removeValue(forKey: device.id)
                continue
            }
            if authorization == .notDetermined, !UserDefaults.standard.bool(forKey: Self.introKey) {intro = true}
            let wantsAlerts = preferences.enabled && permitted
            let attemptsRegistration = !wantsAlerts || token != nil
            var isRegistered = false
            if !wantsAlerts || statuses[device.id] != .registered {statuses[device.id] = .ready}
            // Create a route only when enabling. Disabling uses exactly its existing pairing route.
            let route = wantsAlerts && token != nil
                ? try? CagePushRoutes.ensure(for: host)
                : try? CagePushRoutes.load().first(where: {$0.host == host})?.route
            if let route, attemptsRegistration {
                let command = preferences.registration(route: route, token: token, permitted: permitted, systemActivities: systemActivities)
                let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
                if let body = try? encoder.encode(command) {
                    let digest = SHA256.hash(data: body)
                    if sent[device.id] != digest {
                        let result: PushReply<PushHostStatus>? = await Self.request(connection, "register", body: body)
                        guard usable(device, connection) else {continue}
                        if let status = result?.body, status.configured, status.registered == command.enabled {
                            // Store only the digest of the last sent body (APNs tokens stay in memory).
                            sent[device.id] = digest; isRegistered = command.enabled
                        } else {statuses[device.id] = result?.body?.configured == false ? .unconfigured : .unreachable}
                    } else {isRegistered = command.enabled}
                }
                if !wantsAlerts || !preferences.activities {inactiveRoutes.insert(route)}
                if isRegistered {
                    statuses[device.id] = .registered
                    if wantActivities, preferences.activities {
                        let summary: PushReply<PushSummary.List>? = await Self.request(connection, "sessions")
                        guard usable(device, connection) else {continue}
                        if let list = summary?.body, list.notice.map({$0.isEmpty}) ?? true {
                            catalogs[route] = list.sessions
                            connections[route] = connection
                        } else if [401, 403, 423].contains(summary?.status ?? 0) {
                            inactiveRoutes.insert(route)
                        }
                    }
                }
            }
            if tokenFailed && wantsAlerts && !isRegistered {statuses[device.id] = .unreachable}
        }
        guard active, !AppLock.shared.locked, wantActivities,
              preferences.enabled, preferences.activities, permitted, systemActivities else {return}
        await reconcile(catalogs: catalogs, connections: connections, inactiveRoutes: inactiveRoutes)
    }

    // MARK: Open review; this route cannot construct a submission.
    func open(_ url: URL) {
        guard let target = CagePushTarget(url: url) else {return}
        open(target)
    }
    private func open(_ target: CagePushTarget) {
        WidgetLinks.shared.beginReview()
        pendingReview = target
        processReview()
    }
    func processReview() {
        guard active, !AppLock.shared.locked, let target = pendingReview, let model else {return}
        pendingReview = nil
        #if targetEnvironment(simulator)
        if CagePushPreview.enabled && target.route == CagePushPreview.route && target.session == CagePushPreview.attributes.sessionID {
            reviewCount += 1
            WidgetLinks.shared.request(device: "preview-mac", session: "preview-approval", review: true)
            return
        }
        guard !CagePushPreview.enabled else {WidgetLinks.shared.endReview(); fallback = true; return}
        #endif
        guard let access = try? CagePushRoutes.saved(target.route) else {
            WidgetLinks.shared.endReview()
            fallback = true
            return
        }
        reviewCount += 1
        model.status = ""
        WidgetLinks.shared.request(device: access.host.relay + "|" + access.host.pin, session: target.session, review: true)
    }

    func shouldPresent(_ notification: UNNotification) -> Bool {
        let content = notification.request.content
        guard content.categoryIdentifier.hasPrefix("CAGE_") else {return true}
        guard let alert = CagePushAlert(category: content.categoryIdentifier, userInfo: content.userInfo) else {return false}
        #if targetEnvironment(simulator)
        if CagePushPreview.enabled, alert.target.route == CagePushPreview.route {return true}
        #endif
        guard preferences.enabled, (try? CagePushRoutes.saved(alert.target.route)) != nil else {return false}
        switch alert.category {
        case .waiting, .review: return preferences.waiting
        case .done: return preferences.done
        case .error: return preferences.error
        }
    }

    func respond(_ response: UNNotificationResponse) {
        guard [UNNotificationDefaultActionIdentifier, Self.review].contains(response.actionIdentifier),
              let alert = CagePushAlert(category: response.notification.request.content.categoryIdentifier,
                                        userInfo: response.notification.request.content.userInfo) else {return}
        open(alert.target)
    }
}

final class CagePushDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let review = UNNotificationAction(identifier: CagePushCenter.review, title: String(localized: "在 Cage 中查看"),
                                          options: [.foreground], icon: .init(systemImageName: "arrow.up.forward.app"))
        // Categories are static on iOS. Never show a decision action when the
        // app cannot guarantee that a notification still describes a pending request.
        center.setNotificationCategories(Set(CagePushAlert.Category.allCases.map { category in
            UNNotificationCategory(identifier: category.rawValue, actions: [review], intentIdentifiers: [], options: [])
        }))
        return true
    }
    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        CagePushCenter.shared.registered(deviceToken)
    }
    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        CagePushCenter.shared.registrationFailed()
    }
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        await CagePushCenter.shared.shouldPresent(notification) ? [.banner, .list, .sound] : []
    }
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        await CagePushCenter.shared.respond(response)
    }
}

private struct CagePushTargetKey: Hashable {
    let route: String
    let sessionID: String
    init(route: String, sessionID: String) {self.route = route; self.sessionID = sessionID}
    init(_ attributes: CageActivityAttributes) {self.init(route: attributes.route, sessionID: attributes.sessionID)}
}

private extension CagePushCenter {
    typealias Live = Activity<CageActivityAttributes>
    struct Candidate {
        let key: CagePushTargetKey
        let content: CageActivityAttributes.ContentState
        let updated: Date
    }

    var liveAllowed: Bool {active && !AppLock.shared.locked && preferences.enabled && preferences.activities && permitted && systemActivities}

    func content(_ summary: PushSummary) -> CageActivityAttributes.ContentState? {
        guard summary.visible, let state = summary.state, ["waiting", "running", "done", "error"].contains(state) else {return nil}
        return .init(state: state, since: (summary.state_since ?? summary.updated_at).timeIntervalSince1970)
    }

    func endAll() async {
        for activity in Live.activities {
            #if targetEnvironment(simulator)
            if CagePushPreview.isFixture(activity.attributes) {continue}
            #endif
            await finish(activity)
        }
    }

    func finish(_ activity: Live, final: CageActivityAttributes.ContentState? = nil) async {
        let key = CagePushTargetKey(activity.attributes)
        if let token = activityTokens.removeValue(forKey: activity.id) ?? activity.pushToken?.pushHex {
            removals[key] = token
        }
        tokenTasks.removeValue(forKey: activity.id)?.cancel()
        activitySent.removeValue(forKey: activity.id)
        if let final {
            await activity.end(.init(state: final, staleDate: nil), dismissalPolicy: .after(Date().addingTimeInterval(15 * 60)))
        } else {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }

    func observe(_ activity: Live) {
        guard tokenTasks[activity.id] == nil else {return}
        if let token = activity.pushToken {activityTokens[activity.id] = token.pushHex}
        tokenTasks[activity.id] = Task { [weak self] in
            for await data in activity.pushTokenUpdates {
                guard !Task.isCancelled, let self, !data.isEmpty, data.count <= 128 else {return}
                self.activityTokens[activity.id] = data.pushHex
                self.refresh()
            }
        }
    }

    func reconcile(catalogs: [String: [PushSummary]], connections: [String: CMConnection], inactiveRoutes: Set<String>) async {
        let now = Date()
        retired = retired.filter {now.timeIntervalSince($0.value) < 8 * 3600}
        let existing = Live.activities.filter {$0.activityState == .active || $0.activityState == .stale}
        let existingIDs = Set(existing.map(\.id))
        for id in Array(tokenTasks.keys) where !existingIDs.contains(id) {
            tokenTasks.removeValue(forKey: id)?.cancel()
            activityTokens.removeValue(forKey: id)
            activitySent.removeValue(forKey: id)
        }
        var byKey: [CagePushTargetKey: Live] = [:]
        var candidates: [CagePushTargetKey: Candidate] = [:]
        for (route, entries) in catalogs {
            for summary in entries where CagePushTarget.isUUID(summary.id) {
                guard let state = content(summary) else {continue}
                let key = CagePushTargetKey(route: route, sessionID: summary.id)
                candidates[key] = .init(key: key, content: state, updated: summary.updated_at)
            }
        }
        for activity in existing {
            guard liveAllowed else {return}
            #if targetEnvironment(simulator)
            if CagePushPreview.isFixture(activity.attributes) {continue}
            #endif
            let key = CagePushTargetKey(activity.attributes)
            if inactiveRoutes.contains(key.route) || (try? CagePushRoutes.saved(key.route)) == nil || byKey[key] != nil {
                await finish(activity)
                continue
            }
            let current = activity.content.state
            if let candidate = candidates[key] {
                if ["done", "error"].contains(candidate.content.state) {
                    retired[key] = now
                    await finish(activity, final: candidate.content)
                    continue
                }
            } else if catalogs[key.route] != nil {
                // A successful new catalog missing the session means it is no longer a candidate.
                await finish(activity)
                continue
            } else if ["running", "waiting"].contains(current.state) {
                // A temporarily offline authorized host can still update via APNs.
                candidates[key] = .init(key: key, content: current, updated: Date(timeIntervalSince1970: current.since))
            }
            byKey[key] = activity
        }
        let desired = candidates.values.filter {candidate in
            guard ["running", "waiting"].contains(candidate.content.state) else {return false}
            return retired[candidate.key].map {candidate.updated >= $0} ?? true
        }.sorted {lhs, rhs in
            if lhs.updated != rhs.updated {return lhs.updated > rhs.updated}
            if lhs.key.route != rhs.key.route {return lhs.key.route < rhs.key.route}
            return lhs.key.sessionID < rhs.key.sessionID
        }.prefix(3)
        let keys = Set(desired.map(\.key))
        for (key, activity) in byKey where !keys.contains(key) {await finish(activity)}
        for (key, token) in removals {
            guard liveAllowed else {return}
            if !keys.contains(key), let connection = connections[key.route] {
                let body = try? JSONEncoder().encode(PushActivityRegistration(session_id: key.sessionID, token: token, enabled: false))
                let reply: PushReply<PushHostStatus>? = await Self.request(connection, "activity", body: body)
                if let reply, [200, 204, 404, 410].contains(reply.status) {removals.removeValue(forKey: key)}
            } else if inactiveRoutes.contains(key.route) || (try? CagePushRoutes.saved(key.route)) == nil {
                removals.removeValue(forKey: key)
            }
        }
        for candidate in desired {
            guard liveAllowed else {return}
            let key = candidate.key
            let connection = connections[key.route]
            let state = ActivityContent(state: candidate.content, staleDate: Date().addingTimeInterval(120))
            let activity: Live
            if let old = byKey[key] {
                activity = old
                if connection != nil && (old.content.state != candidate.content || (old.content.staleDate?.timeIntervalSinceNow ?? 0) < 60) {
                    await old.update(state)
                }
            } else {
                guard connection != nil, let started = try? Live.request(
                    attributes: .init(route: key.route, sessionID: key.sessionID), content: state, pushType: .token) else {continue}
                activity = started
            }
            guard liveAllowed else {await finish(activity); return}
            observe(activity)
            if let connection, let token = activityTokens[activity.id], activitySent[activity.id] != token {
                let body = try? JSONEncoder().encode(PushActivityRegistration(session_id: key.sessionID, token: token, enabled: true))
                let reply: PushReply<PushHostStatus>? = await Self.request(connection, "activity", body: body)
                if reply?.body?.registered == true {
                    activitySent[activity.id] = token
                    removals.removeValue(forKey: key)
                }
            }
        }
    }
}
