import AppKit

/// How the file list renders its rows (Total Commander's view modes).
enum FileViewMode: Int {
    case full = 0        // icon + name + size + date, comfortable rows
    case brief = 1       // name only, compact rows
    case thumbnails = 2  // large QuickLook thumbnails

    var next: FileViewMode { FileViewMode(rawValue: (rawValue + 1) % 3) ?? .full }
    var title: String {
        switch self {
        case .full: return "Full"
        case .brief: return "Brief"
        case .thumbnails: return "Thumbnails"
        }
    }
}

/// App-wide light/dark appearance choice. Empty raw value = follow the system.
enum AppAppearance: String, CaseIterable {
    case system = ""
    case light = "light"
    case dark = "dark"

    /// The AppKit appearance to force, or nil to follow the system.
    var appKitName: NSAppearance.Name? {
        switch self {
        case .system: return nil
        case .light:  return .aqua
        case .dark:   return .darkAqua
        }
    }
}

/// Persistent app-level toggles.
enum AppSettings {
    static var colorByType: Bool {
        get { UserDefaults.standard.object(forKey: "ColorByType") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "ColorByType") }
    }

    static func viewMode(for side: PanelSide, in defaults: UserDefaults = .standard) -> FileViewMode {
        if let raw = defaults.object(forKey: side.prefix + "ViewMode") as? Int,
           let mode = FileViewMode(rawValue: raw) {
            return mode
        }
        // Older versions stored one mode for both panels.
        return FileViewMode(rawValue: defaults.integer(forKey: "ViewMode")) ?? .full
    }

    static func setViewMode(_ mode: FileViewMode, for side: PanelSide, in defaults: UserDefaults = .standard) {
        defaults.set(mode.rawValue, forKey: side.prefix + "ViewMode")
    }

    /// Legacy shared value, retained as the fallback for a side without a setting.
    static var foldersFirst: Bool {
        get { UserDefaults.standard.object(forKey: "FoldersFirst") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "FoldersFirst") }
    }

    static func foldersFirst(for side: PanelSide, in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: side.prefix + "FoldersFirst") as? Bool
            ?? defaults.object(forKey: "FoldersFirst") as? Bool ?? true
    }

    static func setFoldersFirst(_ enabled: Bool, for side: PanelSide,
                                in defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: side.prefix + "FoldersFirst")
    }

    /// Which optional columns are shown (ids from FileColumnLayout.optionalColumns).
    static var visibleColumns: [String] {
        get { UserDefaults.standard.stringArray(forKey: "VisibleColumns") ?? ["size", "date"] }
        set { UserDefaults.standard.set(newValue, forKey: "VisibleColumns") }
    }

    /// App name used to open a terminal at the current folder (e.g. "Terminal", "iTerm").
    static var terminalApp: String {
        get { UserDefaults.standard.string(forKey: "TerminalApp") ?? "Terminal" }
        set { UserDefaults.standard.set(newValue, forKey: "TerminalApp") }
    }

    /// App name F4 uses to edit a file (e.g. "MacVim", "Visual Studio Code").
    /// Empty string ⇒ the system default app for the file type (NSWorkspace.open).
    static var editorApp: String {
        get { UserDefaults.standard.string(forKey: "EditorApp") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "EditorApp") }
    }

    /// Terminal/editor values are either a candidate name ("iTerm") or, for an
    /// app picked by hand, the full `.app` path. `open -a` accepts both.
    static func isAppPath(_ value: String) -> Bool { value.hasPrefix("/") }

    /// Name to show for a stored terminal/editor value.
    static func appDisplayName(_ value: String) -> String {
        isAppPath(value) ? ((value as NSString).lastPathComponent as NSString).deletingPathExtension : value
    }

    /// A hand-picked .app whose name is already a candidate is stored by name,
    /// so the popups/menus don't list "Terminal" twice.
    static func normalizedAppValue(_ path: String, candidates: [String]) -> String {
        let name = appDisplayName(path)
        return candidates.contains(name) ? name : path
    }

    /// Show the drive dropdown button on the left of each panel's path bar.
    static var showDriveDropdown: Bool {
        get { UserDefaults.standard.object(forKey: "ShowDriveDropdown") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "ShowDriveDropdown") }
    }

    /// Show the row of drive (volume) buttons above each panel.
    static var showDriveBar: Bool {
        get { UserDefaults.standard.object(forKey: "ShowDriveBar") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "ShowDriveBar") }
    }

    /// Show the command line between the panels and the function-key bar.
    /// When off, Cmd+L still reveals it for one command (see MainViewController).
    static var showCommandLine: Bool {
        get { UserDefaults.standard.object(forKey: "ShowCommandLine") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "ShowCommandLine") }
    }

    /// Show the F3–F8 button strip along the bottom. The function *keys* keep
    /// working when it is off — this hides the buttons only.
    static var showFunctionKeyBar: Bool {
        get { UserDefaults.standard.object(forKey: "ShowFunctionKeyBar") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "ShowFunctionKeyBar") }
    }

    /// Ask for confirmation before moving items to the Trash (⌘⌫). Off by default.
    static var confirmTrash: Bool {
        get { UserDefaults.standard.object(forKey: "ConfirmTrash") as? Bool ?? false }
        set { UserDefaults.standard.set(newValue, forKey: "ConfirmTrash") }
    }

    /// File-icon size (points) for the Full and Brief list views. Default 24.
    static var iconSize: Int {
        get { let v = UserDefaults.standard.integer(forKey: "IconSize"); return v == 0 ? 24 : v }
        set { UserDefaults.standard.set(newValue, forKey: "IconSize") }
    }

    // MARK: - File-list font

    /// File-list font family; empty = the system font.
    static var listFontName: String {
        get { UserDefaults.standard.string(forKey: "ListFontName") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "ListFontName") }
    }

    static let defaultListFontSize: CGFloat = 12

    /// Panel zoom slider range (icon size in points, 4pt steps).
    static let zoomIconMin = 16, zoomIconMax = 48, zoomIconStep = 4

    /// A tickless slider still uses the same discrete sizes as the old ticked one.
    nonisolated static func iconSize(forZoomSliderValue value: Double) -> Int {
        let clamped = min(Double(zoomIconMax), max(Double(zoomIconMin), value))
        let steps = ((clamped - Double(zoomIconMin)) / Double(zoomIconStep)).rounded()
        return zoomIconMin + Int(steps) * zoomIconStep
    }

    /// Font size the zoom slider pairs with an icon size: half the icon
    /// (24 → 12, the defaults), never below 9pt.
    static func fontSize(forIconSize icon: Int) -> CGFloat { max(9, (CGFloat(icon) / 2).rounded()) }

    // MARK: - Per-panel view size

    /// Settings ▸ Appearance "Panels change view size together". On (default):
    /// one shared icon/font size. Off: each panel keeps its own pair
    /// (Left/RightIconSize, Left/RightListFontSize), falling back to the shared
    /// values until its slider is moved.
    static var zoomLinked: Bool {
        get { UserDefaults.standard.object(forKey: "ZoomLinked") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "ZoomLinked") }
    }

    static func iconSize(for side: PanelSide) -> Int {
        if zoomLinked { return iconSize }
        let v = UserDefaults.standard.integer(forKey: side.prefix + "IconSize")
        return v > 0 ? v : iconSize
    }

    static func listFontSize(for side: PanelSide) -> CGFloat {
        if zoomLinked { return listFontSize }
        let v = UserDefaults.standard.double(forKey: side.prefix + "ListFontSize")
        return v > 0 ? CGFloat(v) : listFontSize
    }

    /// Slider write: shared values when linked, this side's pair otherwise.
    static func setViewZoom(icon: Int, side: PanelSide) {
        let font = fontSize(forIconSize: icon)
        if zoomLinked {
            iconSize = icon; listFontSize = font
        } else {
            UserDefaults.standard.set(icon, forKey: side.prefix + "IconSize")
            UserDefaults.standard.set(Double(font), forKey: side.prefix + "ListFontSize")
        }
    }

    /// Drops both panels' private sizes so they fall back to the shared values
    /// (Settings popups act as the global reset while sizes are independent).
    static func clearPanelZoom() {
        for side in [PanelSide.left, .right] {
            UserDefaults.standard.removeObject(forKey: side.prefix + "IconSize")
            UserDefaults.standard.removeObject(forKey: side.prefix + "ListFontSize")
        }
    }
    /// Sizes offered by the Settings popup.
    static let listFontSizes: [CGFloat] = [9, 10, 11, 12, 13, 14, 15, 16, 18, 20, 22, 24]

    /// File-list font size in points (name column; meta columns draw 1pt smaller).
    static var listFontSize: CGFloat {
        get {
            let v = UserDefaults.standard.double(forKey: "ListFontSize")
            return v > 0 ? CGFloat(v) : defaultListFontSize
        }
        set { UserDefaults.standard.set(Double(newValue), forKey: "ListFontSize") }
    }

    /// Resolves the configured list font. `delta` offsets the size, `monoDigits`
    /// asks for tabular figures (sizes/dates line up). Falls back to the system
    /// font when the family is gone, so a stale setting never blanks the list.
    static func listFont(size base: CGFloat? = nil, bold: Bool = false, delta: CGFloat = 0, monoDigits: Bool = false) -> NSFont {
        let size = max(6, (base ?? listFontSize) + delta)
        let family = listFontName
        if family.isEmpty {
            if monoDigits { return .monospacedDigitSystemFont(ofSize: size, weight: bold ? .bold : .regular) }
            return bold ? .boldSystemFont(ofSize: size) : .systemFont(ofSize: size)
        }
        let fm = NSFontManager.shared
        var font = fm.font(withFamily: family, traits: bold ? .boldFontMask : [], weight: bold ? 9 : 5, size: size)
            ?? NSFont(name: family, size: size)
            ?? (bold ? NSFont.boldSystemFont(ofSize: size) : NSFont.systemFont(ofSize: size))
        if monoDigits {
            let desc = font.fontDescriptor.addingAttributes([.featureSettings: [[
                NSFontDescriptor.FeatureKey.typeIdentifier: kNumberSpacingType,
                NSFontDescriptor.FeatureKey.selectorIdentifier: kMonospacedNumbersSelector]]])
            font = NSFont(descriptor: desc, size: size) ?? font
        }
        return font
    }

    /// Line height of a list font, for row-height and baseline math.
    static func lineHeight(of font: NSFont) -> CGFloat {
        ceil(font.ascender - font.descender + font.leading)
    }

    /// Light/dark appearance. Empty/absent = follow the system.
    static var appearance: AppAppearance {
        get { AppAppearance(rawValue: UserDefaults.standard.string(forKey: "Appearance") ?? "") ?? .system }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "Appearance") }
    }

    /// Apply the stored appearance to the whole app. nil = follow system.
    @MainActor static func applyAppearance() {
        if let name = appearance.appKitName {
            NSApp.appearance = NSAppearance(named: name)
        } else {
            NSApp.appearance = nil
        }
    }

    /// Active UI language. Empty string = follow system. Stored as Language.rawValue.
    static var language: Language {
        get { Language(rawValue: UserDefaults.standard.string(forKey: "Language") ?? "") ?? .system }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "Language") }
    }

    /// Per-column widths (id → CGFloat) persisted as [String: Double] in UserDefaults.
    /// Default: empty (each column falls back to its own default width).
    static var columnWidths: [String: CGFloat] {
        get {
            guard let raw = UserDefaults.standard.dictionary(forKey: "ColumnWidths") else { return [:] }
            var result: [String: CGFloat] = [:]
            for (k, v) in raw {
                if let d = v as? Double { result[k] = CGFloat(d) }
            }
            return result
        }
        set {
            var raw: [String: Double] = [:]
            for (k, v) in newValue { raw[k] = Double(v) }
            UserDefaults.standard.set(raw, forKey: "ColumnWidths")
        }
    }

    // MARK: - Per-type color persistence (per-appearance)

    private static func udKey(dark: Bool) -> String { dark ? "TypeColors.dark" : "TypeColors.light" }

    /// Read the custom color for a category in the given appearance, or nil if none is set.
    static func typeColor(for cat: TypeCategory, dark: Bool) -> NSColor? {
        guard let dict = UserDefaults.standard.dictionary(forKey: udKey(dark: dark)) as? [String: String],
              let hex = dict[cat.rawValue] else { return nil }
        return NSColor(hexString: hex)
    }

    /// Write (or clear) the custom color for a category in the given appearance.
    static func setTypeColor(_ color: NSColor?, for cat: TypeCategory, dark: Bool) {
        var dict = (UserDefaults.standard.dictionary(forKey: udKey(dark: dark)) as? [String: String]) ?? [:]
        if let color = color, let srgb = color.usingColorSpace(.sRGB) {
            dict[cat.rawValue] = srgb.hexString
        } else {
            dict.removeValue(forKey: cat.rawValue)
        }
        UserDefaults.standard.set(dict, forKey: udKey(dark: dark))
    }

    /// Remove all custom type colors for the given appearance, restoring defaults.
    static func resetTypeColors(dark: Bool) {
        UserDefaults.standard.removeObject(forKey: udKey(dark: dark))
    }

    // MARK: - Command line input box colors (per-appearance)

    private static func cmdLineKey(dark: Bool) -> String {
        dark ? "CommandLineColors.dark" : "CommandLineColors.light"
    }

    /// The user's colour for one part of the command line input box, or nil to
    /// use the built-in tint (`CommandLineColorRole.defaultColor`).
    static func commandLineColor(_ role: CommandLineColorRole, dark: Bool) -> NSColor? {
        guard let dict = UserDefaults.standard.dictionary(forKey: cmdLineKey(dark: dark)) as? [String: String],
              let hex = dict[role.rawValue] else { return nil }
        return NSColor(hexString: hex)
    }

    /// Writes (nil clears) one part's colour for the given appearance.
    static func setCommandLineColor(_ color: NSColor?, for role: CommandLineColorRole, dark: Bool) {
        var dict = (UserDefaults.standard.dictionary(forKey: cmdLineKey(dark: dark)) as? [String: String]) ?? [:]
        if let color = color, let srgb = color.usingColorSpace(.sRGB) {
            dict[role.rawValue] = srgb.hexString
        } else {
            dict.removeValue(forKey: role.rawValue)
        }
        UserDefaults.standard.set(dict, forKey: cmdLineKey(dark: dark))
    }

    /// Drops every custom command line colour for the given appearance.
    static func resetCommandLineColors(dark: Bool) {
        UserDefaults.standard.removeObject(forKey: cmdLineKey(dark: dark))
    }

    // MARK: - Auto-update (Settings ▸ Updates)

    /// Automatically check GitHub Releases for a newer version. Default on.
    static var autoUpdateEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "AutoUpdateEnabled") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "AutoUpdateEnabled") }
    }

    /// How often to check, in days. Default 1 (once per day).
    static var autoUpdateIntervalDays: Int {
        get { (UserDefaults.standard.object(forKey: "AutoUpdateIntervalDays") as? Int) ?? 1 }
        set { UserDefaults.standard.set(newValue, forKey: "AutoUpdateIntervalDays") }
    }

    /// When the last automatic check ran; nil if never (always due).
    static var autoUpdateLastCheckedAt: Date? {
        get {
            let v = UserDefaults.standard.double(forKey: "AutoUpdateLastCheckedAt")
            return v > 0 ? Date(timeIntervalSince1970: v) : nil
        }
        set { UserDefaults.standard.set(newValue?.timeIntervalSince1970 ?? 0, forKey: "AutoUpdateLastCheckedAt") }
    }
}

