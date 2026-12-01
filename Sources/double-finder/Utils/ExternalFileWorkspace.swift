import Foundation

/// Owns only the external-open copies created by this app run. Viewer caches
/// and other runs' directories have independent lifetimes.
@MainActor
final class ExternalFileWorkspace {
    let rootDirectory: URL
    private var copies: [FileReference: [URL]] = [:]
    private var loads: [FileReference: Task<URL, Error>] = [:]
    private var isClosed = false

    var hasActiveLoads: Bool { !loads.isEmpty }

    init(parentDirectory: URL = FileManager.default.temporaryDirectory
        .appendingPathComponent("DoubleFinder-Open", isDirectory: true)) {
        rootDirectory = parentDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    func existingCopy(for request: FileContentRequest, preservingEditsAt paths: Set<String> = []) -> URL? {
        // Earlier windows can still be edited after a newer copy was opened.
        copies[request.reference]?.reversed().first {
            paths.contains($0.path) && FileManager.default.fileExists(atPath: $0.path)
        }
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
            copies[request.reference, default: []].append(url)
            return url
        } catch {
            await Task.detached { try? FileManager.default.removeItem(at: directory) }.value
            throw error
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
        copies.removeAll()
    }
}
