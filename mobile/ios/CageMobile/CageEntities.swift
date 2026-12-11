// App Intents entities backed by the App Group snapshot.json; shared by the app (Shortcuts) and CageWidgets
// (widget configuration).
import AppIntents
import Foundation

struct ComputerEntity: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation = "电脑"
    static var defaultQuery = ComputerQuery()
    var id: String
    var name: String
    var displayRepresentation: DisplayRepresentation {DisplayRepresentation(title: "\(name)")}

    init(id: String, name: String) {self.id = id; self.name = name}
    init(_ device: ShareSnapshot.Device) {self.init(id: device.id, name: device.name)}
}

struct ComputerQuery: EntityStringQuery {
    private var devices: [ShareSnapshot.Device] {ShareStore.readSnapshot()?.devices ?? []}
    func entities(for identifiers: [ComputerEntity.ID]) async throws -> [ComputerEntity] {
        let devices = devices
        return identifiers.compactMap {id in devices.first {$0.id == id}.map(ComputerEntity.init)}
    }
    func entities(matching string: String) async throws -> [ComputerEntity] {
        devices.filter {$0.name.localizedCaseInsensitiveContains(string)}.map(ComputerEntity.init)
    }
    func suggestedEntities() async throws -> [ComputerEntity] {devices.map(ComputerEntity.init)}
}

struct SessionEntity: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation = "会话"
    static var defaultQuery = SessionQuery()
    /// "<session id>|<device id>" (session IDs never contain "|"; device IDs may).
    var id: String
    var title: String
    var subtitle: String
    var device: String {String(id.split(separator: "|", maxSplits: 1).last ?? "")}
    var session: String {String(id.split(separator: "|", maxSplits: 1).first ?? "")}
    var displayRepresentation: DisplayRepresentation {DisplayRepresentation(title: "\(title)", subtitle: "\(subtitle)")}

    init(_ session: ShareSnapshot.Session, on device: ShareSnapshot.Device) {
        id = session.id + "|" + device.id
        title = session.title.isEmpty ? String(localized: "新建会话") : session.title
        subtitle = device.name + " · " + WidgetText.status(session.status)
    }
}

struct SessionQuery: EntityStringQuery {
    /// Waiting and running sessions first, then the most recent.
    private var all: [SessionEntity] {
        let devices = ShareStore.readSnapshot()?.devices ?? []
        let rank = ["waiting": 0, "running": 1]
        return devices.flatMap {device in device.sessions.map {(device, $0)}}
            .sorted {a, b in
                let ra = rank[a.1.status] ?? 2, rb = rank[b.1.status] ?? 2
                return ra != rb ? ra < rb : a.1.updated > b.1.updated
            }
            .map {SessionEntity($0.1, on: $0.0)}
    }
    func entities(for identifiers: [SessionEntity.ID]) async throws -> [SessionEntity] {
        let all = all
        return identifiers.compactMap {id in all.first {$0.id == id}}
    }
    func entities(matching string: String) async throws -> [SessionEntity] {
        all.filter {$0.title.localizedCaseInsensitiveContains(string) || $0.subtitle.localizedCaseInsensitiveContains(string)}
    }
    func suggestedEntities() async throws -> [SessionEntity] {Array(all.prefix(60))}
}
