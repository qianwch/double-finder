import Foundation

struct SFTPConnection: Equatable {
    var host: String
    var user: String
    var port: Int = 22
    var keyPath: String = "~/.ssh/id_rsa"
    var remotePath: String = "~"
    /// Optional custom address-book name; empty falls back to `user@host`.
    var name: String = ""

    var displayName: String { "\(user)@\(host):\(remotePath)" }

    /// True when both connections address the **same SSH host** (host + user +
    /// port), so a remote-side `cp`/`mv` between their paths runs entirely on one
    /// server with no download/upload round-trip. `remotePath`/`name`/`keyPath`
    /// are intentionally NOT compared — they don't change which host you're on.
    func sameHost(as other: SFTPConnection) -> Bool {
        host == other.host && user == other.user && port == other.port
    }
}

/// Browses/operates on a remote host over ssh+scp. Item paths are plain remote
/// absolute paths (the connection is held separately by PanelState.sftp).
class SFTPFS: VirtualFS {
    let connection: SFTPConnection
    private let listingTransport = SSHListingTransport()
    private(set) var currentPath: String

    init(connection: SFTPConnection) {
        self.connection = connection
        self.currentPath = connection.remotePath
    }

    private var expandedKey: String { (connection.keyPath as NSString).expandingTildeInPath }

    private func sshArgs(_ command: String) -> [String] {
        ["-i", expandedKey, "-p", "\(connection.port)",
         "-o", "StrictHostKeyChecking=no", "-o", "BatchMode=yes", "-o", "ConnectTimeout=12",
         "\(connection.user)@\(connection.host)", command]
    }

