import Foundation

/// Owns only the external-open copies created by this app run. Viewer caches
/// and other runs' directories have independent lifetimes.
@MainActor
final class ExternalFileWorkspace {
    struct OpenCopy {
        let reference: FileReference
        let localURL: URL
        let openedAt: Date
        let baselineModified: Date
        let baselineSize: Int64
    }

    let rootDirectory: URL
    private(set) var openCopies: [OpenCopy] = []
    private var loads: [FileReference: Task<URL, Error>] = [:]
    private var isClosed = false

    var hasActiveLoads: Bool { !loads.isEmpty }

    init(parentDirectory: URL = FileManager.default.temporaryDirectory
        .appendingPathComponent("DoubleFinder-Open", isDirectory: true)) {
        rootDirectory = parentDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    func existingCopy(for request: FileContentRequest, preservingEditsAt paths: Set<String> = []) -> URL? {
        // Earlier windows can still be edited after a newer copy was opened.
        openCopies.reversed().first {
            $0.reference == request.reference && paths.contains($0.localURL.path)
                && FileManager.default.fileExists(atPath: $0.localURL.path)
        }?.localURL
    }

    func materialize(_ request: FileContentRequest, using fs: VirtualFS,
                     preservingEditsAt paths: Set<String> = []) async throws -> URL {
        try Task.checkCancellation()
        guard !isClosed else { throw CancellationError() }
        if let url = existingCopy(for: request, preservingEditsAt: paths) { return url }
        if let load = loads[request.reference] {
            let url = try await load.value
            try Task.checkCancellation()
            return url
        }
        let directory = rootDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let load = Task {
            try await FileContentService(rootDirectory: directory).materialize(request, using: fs, mode: .temporary)
        }
        loads[request.reference] = load
        defer { loads.removeValue(forKey: request.reference) }
        do {
            let url = try await withTaskCancellationHandler {
                try await load.value
            } onCancel: { load.cancel() }
            try Task.checkCancellation()
            let version = try await Task.detached(priority: .userInitiated) {
                let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
                guard let modified = attrs[.modificationDate] as? Date,
                      let size = (attrs[.size] as? NSNumber)?.int64Value else { throw CocoaError(.fileReadUnknown) }
                return (modified, size)
            }.value
            try Task.checkCancellation()
            openCopies.append(OpenCopy(reference: request.reference, localURL: url, openedAt: Date(),
                                       baselineModified: version.0, baselineSize: version.1))
            return url
        } catch {
            await Task.detached { try? FileManager.default.removeItem(at: directory) }.value
            throw error
        }
    }

    /// Finish one explicitly owned document. Other copies, including earlier
    /// windows of the same remote file, keep their independent edit sessions.
    func finishEditing(localURL: URL, watcher: RemoteEditWatcher,
                       decide: (RemoteEditSession) async -> RemoteEditWatcher.Decision,
                       onError: (Error) -> Void) async -> Bool {
        guard !isClosed, !hasActiveLoads, let copy = openCopies.first(where: { $0.localURL == localURL }) else {
            onError(CocoaError(.fileWriteNoPermission))
            return false
        }
        do {
            if !watcher.sessions.contains(where: { $0.tempPath == localURL.path }) {
                // Read-only archive entries have no upload session. Still
                // compare their saved copy and require an explicit discard.
                let attrs = try await Task.detached {
                    try FileManager.default.attributesOfItem(atPath: localURL.path)
                }.value
                guard let modified = attrs[.modificationDate] as? Date,
                      let size = (attrs[.size] as? NSNumber)?.int64Value else { throw CocoaError(.fileReadUnknown) }
                if RemoteEditWriteBack.hasChanged(baselineModified: copy.baselineModified, baselineSize: copy.baselineSize,
                                                  currentModified: modified, currentSize: size) {
                    let session = RemoteEditSession(tempPath: localURL.path, remotePath: copy.reference.path,
                                                    serverLabel: "", baselineModified: copy.baselineModified,
                                                    baselineSize: copy.baselineSize,
                                                    upload: { _, _ in throw CocoaError(.fileWriteNoPermission) }, supportsUpload: false)
                    switch await decide(session) {
                    case .discard: break
                    case .cancel: return false
                    case .upload: throw CocoaError(.fileWriteNoPermission)
                    }
                }
            }
            repeat {
                try Task.checkCancellation()
                guard await watcher.resolveChanges(tempPaths: [localURL.path], decide: decide, onError: onError) else { return false }
            } while watcher.pendingChanges().contains(where: { $0.tempPath == localURL.path })
            try Task.checkCancellation()
            let root = rootDirectory
            let cancellation = ContentPublicationCancellation()
            try await withTaskCancellationHandler {
                try await Task.detached(priority: .userInitiated) {
                    try cancellation.check()
                    let fm = FileManager.default
                    let ownedRoot = root.resolvingSymlinksInPath().path + "/"
                    guard localURL.resolvingSymlinksInPath().path.hasPrefix(ownedRoot) else {
                        throw CocoaError(.fileWriteNoPermission)
                    }
                    do {
                        let attributes = try fm.attributesOfItem(atPath: localURL.path)
                        guard attributes[.type] as? FileAttributeType != .typeDirectory else {
                            throw CocoaError(.fileWriteNoPermission)
                        }
                        // Unlink just the document. Recursive cleanup could
                        // partially delete it and then fail on editor sidecars.
                        try fm.removeItem(at: localURL)
                    } catch let error as NSError where error.domain == NSCocoaErrorDomain
                        && [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code) {
                        // An already missing document can also be finished.
                    }
                }.value
            } onCancel: { cancellation.cancel() }
            openCopies.removeAll { $0.localURL == localURL }
            watcher.forget(tempPath: localURL.path)
            return true
        } catch {
            onError(error)
            return false
        }
    }

    /// The caller resolves edits and waits for loads before committing to exit.
    func cleanup() async throws {
        guard !hasActiveLoads else { throw CocoaError(.fileWriteFileExists) }
        isClosed = true
        let root = rootDirectory
        // Cleanup is the committed exit phase, not a transaction: removeItem
        // can partially succeed before throwing. Never reopen this workspace.
        try await Task.detached(priority: .utility) {
            if FileManager.default.fileExists(atPath: root.path) {
                try FileManager.default.removeItem(at: root)
            }
        }.value
        openCopies.removeAll()
    }
}
