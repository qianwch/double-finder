import Foundation

// MARK: - Protocol

/// A strategy object that builds a `FileOperation` for a given set of source
/// items and a destination path.  Each provider encapsulates the logic for one
/// backend (local copy, local move, SFTP, S3, …).
///
/// Providers receive already-filtered items (conflict resolution is the caller's
/// responsibility) and simply configure the `FileOperation`.
protocol TransferProvider {
    /// Human-readable verb for the operation (e.g. "Copy", "Move", "Upload").
    @MainActor var verb: String { get }

    /// One operation for every destination directory in the resolved plan.
    @MainActor
    func makeOperation(_ plan: TransferPlan) -> FileOperation
}

extension TransferProvider {
    @MainActor
    func makeOperation(items: [FileItem], destPath: String, renameTo: String? = nil) -> FileOperation {
        makeOperation(TransferPlan(items: items, destination: destPath, renameTo: renameTo))
    }
}

// MARK: - LocalCopyProvider

/// Local and archive copies share the same resolved target directories.
/// An unresolved plan is also accepted for direct, non-interactive callers.
struct LocalCopyProvider: TransferProvider {
    let srcFS: VirtualFS
    let archiveRoot: Bool

    init(srcFS: VirtualFS, archiveRoot: Bool) {
        self.srcFS = srcFS
        self.archiveRoot = archiveRoot
    }

    @MainActor var verb: String { tr("Copy") }

    @MainActor
    func makeOperation(_ plan: TransferPlan) -> FileOperation {
        let items = plan.items
        let destPath = plan.destination
        let op = FileOperation(type: .copy,
                               sources: items.map { $0.path },
                               destination: destPath,
                               conflictPolicy: .overwrite)
        let structured = archiveRoot || items.contains(where: { $0.depth > 0 })
        let base = structured && !plan.resolved ? LocalFS.commonAncestor(of: op.sourcePaths) : nil
        func parent(for path: String) -> String {
            guard let base else { return plan.directory(for: path) }
            let relative = LocalFS.relativePath(path, base: base)
            let folder = (relative as NSString).deletingLastPathComponent
            return folder.isEmpty ? destPath : (destPath as NSString).appendingPathComponent(folder)
        }
        if archiveRoot {
            op.indeterminate = true
            op.perItemOperation = { [weak op] path in
                guard let op else { return }
                try await plan.validateLocalParent(for: path)
                let directory = parent(for: path)
                try await LocalFS().createDirectory(directory)
                let output = URL(fileURLWithPath: directory, isDirectory: true)
                if let name = plan.rename(for: path) {
                    // Extracting directly under the original name could overwrite
                    // an unrelated file the user never agreed to replace.
                    let temp = output.appendingPathComponent(".df-export-" + UUID().uuidString)
                    try await LocalFS().createDirectory(temp.path)
                    do {
                        try await srcFS.exportItem(at: path, toLocalDirectory: temp, progress: { _ in })
                        let extracted = temp.appendingPathComponent((path as NSString).lastPathComponent)
                        try await LocalFS().copy(from: extracted.path, toFile: output.appendingPathComponent(name).path,
                                                 existing: plan.localPolicy(for: path),
                                                 progress: { _ in }, shouldCancel: { op.cancelRequested })
                    } catch {
                        await Task.detached { try? FileManager.default.removeItem(at: temp) }.value
                        throw error
                    }
                    await Task.detached { try? FileManager.default.removeItem(at: temp) }.value
                } else {
                    try await srcFS.exportItem(at: path, toLocalDirectory: output, progress: { _ in })
                }
            }
        } else {
            if base != nil { op.indeterminate = true }
            else { configureByteProgress(op, items: items) }
            op.perItemOperation = { [weak op] path in
                guard let op else { return }
                try await plan.validateLocalParent(for: path)
                let directory = parent(for: path)
                if structured { try await LocalFS().createDirectory(directory) }
                let name = plan.rename(for: path) ?? (path as NSString).lastPathComponent
                let target = (directory as NSString).appendingPathComponent(name)
                let skipped = try await LocalFS().copy(from: path, toFile: target,
                                                       existing: plan.localPolicy(for: path),
                                                       progress: { op.reportBytes($0) },
                                                       shouldCancel: { op.cancelRequested })
                op.totalBytes = max(0, op.totalBytes - skipped)
            }
        }
        return op
    }

