import Foundation

/// Builds a delete `FileOperation` for the active panel's backend. The backend
/// is resolved by the caller (sftp connection / remote filesystem / permanent
/// flag), keeping this provider decoupled from PanelState and unit-testable.
struct DeleteProvider {
    let sftp: SFTPConnection?
    /// Any non-SFTP remote filesystem that deletes through `VirtualFS.delete`
    /// (S3, Android/MTP). Deleting a virtual path through LocalFS would fail, so
    /// every such backend must be passed here.
    let remoteFS: VirtualFS?
    let permanent: Bool

    init(sftp: SFTPConnection?, remoteFS: VirtualFS?, permanent: Bool) {
        self.sftp = sftp
        self.remoteFS = remoteFS
        self.permanent = permanent
    }

    /// Listing for the delete-confirm sheet: the first `limit` names one per
    /// line, any remainder folded into a single "… and N more" line.
    @MainActor
    static func confirmListing(names: [String], limit: Int = 10) -> String {
        var lines = Array(names.prefix(limit))
        if names.count > limit {
            lines.append(tr("… and %d more", names.count - limit))
        }
        return lines.joined(separator: "\n")
    }

    @MainActor
    func makeOperation(items: [FileItem], filesOnly: Bool = false) -> FileOperation {
        let op = FileOperation(type: .delete, sources: items.map { $0.path })
        if let conn = sftp {
            op.indeterminate = true
            op.perItemOperation = { path in
                let fs = SFTPFS(connection: conn)
                if filesOnly {
                    _ = try await fs.runCheckedCommand("rm -f -- " + SFTPFS.shellQuote(path))
                } else {
                    try await fs.delete(path)
                }
            }
        } else if let fs = remoteFS {
            op.indeterminate = true
            op.perItemOperation = { path in
                if filesOnly, let adb = fs as? ADBFS {
                    try ADBClient.validateRemovalPath(path)
                    _ = try await adb.client.shell("rm -f " + ADBClient.remotePath(path))
                } else {
                    try await fs.delete(path)
                }
            }
        } else if permanent {
            op.indeterminate = true
            if filesOnly {
                let sources = Dictionary(items.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
                op.perItemOperation = { path in
                    guard let item = sources[path] else { return }
                    try await Self.removeTransferredFile(item)
                }
            } else {
                op.perItemOperation = { path in try await LocalFS().deletePermanently(path) }
            }
        }   // else: local Trash via FileOperation's default fs.delete (trashItem)
        return op
    }

    /// A file can be edited or replaced by a directory while a later conflict
    /// awaits input. Do not recursively delete whatever now occupies its name.
    private static func removeTransferredFile(_ item: FileItem) async throws {
        try Task.checkCancellation()
        let attrs = try FileManager.default.attributesOfItem(atPath: item.path)
        guard !item.isDirectory || item.isSymlink,
              let size = attrs[.size] as? NSNumber, let date = attrs[.modificationDate] as? Date,
              size.int64Value == item.size, abs(date.timeIntervalSince(item.modified)) < 0.000001 else {
            throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: item.path])
        }
        guard unlink(item.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: item.path])
        }
    }
}
