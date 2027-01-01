import Foundation

enum OperationType {
    case copy, move, delete

    var displayName: String {
        switch self {
        case .copy: return "Copying"
        case .move: return "Moving"
        case .delete: return "Deleting"
        }
    }


}

/// How to handle a destination that already exists during copy/move.
enum ConflictPolicy {
    case overwrite   // replace the existing item
    case skip        // leave the existing item, don't copy/move this source
}

/// Thread-safe-enough holder so an in-flight external process (e.g. scp) can be
/// terminated when the user cancels. `@unchecked Sendable` so a worker thread
/// (e.g. the pack task handing out its 7z process) can set `process`.
final class ProcessBox: @unchecked Sendable {
    var process: Process?
}

@MainActor
class FileOperation: ObservableObject {
    @Published var progress: Double = 0
    @Published var currentFile: String = ""
    @Published var isComplete: Bool = false
    @Published var error: Error?
    @Published var isCancelled: Bool = false
    /// Items that failed (path + error). A single failure no longer aborts the
    /// rest of the batch; these are reported together once the operation ends.
    @Published var failures: [(path: String, error: Error)] = []
    @Published var completedUnits: Int = 0
    var totalUnits: Int = 0
    var concurrency: Int = 6

    // Monotonic total bytes transferred, fed by each Unit's `report` reporter.
    // MUST be `nonisolated`: the reporter is invoked off the main actor (inside the
    // multipart TaskGroup / the download byte loop), so a MainActor-isolated method
    // would be a concurrency violation. The NSLock makes off-actor access safe;
    // ProgressSheet (MainActor) reads `transferredBytes` each timer tick.
    private let bytesLock = NSLock()
    nonisolated(unsafe) private var _transferredBytes: Int64 = 0
    nonisolated var transferredBytes: Int64 { bytesLock.lock(); defer { bytesLock.unlock() }; return _transferredBytes }
    nonisolated func reportBytes(_ delta: Int64) { bytesLock.lock(); _transferredBytes += delta; bytesLock.unlock() }

    // Off-actor readable cancel flag, for long-running synchronous backends
    // (e.g. the libarchive pack loop) that can't observe the @MainActor
    // `isCancelled` from their worker thread.
    nonisolated(unsafe) private var _cancelRequested = false
    nonisolated var cancelRequested: Bool { bytesLock.lock(); defer { bytesLock.unlock() }; return _cancelRequested }

    /// One file-level unit of a concurrent transfer (e.g. one S3 getObject/putObject).
    /// `bytes` is the file's size when known (0 if unknown) — used to size the bar and
    /// show a transfer speed. `body` receives a `report` reporter it calls with byte
    /// deltas as data moves (streaming S3) or once with the file size (local/SFTP).
    struct Unit {
        let label: String
        let bytes: Int64
        // `report` is `@escaping` because streaming transfers (S3 multipart/download)
        // hold it across `await`s and hand it to `URLSession`/`TaskGroup`.
        let body: (_ report: @escaping @Sendable (Int64) -> Void) async throws -> Void
        init(label: String, bytes: Int64 = 0,
             body: @escaping (_ report: @escaping @Sendable (Int64) -> Void) async throws -> Void) {
            self.label = label; self.bytes = bytes; self.body = body
        }
    }
    /// When set, `start()` runs these units with bounded concurrency instead of
    /// the serial sourcePaths loop.
    var transferUnits: [Unit]?

    /// When set, `start()` shows the (indeterminate) sheet immediately, then runs
    /// this to build the units — so a slow expansion (e.g. S3 listAllKeys over a
    /// big tree) doesn't delay the progress sheet from appearing.
    var transferUnitsProvider: (() async -> [Unit])?

    let type: OperationType
    let sourcePaths: [String]
    let destinationPath: String?
    let conflictPolicy: ConflictPolicy
    let fs: LocalFS

    /// Optional title shown in the progress sheet (e.g. "Downloading").
    var customTitle: String?
    /// When true the progress bar animates indeterminately (e.g. scp transfers
    /// where per-byte progress isn't available).
    var indeterminate: Bool = false
    /// When set, each source path is processed by this closure instead of the
    /// built-in local copy/move/delete (used for SFTP transfers).
    var perItemOperation: ((String) async throws -> Void)?

    /// Total bytes to transfer; when > 0 with `bytesTransferred` the progress
    /// sheet shows a byte-accurate bar plus transfer speed.
    var totalBytes: Int64 = 0
    /// Returns bytes transferred so far. Local copy reads the locked byte counter;
    /// UI consumers call this synchronously, so providers must avoid blocking I/O.
    var bytesTransferred: (() -> Int64)?