    /// For directories and path-only imports, size the sources once on a worker.
    @MainActor
    static func configurePathCopy(_ op: FileOperation, paths: [String]) {
        op.bytesTransferred = { [weak op] in op?.transferredBytes ?? 0 }
        op.indeterminate = true
        op.prepareByteProgress = { [weak op] in
            guard let op else { return }
            op.totalBytes = await Task.detached(priority: .utility) {
                LocalCopyProgress.totalSize(paths, shouldCancel: { op.cancelRequested })
            }.value
            op.indeterminate = false
        }
    }

    @MainActor
    private func configureByteProgress(_ op: FileOperation, items: [FileItem]) {
        // File-list metadata already supplies ordinary file sizes. Directories
        // need one background source scan, never a scan of growing output trees.
        if items.contains(where: { $0.isDirectory && !$0.isSymlink }) {
            Self.configurePathCopy(op, paths: op.sourcePaths)
        } else {
            op.bytesTransferred = { [weak op] in op?.transferredBytes ?? 0 }
            op.totalBytes = items.reduce(0) { $0 + ($1.isSymlink ? 0 : $1.size) }
        }
    }
}

// MARK: - LocalMoveProvider

struct LocalMoveProvider: TransferProvider {
    @MainActor var verb: String { tr("Move") }

    @MainActor
    func makeOperation(_ plan: TransferPlan) -> FileOperation {
        let items = plan.items
        let destPath = plan.destination
        let op = FileOperation(type: .move,
                               sources: items.map { $0.path },
                               destination: destPath,
                               conflictPolicy: .overwrite)
        op.perItemOperation = { [weak op] path in
            guard let op else { return }
            try await plan.validateLocalParent(for: path)
            let name = plan.rename(for: path) ?? (path as NSString).lastPathComponent
            let target = (plan.directory(for: path) as NSString).appendingPathComponent(name)
            try await LocalFS().move(from: path, toFile: target, existing: plan.localPolicy(for: path),
                                     shouldCancel: { op.cancelRequested })
        }
        return op
    }
}

// MARK: - SFTPTransferProvider

/// Builds a `FileOperation` for SFTP download (remote → local) or upload
/// (local → remote).  Faithfully extracted from `MainViewController.runSFTPTransfer`
/// + the download/upload closures in `actionSFTPTransfer`.
///
/// - **download**: byte-mode (totalBytes = Σitem.size; bytesTransferred polls
///   sizeOnDisk of already-written files); `SFTPFS.copy(from:to:onProcess:)`.
/// - **upload**: local source sizes and the bytes acknowledged by SFTP writes.
///   Cancelling the task terminates the running scp through SSHProcessBox.
struct SFTPTransferProvider: TransferProvider {
    enum Direction { case download, upload }

    let connection: SFTPConnection
    let direction: Direction

    init(connection: SFTPConnection, direction: Direction) {
        self.connection = connection
        self.direction = direction
    }

    @MainActor var verb: String {
        direction == .download ? tr("Download") : tr("Upload")
    }

    @MainActor
    func makeOperation(_ plan: TransferPlan) -> FileOperation {
        let items = plan.items
        let destPath = plan.destination
        let op = FileOperation(type: .copy,
                               sources: items.map { $0.path },
                               destination: destPath)
        op.customTitle = direction == .download ? tr("Downloading") : tr("Uploading")

        let conn = connection
        let byPath = Dictionary(items.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })

        switch direction {
        case .download:
            let total = items.reduce(Int64(0)) { $0 + $1.size }
            op.totalBytes = total
            let outputs = items.map { (plan.directory(for: $0.path) as NSString).appendingPathComponent(plan.rename(for: $0.path) ?? $0.name) }
            op.bytesTransferred = {
                outputs.reduce(Int64(0)) { $0 + FileOperation.sizeOnDisk($1) }
            }
            op.perItemOperation = { [weak op] path in
                guard let op = op, byPath[path] != nil else { return }
                let fs = SFTPFS(connection: conn)
                // Rename-on-download: scp straight to the explicit local target.
                let parent = plan.directory(for: path)
                let to = plan.rename(for: path).map { (parent as NSString).appendingPathComponent($0) } ?? parent
                try await fs.copy(from: path, to: to) { op.processBox.process = $0 }
            }

        case .upload:
            op.bytesTransferred = { [weak op] in op?.transferredBytes ?? 0 }
            if items.contains(where: { $0.isDirectory || $0.isSymlink }) {
                op.currentFile = tr("Preparing…")
                op.indeterminate = true
                op.prepareByteProgress = { [weak op] in
                    guard let op else { return }
                    let paths = op.sourcePaths
                    op.totalBytes = await Task.detached(priority: .utility) {
                        SFTPUploadProgress.totalSize(of: paths, shouldCancel: { op.cancelRequested })
                    }.value
                    op.indeterminate = op.totalBytes == 0
                }
            } else {
                op.totalBytes = items.reduce(0) { $0 + $1.size }
                op.indeterminate = op.totalBytes == 0
            }
            op.perItemOperation = { [weak op] path in
                guard let op = op, byPath[path] != nil else { return }
                let fs = SFTPFS(connection: conn)
                // Rename-on-upload: scp straight to the explicit remote target.
                let parent = plan.directory(for: path)
                let to = plan.rename(for: path).map { (parent as NSString).appendingPathComponent($0) } ?? parent
                try await fs.upload(localPath: path, to: to) { op.reportBytes($0) }
            }
        }

        return op
    }
}

// MARK: - SFTPSameHostProvider

/// Builds a `FileOperation` for a server-side **copy or move within one SFTP host**
/// (both panels connected to the same server). Each selected item is transferred
/// entirely on the remote host via a single `cp -af` / `mv -f` ssh command, so
/// bytes never round-trip through the client. Folders are handled by `cp -a`
/// recursion (one unit per selection) — there's no per-byte progress, so the sheet
/// shows item-count progress (X/Y). Mirrors `S3SameStoreProvider`'s role for SFTP.
struct SFTPSameHostProvider: TransferProvider {
    let connection: SFTPConnection
    let move: Bool

    init(connection: SFTPConnection, move: Bool) {
        self.connection = connection
        self.move = move
    }

    @MainActor var verb: String { move ? tr("Move") : tr("Copy") }

    @MainActor
    func makeOperation(_ plan: TransferPlan) -> FileOperation {
        let items = plan.items
        let destPath = plan.destination
        let op = FileOperation(type: move ? .move : .copy,
                               sources: items.map { $0.path }, destination: destPath)
        op.customTitle = move ? tr("Moving") : tr("Copying")
        op.currentFile = tr("Preparing…")
        op.indeterminate = true
        op.concurrency = 4

        let conn = connection
        let move = self.move
        op.transferUnitsProvider = {
            items.map { item in
                let src = item.path
                let dest = plan.directory(for: src)
                let newName = plan.rename(for: src)
                return FileOperation.Unit(label: newName ?? item.name) { report in
                    let fs = SFTPFS(connection: conn)
                    try await fs.serverTransfer(from: src, toDir: dest, move: move, renameTo: newName)
                    report(item.size)
                }
            }
        }
        return op
    }
}

// MARK: - S3TransferProvider

/// Builds a `FileOperation` for S3 download (S3 → local) or upload (local → S3).
/// Faithfully extracted from `MainViewController.actionS3Transfer`.
///
/// - **download**: deferred expansion via `transferUnitsProvider`; each selected
///   S3 item is expanded (folder → `listAllKeys`, file → single unit) with path-
///   escape guards; `concurrency=6`, `indeterminate=true`, `currentFile="Preparing…"`.
/// - **upload**: same deferred expansion model; local dir → recursive `subpaths`,
///   single file → one unit; `concurrency=6`.
struct S3TransferProvider: TransferProvider {
    let client: S3Client
    let downloading: Bool

    init(client: S3Client, downloading: Bool) {
        self.client = client
        self.downloading = downloading
    }

    @MainActor var verb: String {
        downloading ? tr("Download") : tr("Upload")
    }

