import AppKit
import QuickLookThumbnailing
import UniformTypeIdentifiers

/// Asynchronous file-icon and QuickLook-thumbnail provider with an in-memory
/// bitmap cache. The public API is fully main-thread — `draw(_:)` can call
/// `icon(for:side:wantThumbnail:)` without any synchronous disk or
/// LaunchServices work; it gets either a cached bitmap or a generic placeholder
/// immediately, while real resolution happens on a background queue and
/// invalidates the row via `onReady`.
@MainActor
final class FileIconProvider {

    // MARK: - Public interface

    /// Called on the **main thread** with the file path whenever its icon or
    /// thumbnail finished loading and the cache was updated.
    var onReady: ((String) -> Void)?

    /// Returns the cached bitmap for `item` at `side × side` points, or a
    /// generic placeholder if nothing is cached yet. When a miss occurs the
    /// real icon (and optionally a QuickLook thumbnail) is resolved in the
    /// background; `onReady(path)` is called on the main thread when done.
    ///
    /// - Never blocks on disk, LaunchServices, or QL.
    /// - Caller draws `..` independently, without requesting a file icon.
    func icon(for item: FileItem, side: CGFloat, wantThumbnail: Bool) -> NSImage {
        let key = cacheKey(item: item, side: side, thumbnail: wantThumbnail && !item.isDirectory)
        if let cached = cache[key] { return cached }

        // Cache miss: return the generic placeholder immediately…
        let placeholder = genericPlaceholder(side: side, isSymlink: item.isSymlink)

        // …and enqueue background resolution if not already pending / running.
        if !pending.contains(key) {
            pending.insert(key)
            enqueue(item: item, side: side, wantThumbnail: wantThumbnail, key: key)
        }
        return placeholder
    }

    /// Enqueues icon resolution for the given items (e.g. the visible rows).
    /// Items already cached or pending are silently skipped.
    func prefetch(_ items: [FileItem], side: CGFloat, thumbnails: Bool) {
        for item in items where item.name != ".." {
            let key = cacheKey(item: item, side: side, thumbnail: thumbnails && !item.isDirectory)
            guard cache[key] == nil, !pending.contains(key) else { continue }
            pending.insert(key)
            enqueue(item: item, side: side, wantThumbnail: thumbnails, key: key)
        }
    }

    /// Drops not-yet-started operations whose path is not in `keepPaths`.
    /// Operations that are already executing are left to finish.
    func cancelOffscreen(keepPaths: Set<String>) {
        // Cancel queued (not-yet-started) operations whose path is not wanted.
        // Only per-path (thumbnail) work is cancelled: an extension-keyed icon
        // serves many rows, so its representative path being offscreen is fine.
        let ops = queue.operations.compactMap { $0 as? IconOperation }
        for op in ops where !op.key.hasPrefix("ext:") && !keepPaths.contains(op.path) {
            op.cancel()
            pending.remove(op.key)
        }
    }

    /// Empties the icon/thumbnail cache. Pending operations are cancelled.
    /// The next `icon(for:)` call will enqueue fresh resolution.
    func clear() {
        queue.cancelAllOperations()
        pending.removeAll()
        cache.removeAll(keepingCapacity: true)
        // Keep placeholderCache — those are generic and never stale.
    }

    /// Drops cached bitmaps whose path is not in `keepPaths`, keeping the icons
    /// of files that are still listed. Called on every directory (re)load: a
    /// same-directory refresh (focus-regain, DirectoryWatcher fire, sort/filter)
    /// then keeps every still-present file's icon — no placeholder flash and no
    /// wasteful re-resolution — while navigating to a different listing still
    /// drops the old directory's icons so the cache stays bounded.
    ///
    /// Trade-off: a file whose content changes in place (same path) keeps its
    /// cached thumbnail until the next navigation. Acceptable — the alternative
    /// (wiping the whole cache on every reload) reloaded every icon on every
    /// focus change. Running background ops are left to finish; any that write a
    /// no-longer-listed path are pruned by the next call.
    func retainCached(paths keepPaths: Set<String>) {
        guard !cache.isEmpty else { return }
        cache = cache.filter { key, _ in
            // Extension-shared icon bitmaps ("ext:…") are tiny, directory-agnostic
            // and never stale — always kept.
            if key.hasPrefix("ext:") { return true }
            // Thumbnail key is "path|<side>"; the path is everything before the last "|".
            guard let sep = key.lastIndex(of: "|") else { return false }
            return keepPaths.contains(String(key[key.startIndex..<sep]))
        }
    }

    // MARK: - Private state

    /// Path+side keyed bitmap cache. All reads and writes on the main thread.
    private var cache: [String: NSImage] = [:]

    /// Keys for which a background operation is already pending or running.
    private var pending: Set<String> = []

