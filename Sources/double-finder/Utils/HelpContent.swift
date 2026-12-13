import AppKit

/// Static data + content loading for the Help window. Pure logic — no UI.
enum HelpContent {
    static let projectURL = URL(string: "https://github.com/qianwch/double-finder")!
    static let issuesURL = URL(string: "https://github.com/qianwch/double-finder/issues")!
    /// THIRD-PARTY.md on GitHub — fallback for the bare dev binary, whose
    /// resource folder has no copy of the licence files.
    static let thirdPartyURL = URL(string: "https://github.com/qianwch/double-finder/blob/main/THIRD-PARTY.md")!
    /// Plugin development guide (English; the Chinese version sits next to it).
    static let pluginGuideURL = URL(string: "https://github.com/qianwch/double-finder/blob/main/docs/plugin-development.md")!

    /// The THIRD-PARTY.md that package_app.sh drops into Contents/Resources next
    /// to LICENSE.txt, NOTICE.txt and every third-party licence text; nil when
    /// running the bare executable out of .build.
    static var bundledThirdPartyFile: URL? {
        guard let url = Bundle.main.resourceURL?.appendingPathComponent("THIRD-PARTY.md"),
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    /// App version string from Info.plist (embedded in the Mach-O), default "1.0".
    static var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
    }

    /// The project's own copyright line — NSHumanReadableCopyright from Info.plist
    /// (embedded in the Mach-O, so the bare dev binary has it too).
    static var copyrightLine: String {
        Bundle.main.infoDictionary?["NSHumanReadableCopyright"] as? String
            ?? "Copyright © 2026 Weichun Qian and Double Finder contributors."
    }

    /// Translation key for the 7-Zip credit shown under the copyright line. LGPL
    /// 2.1 §6: a work that displays copyright notices must include the Library's
    /// among them — the 7z engine is compiled in, so 7-Zip's goes here.
    static let sevenZipCreditKey = "Includes 7-Zip %@ © Igor Pavlov, GNU LGPL 2.1 or later."

    /// Translation key for the line pointing users at the shortcut editor.
    static let customizeHintKey = "To customize shortcuts, use Commands ▸ Customize Shortcuts…"

    /// One row in the cheat-sheet: a command-name translation key + its display combo.
    struct Shortcut { let nameKey: String; let keys: String }
    /// A titled group of shortcuts; titleKey is a translation key.
    struct ShortcutGroup { let titleKey: String; let shortcuts: [Shortcut] }

    /// Curated reference of the built-in default shortcuts, grouped by purpose.
    /// Key combos mirror what the menus display. Customizable bindings can be
    /// changed via Commands ▸ Customize Shortcuts (see customizeHintKey).
    static let shortcutGroups: [ShortcutGroup] = [
        ShortcutGroup(titleKey: "Navigation", shortcuts: [
            Shortcut(nameKey: "Open Parent Folder", keys: "⌫"),
            Shortcut(nameKey: "Refresh", keys: "⌘R"),
            Shortcut(nameKey: "Go to Folder…", keys: "⌘⇧G"),
            Shortcut(nameKey: "Focus Command Line", keys: "⌘L"),
            Shortcut(nameKey: "Swap Panels", keys: "⌘U"),
            Shortcut(nameKey: "Open Folder in Other Panel", keys: "⌘⇧O"),
            Shortcut(nameKey: "Same Folder as Active in Other Panel", keys: "⌘="),
            Shortcut(nameKey: "Open in Terminal", keys: "⌘⇧T"),
        ]),
        ShortcutGroup(titleKey: "Selection", shortcuts: [
            Shortcut(nameKey: "Select All", keys: "⌘A"),
            Shortcut(nameKey: "Select by Pattern", keys: "+"),
            Shortcut(nameKey: "Unselect by Pattern", keys: "-"),
            Shortcut(nameKey: "Invert Selection", keys: "*"),
            Shortcut(nameKey: "Calculate All Folder Sizes", keys: "⌥⇧Space"),
            Shortcut(nameKey: "Quick Filter", keys: "⌘F"),
        ]),
        ShortcutGroup(titleKey: "File Operations", shortcuts: [
            Shortcut(nameKey: "Quick Look", keys: "F3"),
            Shortcut(nameKey: "Edit", keys: "F4"),
            Shortcut(nameKey: "Copy", keys: "F5"),
            Shortcut(nameKey: "Move", keys: "F6"),
            Shortcut(nameKey: "New Directory", keys: "F7"),
            Shortcut(nameKey: "Delete", keys: "F8"),
            Shortcut(nameKey: "Move to Trash", keys: "⌘⌫"),
        ]),
        ShortcutGroup(titleKey: "Viewer", shortcuts: [
            Shortcut(nameKey: "Open Viewer", keys: "F3"),
            Shortcut(nameKey: "Copy", keys: "⌘C"),
            Shortcut(nameKey: "Previous / Next File", keys: "⌘← ⌘↑ / ⌘→ ⌘↓"),
            Shortcut(nameKey: "Text / Hexadecimal / Preview Mode", keys: "1 / 2 / 3"),
            Shortcut(nameKey: "Find in Viewer", keys: "⌘F"),
            Shortcut(nameKey: "Next / Previous Match", keys: "⏎ / ⇧⏎"),
            Shortcut(nameKey: "Scroll Content", keys: "↑↓ · PgUp/PgDn · Home/End"),
            Shortcut(nameKey: "Zoom In / Out / Reset", keys: "⌘= / ⌘- / ⌘0"),
            Shortcut(nameKey: "Close Find Bar / Viewer", keys: "Esc"),
        ]),
        ShortcutGroup(titleKey: "Panels & Tabs", shortcuts: [
            Shortcut(nameKey: "New Tab", keys: "⌘T"),
            Shortcut(nameKey: "Close Tab", keys: "⌘W"),
            Shortcut(nameKey: "Directory Tree", keys: "⌘⇧D"),
            Shortcut(nameKey: "Branch View", keys: "⌘⇧B"),
        ]),
        ShortcutGroup(titleKey: "Archives", shortcuts: [
            Shortcut(nameKey: "Pack", keys: "⌥F5"),
            Shortcut(nameKey: "Extract", keys: "⌥F6"),
        ]),
        ShortcutGroup(titleKey: "View", shortcuts: [
            Shortcut(nameKey: "Folders First", keys: "⌘⇧L"),
            Shortcut(nameKey: "Full View", keys: "⌘1"),
            Shortcut(nameKey: "Brief View", keys: "⌘2"),
            Shortcut(nameKey: "Thumbnails", keys: "⌘3"),
            Shortcut(nameKey: "Show Hidden Files", keys: "⌘⇧."),
        ]),
        ShortcutGroup(titleKey: "Search", shortcuts: [
            Shortcut(nameKey: "Find Files", keys: "⌘⇧F"),
            Shortcut(nameKey: "Multi-Rename", keys: "⌘M"),
            Shortcut(nameKey: "Connect to Server", keys: "⌘K"),
        ]),
    ]

    /// The getting-started prose for the current UI language: Chinese reads the
    /// zh markdown; every other language falls back to the English markdown.
    @MainActor static func overviewMarkdown() -> String {
        let base = (Localizer.shared.current == .zhHans) ? "overview-zh" : "overview-en"
        if let url = ResourcePack.bundle?.url(forResource: base, withExtension: "md",
                                              subdirectory: "Help"),
           let text = try? String(contentsOf: url, encoding: .utf8) {
            return text
        }
        return tr("Help content is unavailable.")
    }
}