    @MainActor
    func makeOperation(_ plan: TransferPlan) -> FileOperation {
        let items = plan.items
        let destPath = plan.destination
        let op = FileOperation(type: .copy, sources: items.map { $0.path }, destination: destPath)
        op.customTitle = downloading ? tr("Downloading") : tr("Uploading")
        op.currentFile = tr("Preparing…")
        op.indeterminate = true
        op.concurrency = 6

        let capturedClient = client
        let capturedDownloading = downloading

        op.transferUnitsProvider = {
            let preparation = Task.detached(priority: .userInitiated) { () -> [FileOperation.Unit] in
                var units: [FileOperation.Unit] = []
                if capturedDownloading {
                    // Each selected S3 item → file units.
                    for item in items {
                        if Task.isCancelled { return [] }
                        let destPath = plan.directory(for: item.path)
                        let newName = plan.rename(for: item.path)
                        let (b, key) = parseS3Path(item.path)
                        guard let b = b else { continue }
                        if item.isDirectory || key.hasSuffix("/") {
                            let folderKey = key.hasSuffix("/") ? key : key + "/"
                            // M3: surface listing failures instead of silently yielding zero units.
                            // listAllObjects (not listAllKeys) so each unit carries its byte
                            // size for the progress sheet's transfer-speed readout.
                            let objs: [S3ObjectInfo]
                            do {
                                objs = try await capturedClient.listAllObjects(bucket: b, prefix: folderKey)
                            } catch {
                                let capturedError = error
                                units.append(FileOperation.Unit(label: item.name) { _ in
                                    throw capturedError
                                })
                                continue
                            }
                            for o in objs where !o.key.hasSuffix("/") {
                            if Task.isCancelled { return [] }
                                let k = o.key
                                let local = S3TransferPlanner.downloadLocalPath(key: k, folderKey: folderKey,
                                                                                destDir: destPath,
                                                                                renameTo: newName)
                                // C1: reject keys that escape the destination directory.
                                guard S3TransferPlanner.isWithin(local, destDir: destPath) else {
                                    units.append(FileOperation.Unit(label: k) { _ in
                                        throw FSUnsupportedError(message: "Unsafe path in key: \(k)")
                                    })
                                    continue
                                }
                                let sz = o.size
                                units.append(FileOperation.Unit(label: (k as NSString).lastPathComponent, bytes: sz) { report in
                                    let dir = (local as NSString).deletingLastPathComponent
                                    try await LocalFS().createDirectory(dir)
                                    try await capturedClient.getObject(bucket: b, key: k, toLocalPath: local, progress: report)
                                })
                            }
                        } else {
                            let local = S3TransferPlanner.downloadLocalPath(key: key, folderKey: nil,
                                                                            destDir: destPath,
                                                                            renameTo: newName)
                            // C1: reject keys that escape the destination directory.
                            guard S3TransferPlanner.isWithin(local, destDir: destPath) else {
                                units.append(FileOperation.Unit(label: key) { _ in
                                    throw FSUnsupportedError(message: "Unsafe path in key: \(key)")
                                })
                                continue
                            }
                            // M1: ensure parent directory exists before writing the file.
                            let sz = item.size
                            units.append(FileOperation.Unit(label: (key as NSString).lastPathComponent, bytes: sz) { report in
                                let dir = (local as NSString).deletingLastPathComponent
                                try await LocalFS().createDirectory(dir)
                                try await capturedClient.getObject(bucket: b, key: key, toLocalPath: local, progress: report)
                            })
                        }
                    }
                } else {
                    // Upload: each selected local item → file units; dest is /bucket/prefix.
                    for item in items {
                        if Task.isCancelled { return [] }
                        let destPath = plan.directory(for: item.path)
                        let newName = plan.rename(for: item.path)
                        let (db, destPrefix) = parseS3Path(destPath.hasSuffix("/") ? destPath : destPath + "/")
                        guard let db else { return units }
                        var isDir: ObjCBool = false
                        FileManager.default.fileExists(atPath: item.path, isDirectory: &isDir)
                        if isDir.boolValue {
                            let root = item.path
                            guard let entries = FileManager.default.enumerator(atPath: root) else { continue }
                            while let sub = entries.nextObject() as? String {
                                if Task.isCancelled { return [] }
                                let f = (root as NSString).appendingPathComponent(sub)
                                var directory: ObjCBool = false
                                FileManager.default.fileExists(atPath: f, isDirectory: &directory)
                                if directory.boolValue { continue }
                                let key = S3TransferPlanner.uploadKey(localPath: f, folderRoot: root,
                                                                      destPrefix: destPrefix,
                                                                      renameTo: newName)
                                let sz = FileOperation.sizeOnDisk(f)
                                units.append(FileOperation.Unit(label: (f as NSString).lastPathComponent,
                                                                bytes: sz) { report in
                                    try await capturedClient.putObject(bucket: db, key: key, fromLocalPath: f, progress: report)
                                })
                            }
                        } else {
                            let key = S3TransferPlanner.uploadKey(localPath: item.path, folderRoot: nil,
                                                                  destPrefix: destPrefix,
                                                                  renameTo: newName)
                            let sz = FileOperation.sizeOnDisk(item.path)
                            units.append(FileOperation.Unit(label: (item.path as NSString).lastPathComponent,
                                                            bytes: sz) { report in
                                try await capturedClient.putObject(bucket: db, key: key, fromLocalPath: item.path, progress: report)
                            })
                        }
                    }
                }
                return units
            }
            return await withTaskCancellationHandler {
                await preparation.value
            } onCancel: {
                preparation.cancel()
            }
        }

        return op
    }
}