    /// Generic placeholders indexed by side length and link identity.
    private var placeholderCache: [String: NSImage] = [:]

    /// Background operation queue — at most 4 resolutions run concurrently.
    private let queue: OperationQueue = {
        let q = OperationQueue()
        q.name = "FileIconProvider.resolution"
        q.maxConcurrentOperationCount = 4
        return q
    }()

    // MARK: - Helpers

    /// Small file icons are keyed by lowercase extension — every ".txt" shares one
    /// bitmap. A 100k-file directory would otherwise run 100k NSWorkspace
    /// resolutions and cache 100k bitmaps (hundreds of MB and minutes of callback
    /// churn); by extension it's a handful of each. Directories share one folder
    /// icon. QuickLook thumbnails stay per-path ("path|side") — they show content.
    private func cacheKey(item: FileItem, side: CGFloat, thumbnail: Bool) -> String {
        // Keep the link variant after the last pipe so per-path pruning still
        // extracts the original path, and ordinary entries never inherit a badge.
        let variant = "\(Int(side))\(item.isSymlink ? ":link" : "")"
        if thumbnail { return "\(item.path)|\(variant)" }
        if item.isDirectory {
            // Bundles are directories with their own icon, so they can't share
            // the one folder bitmap — key them per path like thumbnails do.
            return FileItem.isPackageFileName(item.name)
                ? "\(item.path)|\(variant)"
                : "ext:/dir|\(variant)"
        }
        return "ext:\((item.name as NSString).pathExtension.lowercased())|\(variant)"
    }

    /// Returns (and memoises) a generic placeholder at the requested size.
    private func genericPlaceholder(side: CGFloat, isSymlink: Bool) -> NSImage {
        let key = "\(side):\(isSymlink)"
        if let existing = placeholderCache[key] { return existing }
        let raw = NSWorkspace.shared.icon(for: .data)
        let placeholder = fileIconResized(raw, to: side, symlinkBadge: isSymlink)
        placeholderCache[key] = placeholder
        return placeholder
    }

    /// Schedules a background `IconOperation` for `item`.
    private func enqueue(item: FileItem, side: CGFloat, wantThumbnail: Bool, key: String) {
        let op = IconOperation(item: item, side: side, wantThumbnail: wantThumbnail, key: key)
        op.onComplete = { [weak self] path, image in
            // Already on main thread (IconOperation hops back).
            guard let self else { return }
            self.pending.remove(key)
            self.cache[key] = image
            self.onReady?(path)
        }
        queue.addOperation(op)
    }

}

// MARK: - Shared utility (nonisolated — safe to call from any thread)

/// Renders `source` into a fixed `side × side` bitmap.
/// Marked nonisolated so it can be called both from @MainActor code and from
/// background `Operation.main()` without a concurrency error.
func fileIconResized(_ source: NSImage, to side: CGFloat, preserveAspectRatio: Bool = false,
                     symlinkBadge: Bool = false) -> NSImage {
    let size = NSSize(width: side, height: side)
    // Flatten to a CGImage first (definite top-left orientation). System icons —
    // folders in particular — are returned as flip-sensitive images that bake in
    // upside-down when drawn straight into an NSImage focus, so the cached bitmap
    // ended up inverted in our flipped list view. A CGImage-backed bitmap is a
    // plain top-left bitmap that draws uprightly (with respectFlipped at the call
    // site) the same way for every icon type.
    var rect = NSRect(origin: .zero, size: size)
    let img = NSImage(size: size)
    var destination = rect
    if preserveAspectRatio, source.size.width > 0, source.size.height > 0 {
        let scale = min(side / source.size.width, side / source.size.height)
        let fitted = NSSize(width: source.size.width * scale, height: source.size.height * scale)
        destination = NSRect(x: (side - fitted.width) / 2, y: (side - fitted.height) / 2,
                             width: fitted.width, height: fitted.height)
    }
    img.lockFocus()
    NSGraphicsContext.current?.imageInterpolation = .high
    if let cg = source.cgImage(forProposedRect: &rect, context: NSGraphicsContext.current, hints: nil) {
        NSImage(cgImage: cg, size: size).draw(in: destination, from: .zero, operation: .sourceOver, fraction: 1.0)
    } else {
        source.draw(in: destination, from: .zero, operation: .sourceOver, fraction: 1.0)
    }
    if symlinkBadge {
        // A fixed white backing and black arrow remain legible on light/dark
        // rows and content thumbnails. Draw in unflipped image coordinates.
        let badgeSide = min(side, max(9, side * 0.42))
        let badgeRect = NSRect(x: 0, y: 0, width: badgeSide, height: badgeSide)
        let backing = NSBezierPath(roundedRect: badgeRect.insetBy(dx: 0.5, dy: 0.5),
                                   xRadius: 1.5, yRadius: 1.5)
        NSColor.white.setFill()
        backing.fill()
        NSColor.black.withAlphaComponent(0.55).setStroke()
        backing.lineWidth = 0.6
        backing.stroke()
        let arrow = NSBezierPath()
        func point(_ x: CGFloat, _ y: CGFloat) -> NSPoint {
            NSPoint(x: x * badgeSide, y: y * badgeSide)
        }
        arrow.move(to: point(0.18, 0.18))
        arrow.line(to: point(0.18, 0.43))
        arrow.curve(to: point(0.43, 0.68), controlPoint1: point(0.18, 0.60),
                    controlPoint2: point(0.26, 0.68))
        arrow.line(to: point(0.60, 0.68))
        arrow.line(to: point(0.60, 0.86))
        arrow.line(to: point(0.88, 0.59))
        arrow.line(to: point(0.60, 0.32))
        arrow.line(to: point(0.60, 0.50))
        arrow.line(to: point(0.43, 0.50))
        arrow.curve(to: point(0.35, 0.42), controlPoint1: point(0.37, 0.50),
                    controlPoint2: point(0.35, 0.48))
        arrow.line(to: point(0.35, 0.18))
        arrow.close()
        NSColor.black.setFill()
        arrow.fill()
    }
    img.unlockFocus()
    return img
}

