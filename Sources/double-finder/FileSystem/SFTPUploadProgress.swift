import Foundation
import Darwin

/// OpenSSH emits a status followed by the acknowledged write's id, payload length
/// and offset at debug level 3. Count the payload once, even for out-of-order ACKs.
struct SFTPUploadProgress {
    private static let prefixes = ["/usr/bin/scp: debug3: ", "scp: debug3: ", "debug3: "]
    private var writeSucceeded = false

    mutating func read(from reader: FileHandle, process: Process, report: (Int64) -> Void) {
        var pending = Data()
        var fd = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
        while true {
            // Drain buffered records after exit. An SSH control master or proxy
            // may inherit stderr, so waiting for EOF alone can outlive scp.
            let running = process.isRunning
            let ready = poll(&fd, 1, running ? 250 : 0)
            if (ready == 0 && running) || (ready < 0 && errno == EINTR) { continue }
            guard ready > 0, fd.revents & Int16(POLLIN | POLLHUP) != 0 else { break }
            let chunk = reader.availableData
            guard !chunk.isEmpty else { break }
            pending.append(chunk)
            while let newline = pending.firstIndex(of: 0x0a) {
                let line = String(decoding: pending[..<newline], as: UTF8.self)
                let record = line.last == "\r" ? line.dropLast() : line[...]
                if let bytes = acknowledgedBytes(in: record) { report(bytes) }
                pending.removeSubrange(...newline)
            }
        }
    }

    mutating func acknowledgedBytes(in line: Substring) -> Int64? {
        guard let prefix = Self.prefixes.first(where: { line.hasPrefix($0) }) else { return nil }
        let message = line.dropFirst(prefix.count)
        if message.hasPrefix("SSH2_FXP_STATUS ") {
            writeSucceeded = message == "SSH2_FXP_STATUS 0"
            return nil
        }
        let ack = "In write loop, ack for "
        guard writeSucceeded, message.hasPrefix(ack) else { return nil }
        writeSucceeded = false
        let fields = message.dropFirst(ack.count).split(separator: " ")
        guard fields.count == 5, UInt32(fields[0]) != nil,
              let bytes = Int64(fields[1]), bytes > 0, fields[2] == "bytes",
              fields[3] == "at", UInt64(fields[4]) != nil else { return nil }
        return bytes
    }

    /// scp -r dereferences links. Count each path (including repeated links to
    /// one file) while letting fts detect ancestor cycles. Runs off the UI thread.
    static func totalSize(of paths: [String], shouldCancel: () -> Bool) -> Int64 {
        var total: Int64 = 0
        for path in paths {
            guard !shouldCancel(), let name = strdup(path) else { return 0 }
            defer { free(name) }
            guard let tree = fts_open([name, nil], FTS_LOGICAL | FTS_NOCHDIR, nil) else { return 0 }
            defer { fts_close(tree) }
            while let entry = fts_read(tree) {
                if shouldCancel() { return 0 }
                switch Int32(entry.pointee.fts_info) {
                case FTS_F:
                    let sum = total.addingReportingOverflow(entry.pointee.fts_statp.pointee.st_size)
                    guard !sum.overflow else { return 0 }
                    total = sum.partialValue
                case FTS_ERR, FTS_DNR, FTS_NS, FTS_DC:
                    return 0
                default: break
                }
            }
        }
        return total
    }
}