// MARK: - S3CrossStoreProvider

/// Copy between two *different* S3 services (distinct endpoint or credentials):
/// no server-side copy exists across services, so each object bounces through a
/// local temp file — `getObject` from the source client, `putObject` to the
/// destination client, temp removed either way. Folder expansion and key
/// mapping mirror `S3SameStoreProvider`; progress reports the upload half so
/// the byte total matches the unit sizes.
struct S3CrossStoreProvider: TransferProvider {
    let srcClient: S3Client
    let dstClient: S3Client

    init(srcClient: S3Client, dstClient: S3Client) {
        self.srcClient = srcClient
        self.dstClient = dstClient
    }

    @MainActor var verb: String { tr("Copy") }

    @MainActor
    func makeOperation(_ plan: TransferPlan) -> FileOperation {
        let items = plan.items
        let destPath = plan.destination
        let op = FileOperation(type: .copy, sources: items.map { $0.path }, destination: destPath)
        op.customTitle = tr("Copying")
        op.currentFile = tr("Preparing…")
        op.indeterminate = true
        op.concurrency = 4

        let src = srcClient
        let dst = dstClient
        let (destBucket, _) = parseS3Path(destPath)

        func bounceUnit(srcBucket: String, srcKey: String, dstKey: String, size: Int64,
                        label: String) -> FileOperation.Unit {
            FileOperation.Unit(label: label, bytes: size) { report in
                let temp = NSTemporaryDirectory() + "/df-s3-bounce-" + UUID().uuidString
                defer { try? FileManager.default.removeItem(atPath: temp) }
                try await src.getObject(bucket: srcBucket, key: srcKey, toLocalPath: temp,
                                        progress: { _ in })
                guard let db = destBucket else { return }
                try await dst.putObject(bucket: db, key: dstKey, fromLocalPath: temp,
                                        progress: report)
            }
        }

        op.transferUnitsProvider = {
            var units: [FileOperation.Unit] = []
            guard destBucket != nil else { return units }
            for item in items {
                let destPath = plan.directory(for: item.path)
                let newName = plan.rename(for: item.path)
                let (_, destPrefix) = parseS3Path(destPath.hasSuffix("/") ? destPath : destPath + "/")
                let (sb, sk) = parseS3Path(item.path)
                guard let sb = sb, !sk.isEmpty else { continue }
                if item.isDirectory || sk.hasSuffix("/") {
                    let folderKey = sk.hasSuffix("/") ? sk : sk + "/"
                    let folderName = newName ?? (String(folderKey.dropLast()) as NSString).lastPathComponent
                    let objs: [S3ObjectInfo]
                    do {
                        objs = try await src.listAllObjects(bucket: sb, prefix: folderKey)
                    } catch {
                        let captured = error
                        units.append(FileOperation.Unit(label: item.name) { _ in throw captured })
                        continue
                    }
                    for o in objs where !o.key.hasSuffix("/") {
                        let rel = String(o.key.dropFirst(folderKey.count))
                        units.append(bounceUnit(srcBucket: sb, srcKey: o.key,
                                                dstKey: destPrefix + folderName + "/" + rel,
                                                size: o.size,
                                                label: (o.key as NSString).lastPathComponent))
                    }
                } else {
                    let name = newName ?? (sk as NSString).lastPathComponent
                    units.append(bounceUnit(srcBucket: sb, srcKey: sk,
                                            dstKey: destPrefix + name,
                                            size: item.size, label: name))
                }
            }
            return units
        }

        return op
    }
}