// MARK: - IconOperation

/// A cancellable `Operation` that resolves one file's icon (or QuickLook
/// thumbnail) off the main thread, then delivers the result to the main thread.
private final class IconOperation: Operation, @unchecked Sendable {

    let path: String
    let side: CGFloat
    /// The cache key this operation resolves ("ext:…" = extension-shared icon).
    let key: String
    private let item: FileItem
    private let wantThumbnail: Bool

    /// Called on the **main thread** with (path, resized image).
    var onComplete: ((String, NSImage) -> Void)?

    init(item: FileItem, side: CGFloat, wantThumbnail: Bool, key: String) {
        self.item = item
        self.path = item.path
        self.side = side
        self.wantThumbnail = wantThumbnail
        self.key = key
    }

    override func main() {
        guard !isCancelled else { return }

        if wantThumbnail && !item.isDirectory {
            resolveThumbnail()
        } else {
            resolveWorkspaceIcon()
        }
    }

    // MARK: Workspace icon (synchronous off-main)

    private func resolveWorkspaceIcon() {
        guard !isCancelled else { return }
        let raw: NSImage
        let fm = FileManager.default
        if item.isDirectory && !FileItem.isPackageFileName(item.name) {
            // Plain directories share one extension-keyed bitmap — use the generic
            // folder icon rather than baking one directory's custom icon into it.
            raw = NSWorkspace.shared.icon(for: .folder)
        } else if fm.fileExists(atPath: path) {
            // NSWorkspace.icon(forFile:) is documented to be safe off main in
            // macOS 10.6+.
            // Resolve the target before asking Workspace so its native alias
            // badge is not combined with our consistent local/remote badge.
            let iconPath = item.isSymlink ? URL(fileURLWithPath: path).resolvingSymlinksInPath().path : path
            raw = NSWorkspace.shared.icon(forFile: iconPath)
        } else {
            // Remote and archive paths do not exist on the local filesystem.
            // Resolve their registered type icon without downloading the file;
            // otherwise one generic result is cached for the entire extension.
            let ext = (item.name as NSString).pathExtension.lowercased()
            raw = NSWorkspace.shared.icon(for: UTType(filenameExtension: ext) ?? .data)
        }
        guard !isCancelled else { return }
        deliver(raw)
    }

    // MARK: QuickLook thumbnail (async API — we run it with a semaphore)

    private func resolveThumbnail() {
        guard FileManager.default.fileExists(atPath: path), !isCancelled else {
            resolveWorkspaceIcon()
            return
        }
        let url = URL(fileURLWithPath: path)
        let req = QLThumbnailGenerator.Request(
            fileAt: url,
            size: CGSize(width: side, height: side),
            scale: 2.0,
            representationTypes: .thumbnail
        )
        let semaphore = DispatchSemaphore(value: 0)
        var resolved: NSImage?
        QLThumbnailGenerator.shared.generateBestRepresentation(for: req) { rep, _ in
            resolved = rep?.nsImage
            semaphore.signal()
        }
        semaphore.wait()
        guard !isCancelled else { return }
        if let resolved {
            deliver(resolved)
        } else {
            resolveWorkspaceIcon()
        }
    }

    // MARK: Delivery

    private func deliver(_ image: NSImage) {
        let resized = fileIconResized(image, to: side, preserveAspectRatio: wantThumbnail,
                                     symlinkBadge: item.isSymlink)
        let capturedPath = path
        let capturedOnComplete = onComplete
        DispatchQueue.main.async {
            capturedOnComplete?(capturedPath, resized)
        }
    }
}
