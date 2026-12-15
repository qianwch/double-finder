import Foundation

enum TransferConflictMode: String, CaseIterable {
    case ask, overwrite, skip, newer, larger, smaller, rename

    static let defaultsKey = "TransferConflictMode"
    static func preferred(in defaults: UserDefaults = .standard) -> Self {
        defaults.string(forKey: defaultsKey).flatMap(Self.init(rawValue:)) ?? .ask
    }

    @MainActor var title: String {
        switch self {
        case .ask: return tr("Ask for each file")
        case .overwrite: return tr("Overwrite All")
        case .skip: return tr("Skip All")
        case .newer: return tr("Overwrite if source is newer")
        case .larger: return tr("Overwrite if source is larger")
        case .smaller: return tr("Overwrite if source is smaller")
        case .rename: return tr("Auto-rename incoming files")
        }
    }

    func choice(for conflict: TransferPlan.Conflict) -> TransferPlan.Choice? {
        if self == .skip { return .skip }
        guard conflict.canOverwrite else { return nil }
        switch self {
        case .ask: return nil
        case .overwrite: return .overwrite
        case .skip: return .skip
        case .newer: return conflict.source.modified > conflict.existing.modified ? .overwrite : .skip
        case .larger: return conflict.source.size > conflict.existing.size ? .overwrite : .skip
        case .smaller: return conflict.source.size < conflict.existing.size ? .overwrite : .skip
        case .rename: return .rename
        }
    }
}

/// Paths are fixed before filtering the selection. A single operation may write
/// to many directories, and each file may have its own collision-free name.
struct TransferPlan {
    let items: [FileItem]
    let destination: String
    private var names: [String: String] = [:]
    private var directories: [String: String] = [:]
    private var approvedReplacements: Set<String>?
    private var skipRemaining = false
    private(set) var mergedDirectories: [String] = []

    init(items: [FileItem], destination: String, renameTo: String? = nil) {
        self.items = items
        self.destination = destination
        if items.count == 1, let renameTo { names[items[0].path] = renameTo }
    }

    func directory(for path: String) -> String { directories[path] ?? destination }
    func rename(for path: String) -> String? { names[path] }
    var renameTo: String? { items.count == 1 ? names[items[0].path] : nil }
    var resolved: Bool { approvedReplacements != nil }
    var hasCustomDestinations: Bool { !names.isEmpty || !directories.isEmpty }

    func localPolicy(for path: String) -> ConflictPolicy? {
        guard let approvedReplacements else { return .overwrite }
        if approvedReplacements.contains(path) { return .overwrite }
        return skipRemaining ? .skip : nil
    }

    /// Never follow a link substituted for a merged directory during a prompt.
    func validateLocalParent(for path: String) async throws {
        guard let directory = directories[path] else { return }
        try Self.validateDirectory(directory, below: destination)
    }

