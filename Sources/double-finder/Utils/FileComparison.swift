import Foundation

enum FileComparison {
    struct Selection {
        let side: PanelSide
        let item: FileItem
    }

    /// Each input keeps the filesystem that owned its row when the user invoked Compare.
    struct Input {
        let request: FileContentRequest
        let fs: VirtualFS?
        var sourceLabel: String? = nil

        var displayPath: String {
            guard let sourceLabel else { return request.reference.path }
            return sourceLabel + " · " + request.reference.path
        }

        fileprivate func localURL(in directory: URL) async throws -> URL {
            guard let fs else { return URL(fileURLWithPath: request.reference.path) }
            return try await FileContentService(rootDirectory: directory)
                .materialize(request, using: fs, mode: .temporary)
        }
    }

    struct Text {
        let lines: [String]
        private let syntax: SyntaxHighlighter.LineIndex?
        var hasSyntax: Bool { syntax != nil }

        init(lines: [String], fileExtension: String) {
            self.lines = lines
            syntax = LanguageSpec.language(forExtension: fileExtension).map {
                SyntaxHighlighter.LineIndex(lines: lines, spec: $0)
            }
        }

        func tokens(at index: Int) -> [SyntaxHighlighter.Token] {
            syntax?.tokens(for: lines[index], at: index) ?? []
        }
    }

    enum Result {
        case text(left: Text, right: Text, rows: [DiffEngine.Row])
        case bytes(identical: Bool, limitedText: Bool)
    }

    static func pair(left: [FileItem], right: [FileItem], active: PanelSide,
                     sameName: () -> FileItem?) -> (Selection, Selection)? {
        let activeFiles = (active == .left ? left : right).filter { !$0.isDirectory }
        guard let first = activeFiles.first else { return nil }
        let source = Selection(side: active, item: first)
        if activeFiles.count >= 2 {
            return (source, Selection(side: active, item: activeFiles[1]))
        }
        let opposite = active == .left ? right : left
        guard opposite.count <= 1 else { return nil }
        let chosen = opposite.first.flatMap { $0.isDirectory ? nil : $0 } ?? sameName()
        guard let chosen, !chosen.isDirectory else { return nil }
        let target = Selection(side: active == .left ? .right : .left, item: chosen)
        return active == .left ? (source, target) : (target, source)
    }

    static func compare(left: Input, right: Input) async throws -> Result {
        // Scope temporary copies to this comparison, including concurrent comparisons
        // of the same endpoint. Local files are opened directly.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("df-compare-" + UUID().uuidString)
        defer { if left.fs != nil || right.fs != nil { try? FileManager.default.removeItem(at: root) } }
        let a = try await left.localURL(in: root.appendingPathComponent("left"))
        try Task.checkCancellation()
        let b = try await right.localURL(in: root.appendingPathComponent("right"))
        return try read(left: a, right: b)
    }

    private static let binaryExtensions = ViewerModeChooser.previewExtensions
        .subtracting(["svg", "rtf"]).union(["bin", "dmg", "iso", "exe", "dylib", "zip", "7z", "rar", "gz"])

