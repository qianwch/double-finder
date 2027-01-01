import Foundation

/// Only known metadata and transient files are excluded from new archives.
/// Ordinary dotfiles, project directories and user backups belong in the pack.
enum PackExclusions {
    private static let metadata: Set<String> = [
        ".ds_store", "__macosx", "icon\r", ".localized", ".lsoverride",
        ".spotlight-v100", ".fseventsd", ".trashes", ".trash", ".temporaryitems",
        ".documentrevisions-v100", ".volumeicon.icns", ".metadata_never_index",
        ".metadata_never_index_unless_rootfs", ".com.apple.timemachine.donotpresent",
        ".appledouble", ".appledb", ".appledesktop", ".apdisk",
        "thumbs.db", "ehthumbs.db", "ehthumbs_vista.db", "desktop.ini",
        "$recycle.bin", "system volume information",
    ]

    nonisolated static func ignores(name: String) -> Bool {
        if name.hasPrefix("._") || name.hasPrefix("~$") { return true }
        let key = name.lowercased()
        if key.hasPrefix(".~lock.") && key.hasSuffix("#") { return true }
        if key.hasPrefix("~") && key.hasSuffix(".tmp") { return true }
        if key.hasPrefix(".") && (key.hasSuffix(".swp") || key.hasSuffix(".swo")) { return true }
        return metadata.contains(key)
    }

    /// An expanded selection can name a file inside an excluded directory.
    nonisolated static func ignores(path: String) -> Bool {
        path.split(separator: "/").contains { ignores(name: String($0)) }
    }

    nonisolated static func includedSources(_ paths: [String]) -> [String] {
        paths.filter { !ignores(path: $0) }
    }
}

/// Default base name the Pack dialog starts with. TC names the archive after
/// the *source*: a single selected item keeps its own name (directories keep
/// their full name, files drop the extension), a multi-item selection takes the
/// source folder's name. Never the destination folder's name.
enum PackDefaultName {
    static func suggest(itemNames: [(name: String, isDirectory: Bool)], sourceDir: String) -> String {
        let base: String
        if itemNames.count == 1 {
            // `name` may carry a display path in search / branch listings.
            let leaf = (itemNames[0].name as NSString).lastPathComponent
            base = itemNames[0].isDirectory ? leaf : (leaf as NSString).deletingPathExtension
        } else {
            let leaf = (sourceDir as NSString).lastPathComponent
            base = (leaf == "/") ? "" : leaf
        }
        return base.isEmpty ? "archive" : base
    }
}

/// A format the Pack dialog can write: a built-in `ArchiveFormat` (libarchive /
/// 7-Zip engine) or a packer plugin that implements `create`.
enum PackFormat {
    case builtIn(ArchiveFormat)
    case plugin(PluginManager.RegisteredPacker)

    var fileExtension: String {
        switch self {
        case .builtIn(let f): return f.fileExtension
        case .plugin(let reg): return reg.extensionObject.fileExtensions.first ?? "bin"
        }
    }

    /// Popup title (built-ins are English source strings, translated at display
    /// time; plugin names come as-is).
    var displayName: String {
        switch self {
        case .builtIn(let f): return f.displayName
        case .plugin(let reg): return "\(reg.extensionObject.displayName) (.\(fileExtension))"
        }
    }

    var supportsEncryption: Bool {
        if case .builtIn(let f) = self { return f.supportsEncryption }
        return false
    }

    var supportsSplit: Bool {
        if case .builtIn(let f) = self { return f.supportsSplit }
        return false
    }

    /// Everything Pack offers right now: the built-ins, then plugin formats
    /// whose packer can create.
    @MainActor static var all: [PackFormat] {
        ArchiveFormat.allCases.map { .builtIn($0) }
            + PluginManager.shared.packers.filter { $0.extensionObject.canCreate }.map { .plugin($0) }
    }
}
