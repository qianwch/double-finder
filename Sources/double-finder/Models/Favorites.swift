import Foundation

/// A remote folder needs both its path and the connection used to reach it.
/// The connection carries the key file's path, never the key itself.
struct FavoriteItem: Equatable {
    var path: String
    let sftp: SFTPConnection?
    var name: String = ""    // custom display name; empty → folder name
    var group: String = ""   // empty → top level

    var reference: FileReference {
        let endpoint = sftp.map { RemoteSession.sftp($0).fileEndpointID } ?? .local
        return FileReference(endpointID: endpoint, path: path)
    }

    var displayName: String {
        if !name.isEmpty { return name }
        let leaf = (path as NSString).lastPathComponent
        return leaf.isEmpty ? path : leaf
    }

    var menuTitle: String {
        guard let sftp else { return displayName }
        return "\(displayName) — \(ServerConnection.sftp(sftp).subtitle)"
    }

    var displayPath: String {
        guard let sftp else { return path }
        return RemoteSession.sftp(sftp).id + path
    }

    var asDictionary: [String: String] {
        // Reuse the address book's flat encoding. Its name is independent
        // of the editable favorite name.
        var d: [String: String] = [:]
        if let sftp {
            d = ServerConnection.sftp(sftp).dict
            d["serverName"] = d.removeValue(forKey: "name")
        }
        d["path"] = path
        if !name.isEmpty { d["name"] = name }
        if !group.isEmpty { d["group"] = group }
        return d
    }

    init(path: String, name: String = "", group: String = "", sftp: SFTPConnection? = nil) {
        self.path = path
        self.sftp = sftp
        self.name = name
        self.group = group
    }

    init?(dictionary: [String: String]) {
        guard let path = dictionary["path"], !path.isEmpty else { return nil }
        var connection: SFTPConnection?
        if dictionary["kind"] != nil {
            var server = dictionary
            server["name"] = dictionary["serverName"]
            guard case .sftp(let saved)? = ServerConnection(dict: server) else { return nil }
            connection = saved
        }
        self.init(path: path, name: dictionary["name"] ?? "", group: dictionary["group"] ?? "",
                  sftp: connection)
    }
}

/// Persistent favorites, stored in UserDefaults under "FavoriteItems"
/// ([[String:String]] with path/name/group and optional SFTP fields). The legacy "Favorites" plain
/// path array migrates on first read.
enum Favorites {
    private static let itemsKey = "FavoriteItems"
    private static let legacyKey = "Favorites"

    static func items() -> [FavoriteItem] {
        let defaults = UserDefaults.standard
        if let raw = defaults.array(forKey: itemsKey) as? [[String: String]] {
            return raw.compactMap { FavoriteItem(dictionary: $0) }
        }
        // One-time migration from the plain path array.
        if let legacy = defaults.stringArray(forKey: legacyKey) {
            let migrated = legacy.map { FavoriteItem(path: $0) }
            setItems(migrated)
            defaults.removeObject(forKey: legacyKey)
            return migrated
        }
        return []
    }

    static func setItems(_ items: [FavoriteItem]) {
        UserDefaults.standard.set(items.map { $0.asDictionary }, forKey: itemsKey)
    }

    /// Paths only, in stored order.
    static func all() -> [String] { items().map(\.path) }

    static func contains(_ path: String, sftp: SFTPConnection? = nil) -> Bool {
        let reference = FavoriteItem(path: path, sftp: sftp).reference
        return items().contains { $0.reference == reference }
    }

    static func add(_ path: String, sftp: SFTPConnection? = nil) {
        let favorite = FavoriteItem(path: path, sftp: sftp)
        let reference = favorite.reference
        var list = items()
        guard !list.contains(where: { $0.reference == reference }) else { return }
        list.append(favorite)
        setItems(list)
    }

    static func remove(_ path: String, sftp: SFTPConnection? = nil) {
        let reference = FavoriteItem(path: path, sftp: sftp).reference
        setItems(items().filter { $0.reference != reference })
    }

    /// Splits into top-level entries and groups, groups ordered by first
    /// appearance and members keeping stored order.
    static func grouped() -> (top: [FavoriteItem], groups: [(name: String, items: [FavoriteItem])]) {
        var top: [FavoriteItem] = []
        var order: [String] = []
        var byGroup: [String: [FavoriteItem]] = [:]
        for item in items() {
            if item.group.isEmpty {
                top.append(item)
            } else {
                if byGroup[item.group] == nil { order.append(item.group) }
                byGroup[item.group, default: []].append(item)
            }
        }
        return (top, order.map { ($0, byGroup[$0] ?? []) })
    }
}