// MARK: - CommandLineColorRole

/// The three parts of the command line input box a user can recolour.
/// The built-in values are *tints over the bar* rather than solid colours, so
/// they invert with the appearance; a user's pick is always solid.
enum CommandLineColorRole: String, CaseIterable {
    case fill
    case border
    case focusBorder

    /// English source string (also the translation key) for the settings label.
    var titleKey: String {
        switch self {
        case .fill: return "Fill"
        case .border: return "Border"
        case .focusBorder: return "Focus border"
        }
    }

    var defaultColor: NSColor {
        switch self {
        case .fill: return NSColor.labelColor.withAlphaComponent(0.14)
        case .border: return NSColor.labelColor.withAlphaComponent(0.32)
        case .focusBorder: return NSColor.controlAccentColor
        }
    }

    /// The colour actually painted: the user's pick when set, else the default.
    func color(dark: Bool) -> NSColor {
        AppSettings.commandLineColor(self, dark: dark) ?? defaultColor
    }
}

// MARK: - NSColor hex helpers

extension NSColor {
    convenience init?(hexString: String) {
        guard hexString.count == 6,
              let r = UInt8(hexString.prefix(2), radix: 16),
              let g = UInt8(hexString.dropFirst(2).prefix(2), radix: 16),
              let b = UInt8(hexString.dropFirst(4).prefix(2), radix: 16) else { return nil }
        self.init(srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1)
    }