    func validateDownloadTargets() async throws {
        for item in items {
            try Task.checkCancellation()
            let parent = directory(for: item.path)
            try Self.validateDirectory(parent, below: destination)
            let path = (parent as NSString).appendingPathComponent(rename(for: item.path) ?? item.name)
            if let target = try Self.localItem(path),
               Kind(target) != .file || localPolicy(for: item.path) != .overwrite {
                throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: path])
            }
        }
    }

    private static func validateDirectory(_ directory: String, below root: String) throws {
        var current = directory
        while current != root && current != "/" && !current.isEmpty {
            if let item = try localItem(current), Kind(item) != .directory {
                throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: current])
            }
            current = (current as NSString).deletingLastPathComponent
        }
    }

    enum Choice: Equatable {
        case overwrite, skip, overwriteAll, skipAll, cancel, rename
        case apply(TransferConflictMode)
    }

    struct Conflict {
        let source: FileItem
        let existing: FileItem
        let relativePath: String
        /// A flattened selection can contain two inputs for the same output.
        let existingIsSource: Bool
        var canOverwrite: Bool { Kind(source) == .file && Kind(existing) == .file }
    }

    private struct Entry {
        let item: FileItem
        let parent: String
        let name: String
        let existing: FileItem?
        var target: String { (parent as NSString).appendingPathComponent(name) }
    }

    private init(_ entries: ArraySlice<Entry>, destination: String, skipRemaining: Bool) {
        self.init(items: entries.map(\.item), destination: destination)
        self.skipRemaining = skipRemaining
        approvedReplacements = []
        for entry in entries {
            let path = entry.item.path
            if entry.name != entry.item.name { names[path] = entry.name }
            if entry.parent != destination { directories[path] = entry.parent }
            if entry.existing != nil { approvedReplacements?.insert(path) }
        }
    }

    /// Finish the entire scan before the first write. New trees use the native
    /// recursive transfer, except for copy-then-delete moves. Those need an exact
    /// list of copied leaves so a skipped or newly arrived file is never deleted.
    private func scan(from source: VirtualFS, to endpoint: TransferConflictDestination,
                      preserveHierarchy: Bool, expandNewFolders: Bool) async throws -> Scan {
        let base = preserveHierarchy ? LocalFS.commonAncestor(of: items.map(\.path)) : nil
        var pending = [(items, destination, renameTo, false)]
        var scan = Scan()
        while let (siblings, directory, rename, newFolder) = pending.popLast() {
            try Task.checkCancellation()
            var remote: [String: FileItem] = [:]
            if case .remote(let fs) = endpoint, !newFolder {
                for file in try await fs.listDirectory(directory) {
                    if remote[file.name] == nil { remote[file.name] = file }
                    scan.reserved.insert((directory as NSString).appendingPathComponent(file.name))
                }
            }
            for item in siblings {
                try Task.checkCancellation()
                let name = rename ?? item.name
                try FileContentTransfer.validateLeaf(name)
                var parent = directory
                if directory == destination, let base, case .local = endpoint {
                    let relative = LocalFS.relativePath(item.path, base: base)
                    for component in (relative as NSString).deletingLastPathComponent.split(separator: "/") {
                        try FileContentTransfer.validateLeaf(String(component))
                        parent = (parent as NSString).appendingPathComponent(String(component))
                    }
                    try Self.validateDirectory(parent, below: destination)
                }
                let target = (parent as NSString).appendingPathComponent(name)
                let existing: FileItem?
                switch endpoint {
                case .local: existing = try Self.localItem(target)
                case .remote: existing = remote[name]
                }
                if case .local = endpoint, (source is LocalFS || source is SearchResultsFS),
                   Kind(item) == .directory, directory == destination {
                    // Also reject paths reached through a symlink or a ".." component.
                    let from = URL(fileURLWithPath: item.path).resolvingSymlinksInPath().path
                    let to = URL(fileURLWithPath: target).resolvingSymlinksInPath().path
                    if from == to || to.hasPrefix(from + "/") {
                        throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: target])
                    }
                }
                scan.reserved.insert(target)
                if Kind(item) == .directory,
                   existing.map(Kind.init) == .directory || (expandNewFolders && existing == nil) {
                    scan.merged.append(item.path)
                    if existing == nil { scan.create.append(target) }
                    let children = try await source.listDirectory(item.path).filter { $0.name != ".." }
                    if !children.isEmpty { pending.append((children, target, nil, existing == nil)) }
                    continue
                }
                let entry = Entry(item: item, parent: parent, name: name, existing: existing)
                if let index = scan.first[target] {
                    scan.duplicates[index, default: []].append(entry)
                } else {
                    scan.first[target] = scan.entries.count
                    scan.entries.append(entry)
                }
            }
        }
        return scan
    }

    private struct Scan {
        var entries: [Entry] = []
        var first: [String: Int] = [:]
        var duplicates: [Int: [Entry]] = [:]
        var reserved = Set<String>()
        var merged: [String] = []
        var create: [String] = []

        mutating func renamed(_ entry: Entry, to endpoint: TransferConflictDestination) throws -> Entry {
            let ext = (entry.name as NSString).pathExtension
            let stem = (entry.name as NSString).deletingPathExtension
            var index = 2
            while true {
                try Task.checkCancellation()
                let name = "\(stem) (\(index))" + (ext.isEmpty ? "" : "." + ext)
                let path = (entry.parent as NSString).appendingPathComponent(name)
                index += 1
                guard reserved.insert(path).inserted else { continue }
                if case .local = endpoint, try localItem(path) != nil { continue }
                return Entry(item: entry.item, parent: entry.parent, name: name, existing: nil)
            }
        }
    }

    /// With a consumer, send the uncontested batch first, then each manual
    /// decision before the next question. Automatic decisions stay batched.
    /// The return value records exactly which sources were accepted for F6.
    func resolvingCopies(from source: VirtualFS, to endpoint: TransferConflictDestination,
                         preserveHierarchy: Bool = false, expandNewFolders: Bool = false,
                         mode: TransferConflictMode = .ask,
                         transfer: (@MainActor (TransferPlan) async throws -> Void)? = nil,
                         ask: @MainActor (Conflict) async -> Choice) async throws -> TransferPlan {
        var scan = try await scan(from: source, to: endpoint, preserveHierarchy: preserveHierarchy,
                                  expandNewFolders: expandNewFolders)
        try Task.checkCancellation()
        for target in scan.create {
            try Task.checkCancellation()
            switch endpoint {
            case .local:
                try Self.validateDirectory(target, below: destination)
                try await LocalFS().createDirectory(target)
            case .remote(let fs): try await fs.createDirectory(target)
            }
        }
        var accepted: [Entry] = []
        var deferred: [Int] = []
        for (index, entry) in scan.entries.enumerated() {
            if entry.existing == nil && scan.duplicates[index] == nil { accepted.append(entry) }
            else { deferred.append(index) }
        }
        var policy = mode
        var sent = 0
        func flush() async throws {
            try Task.checkCancellation()
            guard let transfer, sent < accepted.count else { return }
            let plan = TransferPlan(accepted[sent...], destination: destination, skipRemaining: false)
            try await transfer(plan)
            try Task.checkCancellation()
            sent = accepted.count
        }
        try await flush()
        for index in deferred {
            try Task.checkCancellation()
            let first = scan.entries[index]
            var winner: Entry?
            for candidate in [first] + (scan.duplicates[index] ?? []) {
                // A queue delay or a long first batch can make the panel's
                // original size and date stale. Refresh before applying rules.
                var item = candidate.item
                if source is LocalFS, Kind(item) == .file {
                    guard var current = try Self.localItem(item.path), Kind(current) == .file else {
                        throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: item.path])
                    }
                    current.depth = item.depth
                    current.name = item.name
                    item = current
                }
                var target = candidate.existing
                if case .local = endpoint {
                    try Self.validateDirectory(candidate.parent, below: destination)
                    target = try Self.localItem(candidate.target)
                }
                let entry = Entry(item: item, parent: candidate.parent, name: candidate.name, existing: target)
                guard let existing = winner?.item ?? entry.existing else { winner = entry; continue }
                let conflict = Conflict(source: entry.item, existing: existing,
                                        relativePath: LocalFS.relativePath(entry.target, base: destination),
                                        existingIsSource: winner != nil)
                var decision = policy.choice(for: conflict)
                if decision == nil {
                    try await flush()
                    decision = await ask(conflict)
                    try Task.checkCancellation()
                }
                switch decision {
                case .cancel, nil: throw CancellationError()
                case .skipAll: policy = .skip
                case .overwriteAll: policy = .overwrite
                case .apply(let mode): policy = mode
                default: break
                }
                if case .apply = decision { decision = policy.choice(for: conflict) }
                guard conflict.canOverwrite else { continue }
                if decision == .overwrite || decision == .overwriteAll { winner = entry }
                if decision == .rename { accepted.append(try scan.renamed(entry, to: endpoint)) }
            }
            if let winner { accepted.append(winner) }
        }
        try await flush()
        var result = TransferPlan(accepted[...], destination: destination, skipRemaining: policy == .skip)
        result.mergedDirectories = scan.merged
        return result
    }

    private enum Kind {
        case directory, file, link
        init(_ item: FileItem) {
            self = item.isSymlink ? .link : (item.isDirectory ? .directory : .file)
        }
    }

    /// lstat honors volume case sensitivity and sees dangling links.
    private static func localItem(_ path: String) throws -> FileItem? {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: path])
        }
        let name = (path as NSString).lastPathComponent
        let kind = info.st_mode & S_IFMT
        let time = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9
        return FileItem(id: UUID(), name: name, path: path, isDirectory: kind == S_IFDIR,
                        isArchive: false, size: info.st_size, modified: Date(timeIntervalSince1970: time),
                        isHidden: name.hasPrefix("."), isSymlink: kind != S_IFDIR && kind != S_IFREG,
                        permissions: "")
    }
}