    @discardableResult
    private func ssh(_ command: String) throws -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        proc.arguments = sshArgs(command)
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = Pipe()
        try proc.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        return String(data: data, encoding: .utf8) ?? ""
    }

    /// Like `ssh`, but raises on a non-zero remote exit (carrying stderr as the
    /// message). Used by operations that must report failure (server-side cp/mv)
    /// rather than fire-and-forget.
    @discardableResult
    func sshChecked(_ command: String, cancellation: SSHProcessBox? = nil, listing: Bool = false) throws -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        let args = sshArgs(command)
        let channel = listing ? listingTransport.channel(for: args) : nil
        let reusingMaster = channel?.hasSocket == true
        // Other concurrent directory reads can still be using a retired channel.
        defer { withExtendedLifetime(channel) {} }
        proc.arguments = (channel?.options ?? []) + args
        proc.standardInput = FileHandle.nullDevice
        let out = Pipe(), err = Pipe()
        proc.standardOutput = out
        proc.standardError = err
        if let cancellation { try cancellation.launch(proc) } else { try proc.run() }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            if proc.terminationStatus == 255, let channel { listingTransport.retire(channel) }
            let msg = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            // With a multiplexed session the detached master can receive the
            // diagnostic, leaving the client with status 255 and empty stderr.
            let fallback = reusingMaster && proc.terminationStatus == 255
                ? "SSH control connection closed" : "Remote command failed"
            throw NSError(domain: "SFTPFS", code: Int(proc.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: msg.isEmpty ? fallback : msg])
        }
        return String(data: data, encoding: .utf8) ?? ""
    }

    /// Single-quotes a string for safe use as one shell word (handles spaces and
    /// special characters); embedded single quotes are escaped as `'\''`.
    static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Builds the remote shell command for a server-side copy/move of `from` into
    /// the directory `toDir` (the item keeps its basename). Pure → unit-tested.
    /// `cp -a` preserves attributes & recurses; `-f` forces overwrite; `--` ends
    /// option parsing so paths starting with `-` are safe. A trailing slash on the
    /// destination enforces "copy/move INTO this directory" semantics.
    static func serverTransferCommand(from: String, toDir: String, move: Bool,
                                      renameTo: String? = nil) -> String {
        let base = toDir.hasSuffix("/") ? toDir : toDir + "/"
        // renameTo (single-item rename-on-transfer): explicit target path so the
        // remote cp/mv lands under the new name instead of the source basename.
        let dest = renameTo.map { base + $0 } ?? base
        let tool = move ? "mv -f" : "cp -af"
        return "\(tool) -- \(shellQuote(from)) \(shellQuote(dest))"
    }

    /// Server-side copy or move between two remote paths on the **same host** (no
    /// download/upload round-trip). `toDir` is the destination directory. Throws
    /// on a non-zero remote exit.
    func serverTransfer(from: String, toDir: String, move: Bool,
                        renameTo: String? = nil) async throws {
        try await Task.detached(priority: .userInitiated) { [self] in
            _ = try sshChecked(Self.serverTransferCommand(from: from, toDir: toDir,
                                                          move: move, renameTo: renameTo))
        }.value
    }

    /// Runs an arbitrary shell command on the host and returns its stdout
    /// (fire-and-forget style, like the local command line). Non-zero exit is
    /// not raised — the effect shows up when the panel refreshes.
    func runCommand(_ command: String) async throws -> String {
        try await Task.detached(priority: .userInitiated) { [self] in try ssh(command) }.value
    }

    /// Runs a remote command and hands stdout back **line by line as it arrives**.
    /// Cancelling the surrounding Task kills the local ssh process, which closes
    /// the channel and takes the remote `find`/`grep` down with it (their next
    /// write hits a broken pipe) — that is what makes a long remote search
    /// genuinely stoppable instead of merely ignored. stderr goes to /dev/null
    /// rather than a Pipe nobody drains: a 64 KB backlog of "Permission denied"
    /// would otherwise block ssh and stall stdout with it.
    func streamCommand(_ command: String, onLine: @escaping (String) -> Void) async throws {
        let box = SSHProcessBox()
        try await withTaskCancellationHandler {
            try await Task.detached(priority: .userInitiated) { [self] in
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
                proc.arguments = sshArgs(command)
                let out = Pipe()
                proc.standardOutput = out
                proc.standardError = FileHandle.nullDevice
                guard box.adopt(proc) else { return }   // cancelled before launch
                try proc.run()
                let handle = out.fileHandleForReading
                var pending = Data()
                while true {
                    let chunk = handle.availableData
                    if chunk.isEmpty { break }           // EOF, or the process was killed
                    pending.append(chunk)
                    while let newline = pending.firstIndex(of: 0x0A) {
                        let line = String(data: pending[..<newline], encoding: .utf8)
                        pending = Data(pending[pending.index(after: newline)...])
                        if let line = line, !line.isEmpty { onLine(line) }
                    }
                }
                if let tail = String(data: pending, encoding: .utf8), !tail.isEmpty { onLine(tail) }
                proc.waitUntilExit()
            }.value
        } onCancel: {
            box.terminate()
        }
        try Task.checkCancellation()
    }

    /// Space-key folder size. Runs `du` on the **server** — one round-trip
    /// instead of walking the tree over ssh. GNU `du -sb` reports apparent bytes,
    /// which is what the panel shows for remote files (`ls` sizes are apparent
    /// too). BusyBox has no `-b`, so fall back to `-sk` (KiB) and scale — same
    /// shape as the `find -printf` fallback in Find Files.
    func directorySize(_ path: String) async -> Int64 {
        await Task.detached(priority: .utility) { [self] in
            let quoted = Self.shellQuote(path)
            if let bytes = Self.parseDuSize((try? ssh("du -sb -- \(quoted) 2>/dev/null")) ?? "") {
                return bytes
            }
            if let kib = Self.parseDuSize((try? ssh("du -sk -- \(quoted) 2>/dev/null")) ?? "") {
                return kib * 1024
            }
            return 0
        }.value
    }

    /// First whitespace-separated field of `du`'s first output line ("1234\t/path").
    /// Pure → unit-tested.
    static func parseDuSize(_ output: String) -> Int64? {
        guard let line = output.split(separator: "\n").first,
              let field = line.split(whereSeparator: { $0 == "\t" || $0 == " " }).first
        else { return nil }
        return Int64(field)
    }

    /// Resolves the remote home directory (used when connecting with "~").
    func resolveHome() async -> String {
        await Task.detached(priority: .userInitiated) { [self] in
            let out = (try? ssh("pwd")) ?? ""
            let home = out.trimmingCharacters(in: .whitespacesAndNewlines)
            return home.hasPrefix("/") ? home : "/home/\(connection.user)"
        }.value
    }

    /// A jump host may report its real error before the outer SSH client
    /// reports only "Connection closed by UNKNOWN port 65535".
    private static func listingRetryDelay(_ error: Error, failures: Int) -> UInt64? {
        let failure = error as NSError
        guard failure.domain == "SFTPFS", failure.code == 255 else { return nil }
        let message = failure.localizedDescription.lowercased()
        let permanent = ["permission denied", "authentication failed", "too many authentication failures",
                         "could not resolve hostname", "host key verification failed",
                         "remote host identification has changed", "bad configuration option",
                         "no such file or directory", "administratively prohibited"]
        guard !permanent.contains(where: message.contains) else { return nil }
        let interrupted = ["connection closed", "connection reset", "broken pipe",
                           "mux_client_request_session:", "mux_client_read_packet:",
                           "control master terminated unexpectedly", "closed by remote host",
                           "kex_exchange_identification: read:", "stdio forwarding failed"]
        if interrupted.contains(where: message.contains) {
            switch failures {
            case 1: return 300_000_000
            case 2: return 1_000_000_000
            default: return nil
            }
        }
        // Do not stack three long connection timeouts on a dead host.
        let unavailable = ["connection timed out", "operation timed out", "connection refused",
                           "no route to host", "network is unreachable"]
        return failures == 1 && unavailable.contains(where: message.contains) ? 300_000_000 : nil
    }

    func listDirectory(_ path: String) async throws -> [FileItem] {
        let command = Self.directoryListingCommand(path)
        var failures = 0
        while true {
            try Task.checkCancellation()
            do {
                let output = try await SSHProcessBox.run { box in
                    try self.sshChecked(command, cancellation: box, listing: true)
                }
                return Self.parseDirectoryListing(output, remotePath: path)
            } catch {
                failures += 1
                guard let delay = Self.listingRetryDelay(error, failures: failures) else { throw error }
                // Only replay this read. A write may already have committed.
                try await Task.sleep(nanoseconds: delay)
            }
        }
    }

    /// Keep link metadata from ls, but resolve directory links with the shell's
    /// -d test. One SSH round-trip, including hidden entries; no per-link ssh.
    /// The trailing slash also makes ls reject files and follow directory links.
    static func directoryListingCommand(_ path: String) -> String {
        let directory = shellQuote(path.hasSuffix("/") ? path : path + "/")
        let script = "LC_ALL=C ls -la --quoting-style=literal --time-style=+'%Y-%m-%d %H:%M' -- \(directory)"
            + " && printf '\\000'"
            + " && for entry in \(directory)* \(directory).[!.]* \(directory)..?*; do"
            + " if [ -L \"$entry\" ] && [ -d \"$entry\" ]; then"
            + " printf '%s\\000' \"${entry##*/}\"; fi; done"
        // SSH invokes the user's login shell; zsh otherwise rejects unmatched globs.
        return "sh -c \(shellQuote(script))"
    }

    /// NUL separates the ls listing from NUL-delimited directory-link basenames.
    static func parseDirectoryListing(_ output: String, remotePath: String) -> [FileItem] {
        let sections = output.split(separator: "\0", maxSplits: 1, omittingEmptySubsequences: false)
        let directorySymlinks = sections.count == 2
            ? Set(sections[1].split(separator: "\0").map(String.init)) : []
        return parseLsOutput(String(sections[0]), remotePath: remotePath,
                             directorySymlinks: directorySymlinks)
    }

    static func parseLsOutput(_ output: String, remotePath: String,
                              directorySymlinks: Set<String> = []) -> [FileItem] {
        var items: [FileItem] = []
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm"
        df.locale = Locale(identifier: "en_US_POSIX")
        for line in output.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("total ") else { continue }
            let parts = trimmed.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            // perms links owner group size date time name...
            guard parts.count >= 8, parts[0].count >= 10 else { continue }
            let perms = parts[0]
            let isDir = perms.hasPrefix("d")
            let isSymlink = perms.hasPrefix("l")
            let size = Int64(parts[4]) ?? 0
            let modified = df.date(from: "\(parts[5]) \(parts[6])") ?? Date()

            var nameTokens = Array(parts[7...])
            if isSymlink, let arrow = nameTokens.firstIndex(of: "->") {
                nameTokens = Array(nameTokens[..<arrow])
            }
            let name = nameTokens.joined(separator: " ")
            guard !name.isEmpty, name != ".", name != ".." else { continue }

            let childPath = remotePath == "/" ? "/" + name : remotePath + "/" + name
            items.append(FileItem(
                id: UUID(), name: name, path: childPath,
                isDirectory: isDir || (isSymlink && directorySymlinks.contains(name)),
                isArchive: FileItem.isArchiveFileName(name), size: size, modified: modified,
                isHidden: name.hasPrefix("."), isSymlink: isSymlink, permissions: perms
            ))
        }
        return items
    }

    func exportItem(at path: String, toLocalDirectory directory: URL,
                    progress: @escaping @Sendable (Int64) -> Void) async throws {
        let local = try await FileContentTransfer.prepareDirectory(directory)
        let key = expandedKey, conn = connection
        try await SSHProcessBox.run { box in
            try Self.scp(["-r", "-p", "-i", key, "-P", "\(conn.port)",
                          "-o", "StrictHostKeyChecking=no", "-o", "BatchMode=yes",
                          "\(conn.user)@\(conn.host):\(path)", local], onProcess: nil, cancellation: box)
        }
    }

    /// Unlike the legacy directory upload, this targets an exact path. Directory
    /// trees are walked explicitly so scp cannot append the source's root name.
    func importItem(from localURL: URL, toPath destinationPath: String,
                    progress: @escaping @Sendable (Int64) -> Void) async throws {
        let local = try FileContentTransfer.localPath(localURL)
        _ = try FileContentTransfer.destination(destinationPath)
        let isDir = try await FileContentTransfer.isLocalDirectory(localURL)
        try Task.checkCancellation()
        let target = Self.shellQuote(destinationPath)
        if isDir {
            _ = try await runCheckedCommand("if [ -e \(target) ] && [ ! -d \(target) ]; then exit 1; fi; mkdir -p -- \(target)")
            for child in try await FileContentTransfer.localChildren(localURL) {
                let destination = (destinationPath as NSString).appendingPathComponent(child.lastPathComponent)
                try await importItem(from: child, toPath: destination, progress: progress)
            }
        } else {
            _ = try await runCheckedCommand("if [ -d \(target) ] || { [ -e \(target) ] && [ ! -f \(target) ]; }; then exit 1; fi")
            try Task.checkCancellation()
            try await uploadFile(localPath: local, toPath: destinationPath)
        }
    }

    /// Stream one archive entry without keeping its bytes in memory.
    func exportCommand(_ command: String, toLocalFile path: String) async throws {
        try await SSHProcessBox.run { box in
            guard FileManager.default.createFile(atPath: path, contents: nil),
                  let output = FileHandle(forWritingAtPath: path) else {
                throw FSUnsupportedError(message: "Can't write \(path)")
            }
            defer { try? output.close() }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            process.arguments = self.sshArgs(command)
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try box.launch(process)
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                throw FSUnsupportedError(message: "Remote extract failed (status \(process.terminationStatus))")
            }
        }
    }

    /// Checked remote commands for content import; errors never become success.
    @discardableResult
    func runCheckedCommand(_ command: String) async throws -> String {
        try await SSHProcessBox.run { box in try self.sshChecked(command, cancellation: box) }
    }

    func uploadFile(localPath: String, toPath remotePath: String) async throws {
        let key = expandedKey, conn = connection
        try await SSHProcessBox.run { box in
            try Self.scp(["-p", "-i", key, "-P", "\(conn.port)",
                          "-o", "StrictHostKeyChecking=no", "-o", "BatchMode=yes",
                          localPath, "\(conn.user)@\(conn.host):\(remotePath)"], onProcess: nil, cancellation: box)
        }
    }

    /// Download a remote file/dir to a local destination directory.
    func copy(from: String, to: String) async throws {
        try await copy(from: from, to: to, onProcess: nil)
    }

    func copy(from: String, to: String, onProcess: ((Process) -> Void)?) async throws {
        let key = expandedKey, conn = connection
        try await Task.detached(priority: .userInitiated) {
            try Self.scp(["-r", "-p", "-i", key, "-P", "\(conn.port)",
                          "-o", "StrictHostKeyChecking=no", "-o", "BatchMode=yes",
                          "\(conn.user)@\(conn.host):\(from)", to], onProcess: onProcess)
        }.value
    }

    /// Upload a local file/dir to a remote destination directory.
    func upload(localPath: String, to remoteDir: String,
                progress: (@Sendable (Int64) -> Void)? = nil) async throws {
        let key = expandedKey, conn = connection
        try await SSHProcessBox.run { box in
            try Self.scp(["-r", "-p", "-i", key, "-P", "\(conn.port)",
                          "-o", "StrictHostKeyChecking=no", "-o", "BatchMode=yes",
                          localPath, "\(conn.user)@\(conn.host):\(remoteDir)"],
                         onProcess: nil, cancellation: box, uploadProgress: progress)
        }
    }

    static func scp(_ args: [String], onProcess: ((Process) -> Void)?, cancellation: SSHProcessBox? = nil,
                    uploadProgress: (@Sendable (Int64) -> Void)? = nil) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/scp")
        let diagnostics = uploadProgress.map { _ in Pipe() }
        proc.arguments = (diagnostics == nil ? [] : ["-vvv"]) + args
        proc.standardOutput = FileHandle.nullDevice
        if let diagnostics { proc.standardError = diagnostics } else { proc.standardError = FileHandle.nullDevice }
        onProcess?(proc)
        if let cancellation { try cancellation.launch(proc) } else { try proc.run() }
        if let diagnostics, let uploadProgress {
            var parser = SFTPUploadProgress()
            parser.read(from: diagnostics.fileHandleForReading, process: proc, report: uploadProgress)
        }
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            throw NSError(domain: "SFTPFS", code: Int(proc.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: "Transfer failed or was cancelled"])
        }
    }

    func move(from: String, to: String) async throws {
        try await serverTransfer(from: from, toDir: to, move: true)
    }

    func delete(_ path: String) async throws {
        _ = try await runCheckedCommand("rm -rf -- " + Self.shellQuote(path))
    }

    func createDirectory(_ path: String) async throws {
        _ = try await runCheckedCommand("mkdir -p -- " + Self.shellQuote(path))
    }

    func rename(at path: String, to newName: String) async throws {
        let parent = (path as NSString).deletingLastPathComponent
        let dest = parent + "/" + newName
        try await Task.detached(priority: .userInitiated) { [self] in _ = try ssh("mv \"\(path)\" \"\(dest)\"") }.value
    }
}