    fileprivate var hexString: String {
        guard let c = usingColorSpace(.sRGB) else { return "808080" }
        let r = Int(max(0, min(1, c.redComponent)) * 255 + 0.5)
        let g = Int(max(0, min(1, c.greenComponent)) * 255 + 0.5)
        let b = Int(max(0, min(1, c.blueComponent)) * 255 + 0.5)
        return String(format: "%02X%02X%02X", r, g, b)
    }
}

// MARK: - TypeCategory

/// File type categories used for color-coding. Each maps to a default color and a UI label.
enum TypeCategory: String, CaseIterable {
    case folder
    case symlink
    case executable
    case archive
    case image
    case media
    case code
    case document

    var titleKey: String {
        switch self {
        case .folder:     return "Folders"
        case .symlink:    return "Symbolic Links"
        case .executable: return "Executables"
        case .archive:    return "Archives"
        case .image:      return "Images"
        case .media:      return "Audio / Video"
        case .code:       return "Source Code"
        case .document:   return "Documents"
        }
    }

    func defaultColor(dark: Bool) -> NSColor {
        if dark {
            switch self {
            case .folder:     return NSColor(srgbRed: 0.42, green: 0.72, blue: 1.00, alpha: 1)
            case .symlink:    return NSColor(srgbRed: 0.36, green: 0.85, blue: 0.82, alpha: 1)
            case .executable: return NSColor(srgbRed: 1.00, green: 0.48, blue: 0.45, alpha: 1)
            case .image:      return NSColor(srgbRed: 0.80, green: 0.60, blue: 1.00, alpha: 1)
            case .code:       return NSColor(srgbRed: 0.46, green: 0.88, blue: 0.52, alpha: 1)
            case .archive:    return .systemOrange
            case .media:      return .systemPink
            case .document:   return .white
            }
        } else {
            switch self {
            case .folder:     return NSColor(srgbRed: 0.00, green: 0.30, blue: 0.85, alpha: 1)
            case .symlink:    return NSColor(srgbRed: 0.00, green: 0.50, blue: 0.50, alpha: 1)
            case .executable: return NSColor(srgbRed: 0.75, green: 0.00, blue: 0.00, alpha: 1)
            case .image:      return NSColor(srgbRed: 0.45, green: 0.10, blue: 0.70, alpha: 1)
            case .code:       return NSColor(srgbRed: 0.00, green: 0.45, blue: 0.10, alpha: 1)
            case .archive:    return NSColor(srgbRed: 0.80, green: 0.40, blue: 0.00, alpha: 1)
            case .media:      return NSColor(srgbRed: 0.80, green: 0.00, blue: 0.40, alpha: 1)
            case .document:   return NSColor(srgbRed: 0.00, green: 0.00, blue: 0.00, alpha: 1)
            }
        }
    }
}