// MARK: - S3SameStoreProvider

/// Builds a `FileOperation` for a server-side **copy or move within one S3 store**
/// (same connection — source and destination buckets may differ). Each object is
/// copied with `copyObject` (PUT + `x-amz-copy-source`), so bytes never round-trip
/// through the client; `move` additionally deletes each source object after the
/// copy. Folders expand via `listAllObjects`, preserving the tree (and any empty-
/// folder marker objects) below the selected folder, mirroring `S3FS.move`.
struct S3SameStoreProvider: TransferProvider {
    let client: S3Client
    let move: Bool

    init(client: S3Client, move: Bool) {
        self.client = client
        self.move = move
    }

    @MainActor var verb: String { move ? tr("Move") : tr("Copy") }

    @MainActor
    func makeOperation(_ plan: TransferPlan) -> FileOperation {
        let items = plan.items
        let destPath = plan.destination
        let op = FileOperation(type: move ? .move : .copy,
                               sources: items.map { $0.path }, destination: destPath)
        op.customTitle = move ? tr("Moving") : tr("Copying")
        op.currentFile = tr("Preparing…")
        op.indeterminate = true
        op.concurrency = 6

        let client = self.client
        let move = self.move
        // Destination dir → bucket + prefix (prefix keeps its trailing slash, "" at bucket root).
        let (destBucket, _) = parseS3Path(destPath)

        op.transferUnitsProvider = {
            var units: [FileOperation.Unit] = []
            guard let db = destBucket else { return units }
            for item in items {
                let destPath = plan.directory(for: item.path)
                let newName = plan.rename(for: item.path)
                let (_, destPrefix) = parseS3Path(destPath.hasSuffix("/") ? destPath : destPath + "/")
                let (sb, sk) = parseS3Path(item.path)
                guard let sb = sb, !sk.isEmpty else { continue }
                if item.isDirectory || sk.hasSuffix("/") {
                    // Folder: copy every key under the prefix, rooted at <dest>/<folderName>/.
                    let folderKey = sk.hasSuffix("/") ? sk : sk + "/"
                    let folderName = newName ?? (String(folderKey.dropLast()) as NSString).lastPathComponent
                    let objs: [S3ObjectInfo]
                    do {
                        objs = try await client.listAllObjects(bucket: sb, prefix: folderKey)
                    } catch {
                        let captured = error
                        units.append(FileOperation.Unit(label: item.name) { _ in throw captured })
                        continue
                    }
                    for o in objs {
                        let srcKey = o.key
                        let rel = String(srcKey.dropFirst(folderKey.count))
                        let dstKey = destPrefix + folderName + "/" + rel
                        let sz = o.size
                        units.append(FileOperation.Unit(label: (srcKey as NSString).lastPathComponent,
                                                        bytes: sz) { report in
                            try await client.copyObject(srcBucket: sb, srcKey: srcKey, dstBucket: db, dstKey: dstKey)
                            if move { try await client.deleteObject(bucket: sb, key: srcKey) }
                            report(sz)
                        })
                    }
                } else {
                    // File: single server-side copy (+ delete for move).
                    let name = newName ?? (sk as NSString).lastPathComponent
                    let dstKey = destPrefix + name
                    let sz = item.size
                    units.append(FileOperation.Unit(label: name, bytes: sz) { report in
                        try await client.copyObject(srcBucket: sb, srcKey: sk, dstBucket: db, dstKey: dstKey)
                        if move { try await client.deleteObject(bucket: sb, key: sk) }
                        report(sz)
                    })
                }
            }
            return units
        }

        return op
    }
}