/// Holds the running ssh process behind a lock so a cancellation handler — which
/// fires on whatever thread cancelled — can terminate it without racing launch.
final class SSHProcessBox: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    /// Launch and cancellation are serialized so cancellation cannot miss the
    /// interval between registration and Process.run().
    func launch(_ process: Process) throws {
        lock.lock(); defer { lock.unlock() }
        guard !cancelled else { throw CancellationError() }
        try process.run()
        self.process = process
    }

    static func run<T>(_ work: @escaping @Sendable (SSHProcessBox) throws -> T) async throws -> T {
        let box = SSHProcessBox()
        return try await withTaskCancellationHandler {
            do {
                let result = try await Task.detached(priority: .userInitiated) { try work(box) }.value
                try Task.checkCancellation()
                return result
            } catch {
                try Task.checkCancellation()
                throw error
            }
        } onCancel: {
            box.terminate()
        }
    }

    /// Registers the process; false means cancellation already won, don't launch.
    func adopt(_ process: Process) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if cancelled { return false }
        self.process = process
        return true
    }

    func terminate() {
        lock.lock()
        cancelled = true
        let process = self.process
        lock.unlock()
        if let process = process, process.isRunning { process.terminate() }
    }
}

/// One browser, one immutable SSH endpoint. Ask OpenSSH to resolve Include,
/// Match, ProxyJump and ProxyCommand; never parse or rewrite the user's files.
final class SSHListingTransport {
    private let lock = NSLock()
    private var shouldShare: Bool?
    private var current: Channel?

