import Foundation

/// Owns one copy or move, including when a foreground operation joins the queue.
struct TransferJob {
    let input: TransferPlan
    let source: VirtualFS
    let destination: TransferConflictDestination
    let provider: TransferProvider
    let move: Bool
    let deleteAfterCopy: DeleteProvider?

    @MainActor
    func operation(mode: TransferConflictMode,
                   ask: @escaping @MainActor (FileOperation, TransferPlan.Conflict) async -> TransferPlan.Choice) -> FileOperation {
        let job = FileOperation(type: move ? .move : .copy, sources: input.items.map(\.path),
                                destination: input.destination)
        if move { job.customTitle = tr("Moving") }
        else if provider.verb == tr("Upload") { job.customTitle = tr("Uploading") }
        else if provider.verb == tr("Download") { job.customTitle = tr("Downloading") }
        else { job.customTitle = tr("Copying") }
        job.currentFile = tr("Preparing…")
        job.indeterminate = true
        job.allowsAdministratorRetry = false
        let structured = (provider as? LocalCopyProvider).map { local in
            local.archiveRoot || input.items.contains { $0.depth > 0 }
        } ?? false
        job.phases = { job in
            var retrySafe = source is LocalFS && (provider is LocalCopyProvider || provider is LocalMoveProvider)
            let accepted = try await input.resolvingCopies(from: source, to: destination,
                                                           preserveHierarchy: structured,
                                                           expandNewFolders: deleteAfterCopy != nil,
                                                           mode: mode, transfer: { plan in
                retrySafe = retrySafe && !plan.hasCustomDestinations
                if case .local = destination, !(source is LocalFS) {
                    try await plan.validateDownloadTargets()
                }
                let child = provider.makeOperation(plan)
                try await job.runPhase(child)
                // Copy-then-delete moves are expanded into single files. A backend
                // that omitted a unit must never be treated as a successful copy.
                if deleteAfterCopy != nil, child.transferUnits != nil,
                   child.completedUnits != plan.items.count, child.failures.isEmpty {
                    throw CocoaError(.fileWriteUnknown)
                }
            }, ask: { conflict in
                job.currentFile = conflict.relativePath
                return await ask(job, conflict)
            })
            // A cleanup failure must never turn into a privileged retry of
            // the merged source directory, which may still hold skipped files.
            if !job.failures.isEmpty { job.allowsAdministratorRetry = retrySafe; return }
            guard move else { return }
            if let deleteAfterCopy, !accepted.items.isEmpty {
                // No merged parent goes through recursive delete. Keep all
                // originals if any copy failed or a prompt was cancelled.
                try await job.runPhase(deleteAfterCopy.makeOperation(items: accepted.items, filesOnly: true))
            }
            guard job.failures.isEmpty else { return }
            try await removeEmptyFolders(accepted.mergedDirectories)
        }
        return job
    }

    /// Never use VirtualFS.delete here. Its recursive implementations would
    /// also delete skipped files, or files added after the initial listing.
    private func removeEmptyFolders(_ folders: [String]) async throws {
        for path in folders.reversed() {
            try Task.checkCancellation()
            switch source {
            case is LocalFS, is SearchResultsFS:
                if rmdir(path) != 0 && errno != ENOTEMPTY && errno != ENOENT && errno != EEXIST {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: path])
                }
            case let fs as SFTPFS:
                _ = try await fs.runCommand("rmdir -- " + SFTPFS.shellQuote(path) + " 2>/dev/null || true")
            case let fs as ADBFS:
                try ADBClient.validateRemovalPath(path)
                _ = try await fs.client.shell("rmdir \(ADBClient.remotePath(path)) 2>/dev/null || true")
            case let fs as S3FS:
                try await fs.removeEmptyFolderMarker(path)
            default:
                // MTP and plugin sessions have no non-recursive remove primitive.
                break
            }
        }
    }
}