// MARK: - FileTypeColor

/// Total Commander-style coloring of file names by type.
enum FileTypeColor {
    private static let images: Set<String> = ["jpg","jpeg","png","gif","bmp","tiff","tif","heic","webp","svg","icns","ico"]
    private static let media: Set<String> = ["mp3","wav","flac","aac","m4a","ogg","mp4","mov","mkv","avi","wmv","flv","m4v","webm"]
    private static let code: Set<String> = ["swift","c","h","cpp","cc","hpp","m","mm","java","kt","py","rb","js","ts","jsx","tsx","go","rs","php","cs","sh","bash","zsh","pl","lua","sql","html","css","scss","json","xml","yaml","yml","toml"]
    private static let docs: Set<String> = ["pdf","doc","docx","xls","xlsx","ppt","pptx","txt","md","rtf","pages","numbers","key","csv"]
    private static let executable: Set<String> = ["app","exe","sh","bash","command","bin","run","msi","pkg","dmg"]

    /// Classify a file into a TypeCategory, or return nil for plain files.
    static func category(name: String, isDirectory: Bool, isSymlink: Bool) -> TypeCategory? {
        if isSymlink { return .symlink }
        if isDirectory { return .folder }
        let ext = (name as NSString).pathExtension.lowercased()
        if executable.contains(ext) { return .executable }
        if FileItem.isArchiveFileName(name) { return .archive }
        if images.contains(ext) { return .image }
        if media.contains(ext) { return .media }
        if code.contains(ext) { return .code }
        if docs.contains(ext) { return .document }
        return nil
    }

    static func color(name: String, isDirectory: Bool, isSymlink: Bool) -> NSColor {
        guard let cat = category(name: name, isDirectory: isDirectory, isSymlink: isSymlink) else {
            return .labelColor
        }
        return NSColor(name: nil) { ap in
            let isDark = ap.bestMatch(from: [.darkAqua, .vibrantDark]) != nil
            return AppSettings.typeColor(for: cat, dark: isDark) ?? cat.defaultColor(dark: isDark)
        }
    }
}

/// Which panel a view belongs to — keys its view mode and size.
enum PanelSide {
    case left, right
    var prefix: String { self == .left ? "Left" : "Right" }
}