    func channel(for arguments: [String]) -> Channel? {
        lock.lock()
        defer { lock.unlock() }
        if shouldShare == nil { shouldShare = Self.needsChannel(arguments) }
        guard shouldShare == true else { return nil }
        if current == nil { current = Channel() }
        return current
    }

    func retire(_ channel: Channel) {
        lock.lock()
        defer { lock.unlock() }
        if current === channel { current = nil }
    }

    private static func needsChannel(_ arguments: [String]) -> Bool {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        proc.arguments = ["-G"] + arguments
        proc.standardInput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        let pipe = Pipe()
        proc.standardOutput = pipe
        do { try proc.run() } catch { return false }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else { return false }
        var proxy = false
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            // If a master is already configured, its ownership stays with the user.
            if line.hasPrefix("controlpath ") { return false }
            if line.hasPrefix("proxycommand ") || line.hasPrefix("proxyjump ") { proxy = true }
        }
        return proxy
    }

    final class Channel {
        private let path: String

        init?() {
            let folder = FileManager.default.temporaryDirectory
            var info = stat()
            // OpenSSH needs room for its temporary suffix in sockaddr_un.sun_path.
            // Fall back to normal SSH if the system temp folder is unsuitable.
            let socket = folder.appendingPathComponent("df-" + UUID().uuidString.prefix(18)).path
            guard stat(folder.path, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o022 == 0,
                  socket.utf8.count <= 84, !socket.contains("%") else { return nil }
            path = socket
        }

        var hasSocket: Bool { FileManager.default.fileExists(atPath: path) }

        var options: [String] {
            ["-S", path, "-o", "ControlMaster=auto", "-o", "ControlPersist=60",
             "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=2"]
        }

        deinit {
            let socket = path
            DispatchQueue.global(qos: .utility).async {
                // -O exit talks only to our private control socket. No network
                // login, user config or shell invocation is involved.
                guard FileManager.default.fileExists(atPath: socket) else { return }
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
                proc.arguments = ["-F", "/dev/null", "-S", socket, "-O", "exit", "localhost"]
                proc.standardInput = FileHandle.nullDevice
                proc.standardOutput = FileHandle.nullDevice
                proc.standardError = FileHandle.nullDevice
                try? proc.run()
            }
        }
    }
}