    /// Optional one-time asynchronous sizing. Runs after the progress UI opens,
    /// before copying; synchronous filesystem work must be detached by the caller.
    var prepareByteProgress: (() async -> Void)?

    /// When true, `runOperation`'s generic failure alert is suppressed. Set by
    /// coordinators (e.g. `runExtractOperation`) that handle `op.failures` themselves
    /// (e.g. via a password-retry prompt) to avoid showing both a generic error alert
    /// AND the custom recovery UI.
    var suppressFailureReport: Bool = false

    /// A privileged cp to one directory cannot reproduce a merge or rename.
    var allowsAdministratorRetry = true

    var title: String { customTitle ?? type.displayName }

    /// Synchronous on-disk size of a file or directory (recursive). Nonisolated:
    /// pure filesystem math, called from detached sizing tasks.
    nonisolated static func sizeOnDisk(_ path: String, excluding: ((String) -> Bool)? = nil) -> Int64 {
        if excluding?((path as NSString).lastPathComponent) == true { return 0 }
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            return ((try? fm.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.int64Value ?? 0
        }
        var total: Int64 = 0
        if let en = fm.enumerator(at: URL(fileURLWithPath: path), includingPropertiesForKeys: [.fileSizeKey]) {
            while let f = en.nextObject() as? URL {
                if excluding?(f.lastPathComponent) == true {
                    if f.hasDirectoryPath { en.skipDescendants() }
                    continue
                }
                total += Int64((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            }
        }
        return total
    }

    /// Shared byte progress for the foreground sheet and background queue.
    nonisolated static func byteProgressFraction(bytes: Int64, total: Int64, isComplete: Bool) -> Double {
        guard total > 0 else { return 0 }
        // Data can finish before metadata and recursive directory cleanup.
        return max(0, min(isComplete ? 1 : 0.99, Double(bytes) / Double(total)))
    }

    /// Holds the currently running external process (scp) so cancel can kill it.
    let processBox = ProcessBox()

    private var task: Task<Void, Never>?

    init(type: OperationType, sources: [String], destination: String? = nil,
         conflictPolicy: ConflictPolicy = .overwrite) {
        self.type = type
        self.sourcePaths = sources
        self.destinationPath = destination
        self.conflictPolicy = conflictPolicy
        self.fs = LocalFS()
    }

    /// A phased transfer occupies one queue slot from scanning through cleanup.
    /// The child keeps the provider's own byte counters, concurrency and process.
    var phases: ((FileOperation) async throws -> Void)?
    private(set) var activePhase: FileOperation?

    func runPhase(_ child: FileOperation) async throws {
        try Task.checkCancellation()
        activePhase = child
        defer { activePhase = nil }
        await withCheckedContinuation { continuation in
            child.onComplete = { continuation.resume() }
            child.start()
        }
        child.onComplete = nil
        failures.append(contentsOf: child.failures)
        if let error = child.error { self.error = error }
        if child.isCancelled || isCancelled { throw CancellationError() }
        try Task.checkCancellation()
    }

    func start() {
        if let phases {
            indeterminate = true
            task = Task { @MainActor in
                do {
                    try Task.checkCancellation()
                    try await phases(self)
                } catch is CancellationError {
                    isCancelled = true
                } catch {
                    self.error = error
                    let path = (error as NSError).userInfo[NSFilePathErrorKey] as? String
                    failures.append((path ?? destinationPath ?? currentFile, error))
                }
                self.phases = nil
                progress = 1
                isComplete = true
                onComplete?()
            }
            return
        }
        if let provider = transferUnitsProvider {
            // Sheet shows now (indeterminate "Preparing…"); expand units behind it.
            indeterminate = true
            task = Task { @MainActor in
                let units = await provider()
                self.transferUnits = units
                self.totalUnits = units.count
                if self.totalBytes == 0 { self.totalBytes = units.reduce(0) { $0 + $1.bytes } }
                self.indeterminate = false
                await self.runConcurrently(units)
                self.progress = 1.0
                self.isComplete = true
                self.onComplete?()
            }
            return
        }
        if let units = transferUnits {
            totalUnits = units.count
            if totalBytes == 0 { totalBytes = units.reduce(0) { $0 + $1.bytes } }
            task = Task { @MainActor in
                await runConcurrently(units)
                progress = 1.0
                isComplete = true
                onComplete?()
            }
            return
        }
        task = Task { @MainActor in
            await prepareByteProgress?()
            let total = Double(sourcePaths.count)
            for (index, path) in sourcePaths.enumerated() {
                guard !isCancelled else { break }
                let name = (path as NSString).lastPathComponent
                currentFile = name
                progress = Double(index) / total

                do {
                    if let perItem = perItemOperation {
                        try await perItem(path)
                        continue
                    }
                    switch type {
                    case .copy:
                        if let dest = destinationPath {
                            let target = Self.destinationURL(source: path, in: dest).path
                            let skipped = try await fs.copy(from: path, toFile: target, existing: conflictPolicy,
                                                            progress: { self.reportBytes($0) },
                                                            shouldCancel: { self.cancelRequested })
                            totalBytes = max(0, totalBytes - skipped)
                        }
                    case .move:
                        if let dest = destinationPath {
                            if conflictPolicy == .skip, Self.destinationExists(source: path, in: dest) {
                                continue
                            }
                            try await fs.move(from: path, to: dest)
                        }
                    case .delete:
                        try await fs.delete(path)
                    }
                } catch is CancellationError {
                    isCancelled = true
                    break
                } catch {
                    // One item failing must NOT abort the whole batch (e.g. a
                    // single locked/permission-denied file in a large delete).
                    // Record it and carry on; failures are reported at the end.
                    self.error = error
                    self.failures.append((path, error))
                    continue
                }
            }
            progress = 1.0
            isComplete = true
            onComplete?()
        }
    }

    /// Runs `units` with at most `concurrency` in flight. Updates currentFile /
    /// completedUnits / failures on the main actor; one failure never aborts the
    /// batch; honors `isCancelled`.
    @MainActor
    private func runConcurrently(_ units: [Unit]) async {
        var index = 0
        let limit = max(1, concurrency)

        @MainActor func scheduleNext(into group: inout TaskGroup<Void>) {
            guard !isCancelled, index < units.count else { return }
            let unit = units[index]
            index += 1
            currentFile = unit.label
            group.addTask { @MainActor in
                do { try await unit.body { delta in self.reportBytes(delta) } }
                catch {
                    self.error = error
                    self.failures.append((unit.label, error))
                }
                self.completedUnits += 1
                self.progress = self.totalUnits > 0
                    ? Double(self.completedUnits) / Double(self.totalUnits) : 1
            }
        }

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<limit { scheduleNext(into: &group) }
            while await group.next() != nil {
                if isCancelled { group.cancelAll(); break }
                scheduleNext(into: &group)
            }
        }
    }

    /// Called once the operation finishes (success, error, or cancel). Used by
    /// the transfer queue to chain the next job.
    var onComplete: (() -> Void)?

    func cancel() {
        isCancelled = true
        bytesLock.lock(); _cancelRequested = true; bytesLock.unlock()
        activePhase?.cancel()
        processBox.process?.terminate()
        task?.cancel()
    }

    /// The path a source would land at inside the destination directory.
    static func destinationURL(source: String, in destination: String) -> URL {
        URL(fileURLWithPath: destination)
            .appendingPathComponent((source as NSString).lastPathComponent)
    }

    static func destinationExists(source: String, in destination: String) -> Bool {
        // A dangling symlink is still an existing item for Skip Existing.
        var info = stat()
        return lstat(destinationURL(source: source, in: destination).path, &info) == 0
    }

    /// Sources whose transfer into `destDir` would target themselves — either the
    /// item's effective target path equals the item itself (copy/move onto
    /// itself; overwriting during a move would delete the source), or the
    /// item is a folder that contains `destDir`
    /// (folder into itself). `renameTo` is the single-item rename-on-transfer
    /// name: renaming within the source's own directory is legitimate and NOT
    /// blocked. Pure path logic; the caller must only apply it when source and
    /// destination share one namespace (both local / same SFTP host / same S3 store).
    nonisolated static func selfTransferSources(_ sources: [String], destDir: String,
                                                renameTo: String? = nil) -> [String] {
        func normalized(_ p: String) -> String {
            p.count > 1 && p.hasSuffix("/") ? String(p.dropLast()) : p
        }
        let dest = normalized(destDir)
        return sources.filter { source in
            let src = normalized(source)
            let targetName = renameTo ?? (src as NSString).lastPathComponent
            let target = dest == "/" ? "/" + targetName : dest + "/" + targetName
            if target == src { return true }
            return dest == src || dest.hasPrefix(src + "/")
        }
    }
}