    private static func openRegularFile(_ url: URL) throws -> FileHandle {
        let resolved = url.resolvingSymlinksInPath()
        guard try resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: url.path])
        }
        return try FileHandle(forReadingFrom: resolved)
    }

    /// Fill a chunk even if the underlying volume returns a short read.
    private static func chunk(_ file: FileHandle, count: Int) throws -> Data {
        var result = Data()
        while result.count < count {
            try Task.checkCancellation()
            guard let part = try file.read(upToCount: min(1 << 20, count - result.count)), !part.isEmpty else { break }
            result.append(part)
        }
        return result
    }

    /// Recognize Unicode before looking for binary control bytes. BOM-less
    /// UTF-16 ASCII text commonly has a zero byte on just one side of each pair.
    private static func unicodeEncoding(_ data: Data) -> String.Encoding? {
        if data.starts(with: [0xff, 0xfe, 0, 0]) || data.starts(with: [0, 0, 0xfe, 0xff]) { return .utf32 }
        if data.starts(with: [0xff, 0xfe]) || data.starts(with: [0xfe, 0xff]) { return .utf16 }
        let sample = data.prefix(512)
        let pairs = sample.count / 2
        guard pairs >= 4 else { return nil }
        var evenZeros = 0, oddZeros = 0
        for i in 0..<pairs {
            let a = sample[i * 2], b = sample[i * 2 + 1]
            // Only printable ASCII or whitespace is evidence of a text code unit.
            if a == 0 && (b == 9 || b == 10 || b == 13 || (32...126).contains(b)) { evenZeros += 1 }
            if b == 0 && (a == 9 || a == 10 || a == 13 || (32...126).contains(a)) { oddZeros += 1 }
        }
        if oddZeros > pairs / 2 && evenZeros == 0 { return .utf16LittleEndian }
        if evenZeros > pairs / 2 && oddZeros == 0 { return .utf16BigEndian }
        return nil
    }

    private static func binary(_ data: Data, url: URL) -> Bool {
        if binaryExtensions.contains(url.pathExtension.lowercased()) || data.starts(with: "%PDF-".utf8) { return true }
        if unicodeEncoding(data) != nil { return false }
        return data.contains { $0 < 9 || (14...26).contains($0) || (28...31).contains($0) }
    }

    /// Text files keep an in-memory alignment budget. Other files, including
    /// oversized text, get an exact bounded-memory result for any file size.
    static func read(left: URL, right: URL, textLimit: Int = 32 << 20) throws -> Result {
        try Task.checkCancellation()
        let a = try openRegularFile(left)
        defer { try? a.close() }
        let b = try openRegularFile(right)
        defer { try? b.close() }
        let aSize = try a.seekToEnd(), bSize = try b.seekToEnd()
        try a.seek(toOffset: 0)
        try b.seek(toOffset: 0)
        let sampleSize = 64 << 10
        let aHead = try chunk(a, count: sampleSize), bHead = try chunk(b, count: sampleSize)
        let isBinary = binary(aHead, url: left) || binary(bHead, url: right)
        if !isBinary && max(aSize, bSize) <= UInt64(textLimit) {
            let aData = aHead + (try chunk(a, count: max(0, textLimit + 1 - aHead.count)))
            let bData = bHead + (try chunk(b, count: max(0, textLimit + 1 - bHead.count)))
            if max(aData.count, bData.count) <= textLimit {
                if binary(aData, url: left) || binary(bData, url: right) {
                    return .bytes(identical: aData == bData, limitedText: false)
                }
                if let aLines = lines(aData), let bLines = lines(bData) {
                    try Task.checkCancellation()
                    return .text(left: Text(lines: aLines, fileExtension: left.pathExtension),
                                 right: Text(lines: bLines, fileExtension: right.pathExtension),
                                 rows: DiffEngine.diff(left: aLines, right: bLines))
                }
                return .bytes(identical: aData == bData, limitedText: true)
            }
            // The files grew after the size check.
            try a.seek(toOffset: UInt64(aHead.count))
            try b.seek(toOffset: UInt64(bHead.count))
        }
        guard aSize == bSize, aHead == bHead else { return .bytes(identical: false, limitedText: !isBinary) }
        while true {
            let x = try chunk(a, count: 1 << 20), y = try chunk(b, count: 1 << 20)
            if x != y { return .bytes(identical: false, limitedText: !isBinary) }
            if x.isEmpty { return .bytes(identical: true, limitedText: !isBinary) }
        }
    }

    private static func lines(_ data: Data) -> [String]? {
        let text: String?
        if let unicode = unicodeEncoding(data) {
            text = String(data: data, encoding: unicode)
        } else if let utf8 = String(data: data, encoding: .utf8) {
            text = utf8
        } else {
            text = String(data: data, encoding: EncodingDetector.detect(sample: data.prefix(64 << 10)))
        }
        guard let text else { return nil }
        let content = text.first == "\u{feff}" ? text.dropFirst() : text[...]
        if content.isEmpty { return [] }
        // A final newline leaves a visible empty line. Swift treats CRLF as one Character.
        let limit = 250_000
        let lines = content.split(maxSplits: limit, omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        return lines.count <= limit ? lines.map(String.init) : nil
    }
}
