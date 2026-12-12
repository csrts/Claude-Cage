import Foundation

struct CagePushTarget: Equatable {
    let route: String
    let session: String

    init?(route: String?, session: String?) {
        guard let route, let session, Self.isUUID(route, v4: true), Self.isUUID(session) else {return nil}
        self.route = route; self.session = session
    }

    static func isUUID(_ value: String, v4: Bool = false) -> Bool {
        let bytes = Array(value.utf8)
        guard bytes.count == 36, let uuid = UUID(uuidString: value), uuid.uuidString.lowercased() == value else {return false}
        return !v4 || (bytes[14] == 52 && [56, 57, 97, 98].contains(bytes[19]))
    }

    var reviewURL: URL? {
        var parts = URLComponents()
        parts.scheme = "cagemobile"; parts.host = "review"
        parts.queryItems = [.init(name: "route", value: route), .init(name: "session", value: session)]
        return parts.url
    }

    init?(url: URL) {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == "cagemobile", parts.host == "review", parts.path.isEmpty,
              parts.user == nil, parts.password == nil, parts.port == nil, parts.fragment == nil,
              let items = parts.queryItems, items.count == 2 else {return nil}
        self.init(route: items.first {$0.name == "route"}?.value, session: items.first {$0.name == "session"}?.value)
    }
}

struct CagePushAlert {
    enum Category: String, CaseIterable {
        case waiting = "CAGE_WAITING", review = "CAGE_WAITING_REVIEW", done = "CAGE_DONE", error = "CAGE_ERROR"
    }
    let target: CagePushTarget
    let category: Category

    init?(category: String, userInfo: [AnyHashable: Any]) {
        guard let category = Category(rawValue: category),
              let target = CagePushTarget(route: userInfo["route"] as? String, session: userInfo["session_id"] as? String) else {return nil}
        self.category = category; self.target = target
    }
}

struct CagePushPreferences: Codable, Equatable {
    var enabled = false
    var waiting = true
    var done = true
    var error = true
    var activities = true
    var quiet = false
    var start = 22 * 60
    var end = 7 * 60

    struct Registration: Encodable {
        let enabled: Bool
        let token: String
        let route: String
        let waiting: Bool
        let done: Bool
        let error: Bool
        let activities: Bool
        let quiet_start: Int?
        let quiet_end: Int?
        let timezone: String?
    }

    func registration(route: String, token: String?, permitted: Bool, systemActivities: Bool) -> Registration {
        let enabled = enabled && permitted && token != nil
        let quiet = quiet && (0..<1440).contains(start) && (0..<1440).contains(end) && start != end
        return .init(enabled: enabled, token: enabled ? token ?? "" : "", route: route,
                     waiting: waiting, done: done, error: error, activities: enabled && activities && systemActivities,
                     quiet_start: quiet ? start : nil, quiet_end: quiet ? end : nil,
                     timezone: quiet ? TimeZone.current.identifier : nil)
    }
}
