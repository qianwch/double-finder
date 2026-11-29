import XCTest
@testable import double_finder

final class SFTPDirectoryListingTests: XCTestCase {
    func testSymlinkPermissionsDoNotImplyDirectory() {
        let output = """
        total 0
        drwxr-xr-x 2 ubuntu ubuntu 4096 2026-11-29 11:58 packaging
        -rwxr-xr-x 1 ubuntu ubuntu 12 2026-11-29 11:58 real.sh
        lrwxrwxrwx 1 ubuntu ubuntu 7 2026-11-29 11:58 build-artifacts-rpm.sh -> real.sh
        lrwxrwxrwx 1 ubuntu ubuntu 8 2026-11-29 11:58 broken -> missing/
        lrwxrwxrwx 1 ubuntu ubuntu 4 2026-11-29 11:58 loop -> loop
        """
        let items = SFTPFS.parseLsOutput(output, remotePath: "/home/ubuntu")
        XCTAssertEqual(items.map(\.name), ["packaging", "real.sh", "build-artifacts-rpm.sh", "broken", "loop"])
        XCTAssertEqual(items.map(\.isDirectory), [true, false, false, false, false])
        XCTAssertEqual(items.map(\.isSymlink), [false, false, true, true, true])
        XCTAssertEqual(items[2].path, "/home/ubuntu/build-artifacts-rpm.sh")
    }

    func testDirectoryLinksRequireResolvedTargetType() {
        let output = """
        lrwxrwxrwx 1 ubuntu ubuntu 4 2026-11-29 11:58 folder link -> data
        lrwxrwxrwx 1 ubuntu ubuntu 8 2026-11-29 11:58 broken -> missing/
        lrwxrwxrwx 1 ubuntu ubuntu 4 2026-11-29 11:58 chain -> folder link
        """ + "\n\0folder link\0chain\0"
        let items = SFTPFS.parseDirectoryListing(output, remotePath: "/")
        XCTAssertEqual(items.map(\.isDirectory), [true, false, true])
        XCTAssertEqual(items.map(\.isSymlink), [true, true, true])
        XCTAssertEqual(items.map(\.path), ["/folder link", "/broken", "/chain"])
        XCTAssertTrue(SFTPFS.parseDirectoryListing("\0", remotePath: "/").isEmpty)
    }

    /// Execute the production remote command locally with GNU ls (the same ls
    /// dialect already required by SFTP). No server, credentials or UI needed.
    func testListingCommandResolvesRealSymlinksAndRejectsFiles() throws {
        let fm = FileManager.default
        guard let gnuLS = ["/opt/homebrew/bin/gls", "/usr/local/bin/gls"]
            .first(where: { fm.isExecutableFile(atPath: $0) }) else {
            throw XCTSkip("Install GNU ls to run the local SFTP shell integration test")
        }
        let root = fm.temporaryDirectory.appendingPathComponent("df-sftp-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let bin = root.appendingPathComponent("bin")
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: bin.appendingPathComponent("ls").path, withDestinationPath: gnuLS)
        let directory = root.appendingPathComponent("space ' $HOME `uname` 中文")
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("script".utf8).write(to: directory.appendingPathComponent("real.sh"))
        try fm.createDirectory(at: directory.appendingPathComponent("data"), withIntermediateDirectories: true)
        let targets = ["build-artifacts-rpm.sh": "real.sh", "folder link": "data",
                       ".hidden": "data", "..hidden": "data", "chain": "folder link",
                       "broken": "missing/", "loop": "loop"]
        for (name, target) in targets {
            try fm.createSymbolicLink(atPath: directory.appendingPathComponent(name).path,
                                      withDestinationPath: target)
        }
        func list(_ path: String, shell: String = "/bin/sh") throws -> (Int32, String) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: shell)
            process.arguments = (shell == "/bin/zsh" ? ["-f"] : [])
                + ["-c", SFTPFS.directoryListingCommand(path)]
            process.environment = ["PATH": bin.path + ":/usr/bin:/bin", "QUOTING_STYLE": "shell-escape"]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, String(decoding: data, as: UTF8.self))
        }
        let (status, output) = try list(directory.path)
        XCTAssertEqual(status, 0)
        let items = SFTPFS.parseDirectoryListing(output, remotePath: directory.path)
        XCTAssertEqual(Set(items.map(\.name)), Set(targets.keys).union(["data", "real.sh"]))
        XCTAssertEqual(Set(items.filter(\.isDirectory).map(\.name)),
                       ["data", "folder link", ".hidden", "..hidden", "chain"])
        XCTAssertEqual(Set(items.filter(\.isSymlink).map(\.name)), Set(targets.keys))
        XCTAssertEqual(items.first(where: { $0.name == "build-artifacts-rpm.sh" })?.size, 7)

        let (zshStatus, zshOutput) = try list(directory.path, shell: "/bin/zsh")
        XCTAssertEqual(zshStatus, 0, "SSH users with zsh must not fail on unmatched hidden-entry globs")
        XCTAssertEqual(Set(SFTPFS.parseDirectoryListing(zshOutput, remotePath: directory.path)
            .filter(\.isDirectory).map(\.name)), ["data", "folder link", ".hidden", "..hidden", "chain"])
        let (emptyZshStatus, emptyZshOutput) = try list(directory.appendingPathComponent("data").path,
                                                       shell: "/bin/zsh")
        XCTAssertEqual(emptyZshStatus, 0, "Empty directories must also work with zsh's NOMATCH default")
        XCTAssertTrue(SFTPFS.parseDirectoryListing(emptyZshOutput, remotePath: "/data").isEmpty)

        let (linkStatus, linkOutput) = try list(directory.appendingPathComponent("folder link").path)
        XCTAssertEqual(linkStatus, 0)
        XCTAssertTrue(SFTPFS.parseDirectoryListing(linkOutput, remotePath: "/link").isEmpty)
        let (fileStatus, _) = try list(directory.appendingPathComponent("build-artifacts-rpm.sh").path)
        XCTAssertNotEqual(fileStatus, 0, "A file must never be parsed as its own child listing")
    }
}
