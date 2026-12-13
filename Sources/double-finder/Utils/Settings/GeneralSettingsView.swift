import AppKit

/// General settings pane — three groups: the app's language and the external
/// programs it hands files to, how the file list starts out, and the one
/// confirmation that guards file operations. (Icon size lives in Appearance,
/// next to the list font.)
final class GeneralSettingsView: SettingsPaneView {
    private let onChange: () -> Void
    private var terminalPopup: NSPopUpButton!
    private var editorPopup: NSPopUpButton!
    private var languagePopup: NSPopUpButton!
    private let leftViewPopup = NSPopUpButton()
    private let rightViewPopup = NSPopUpButton()
    private let leftFoldersCheckbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let rightFoldersCheckbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private var trashCheckbox: NSButton!
    private let adbPathLabel = NSTextField(wrappingLabelWithString: "")
    private var terminalNames: [String] = []
    private var editorNames: [String] = []

    /// Tag of the trailing "Other…" item in the app popups.
    private static let otherTag = 0x07E4

    /// Builds an app popup: the fixed (title, stored value) entries, then — when
    /// the current value is a hand-picked .app path — that app by name, then
    /// "Other…". `representedObject` carries the stored value.
    static func fillAppPopup(_ pop: NSPopUpButton, fixed: [(String, String)], current: String) {
        pop.removeAllItems()
        for (title, value) in fixed {
            pop.addItem(withTitle: title)
            pop.lastItem?.representedObject = value
        }
        if AppSettings.isAppPath(current) {
            pop.addItem(withTitle: AppSettings.appDisplayName(current))
            pop.lastItem?.representedObject = current
        }
        pop.menu?.addItem(.separator())
        pop.addItem(withTitle: tr("Other…"))
        pop.lastItem?.tag = otherTag
        if let i = pop.itemArray.firstIndex(where: { ($0.representedObject as? String) == current }) {
            pop.selectItem(at: i)
        } else {
            pop.selectItem(at: 0)
        }
    }

    /// Standard app chooser (⁠/Applications, .app bundles only). Returns the
    /// bundle path, or nil when cancelled.
    static func pickApplication() -> String? {
        let panel = NSOpenPanel()
        panel.title = tr("Choose Application")
        panel.prompt = tr("Choose")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        return panel.runModal() == .OK ? panel.url?.path : nil
    }

    /// Shared popup handler: "Other…" opens the chooser and rebuilds the popup
    /// (or restores the previous selection on cancel); anything else stores
    /// the item's value.
    private func handleAppPopup(_ pop: NSPopUpButton, fixed: [(String, String)],
                                current: String, store: (String) -> Void) {
        if pop.selectedItem?.tag == Self.otherTag {
            if let picked = Self.pickApplication() {
                let path = AppSettings.normalizedAppValue(picked, candidates: fixed.map { $0.1 })
                store(path)
                Self.fillAppPopup(pop, fixed: fixed, current: path)
            } else {
                Self.fillAppPopup(pop, fixed: fixed, current: current)
            }
            return
        }
        if let value = pop.selectedItem?.representedObject as? String { store(value) }
    }

    init(onChange: @escaping () -> Void, terminals: [String], editors: [String] = []) {
        self.onChange = onChange
        super.init(labelTitles: [tr("Language:"), tr("Terminal app:"), tr("Editor app:"), tr("Left view:"), tr("Right view:")])

        // Language
        let langPop = NSPopUpButton()
        let langs = Language.allCases
        langPop.addItems(withTitles: langs.map { $0.displayName })
        if let idx = langs.firstIndex(of: Localizer.shared.storedSelection) { langPop.selectItem(at: idx) }
        langPop.target = self; langPop.action = #selector(changeLanguage(_:))
        self.languagePopup = langPop

        // Terminal app: installed candidates + "Other…" (pick any .app by hand).
        let termPop = NSPopUpButton()
        self.terminalNames = terminals
        Self.fillAppPopup(termPop, fixed: terminals.map { ($0, $0) }, current: AppSettings.terminalApp)
        termPop.target = self; termPop.action = #selector(changeTerminal(_:))
        self.terminalPopup = termPop

        // Editor app (F4). First entry is "System Default" → stored as "".
        let editorPop = NSPopUpButton()
        self.editorNames = editors
        Self.fillAppPopup(editorPop, fixed: [(tr("System Default"), "")] + editors.map { ($0, $0) },
                          current: AppSettings.editorApp)
        editorPop.target = self; editorPop.action = #selector(changeEditor(_:))
        self.editorPopup = editorPop

        for popup in [leftViewPopup, rightViewPopup] {
            popup.addItems(withTitles: [tr("Full Details"), tr("Brief"), tr("Thumbnails")])
            popup.target = self
            popup.action = #selector(changeViewMode(_:))
        }
        reloadViewModes()

        // Folder priority is independent for the two physical panels.
        for box in [leftFoldersCheckbox, rightFoldersCheckbox] {
            box.title = tr("Show folders before files")
            box.target = self
            box.action = #selector(toggleFolders(_:))
        }
        reloadFolderPriority()

        // Confirm trash
        let trashBox = NSButton(checkboxWithTitle: tr("Confirm before moving to Trash (⌘⌫)"), target: self, action: #selector(toggleConfirmTrash(_:)))
        trashBox.state = AppSettings.confirmTrash ? .on : .off
        self.trashCheckbox = trashBox

        addCard(title: tr("Language & External Programs"), rows: [
            SettingsRow.labeled(tr("Language:"), langPop, labelWidth: labelWidth),
            SettingsRow.labeled(tr("Terminal app:"), termPop, labelWidth: labelWidth),
            SettingsRow.labeled(tr("Editor app:"), editorPop, labelWidth: labelWidth),
        ])
        let adbChoose = NSButton(title: tr("Choose adb…"), target: self, action: #selector(chooseADB))
        let adbAuto = NSButton(title: tr("Use Automatic Location"), target: self, action: #selector(resetADB))
        let adbButtons = NSStackView(views: [adbChoose, adbAuto]); adbButtons.spacing = 8
        updateADBPath()
        addCard(title: tr("Android (ADB)"), rows: [
            SettingsRow.control(adbPathLabel, labelWidth: labelWidth),
            SettingsRow.control(adbButtons, labelWidth: labelWidth),
        ])
        addCard(title: tr("File List"), rows: [
            SettingsRow.labeled(tr("Left view:"), leftViewPopup, labelWidth: labelWidth),
            SettingsRow.control(leftFoldersCheckbox, labelWidth: labelWidth),
            SettingsRow.labeled(tr("Right view:"), rightViewPopup, labelWidth: labelWidth),
            SettingsRow.control(rightFoldersCheckbox, labelWidth: labelWidth),
        ])
        addCard(title: tr("File Operations"), rows: [
            SettingsRow.control(trashBox, labelWidth: labelWidth),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    private func updateADBPath() {
        let configured = UserDefaults.standard.string(forKey: "ADBExecutablePath") ?? ""
        let located = ADBClient.resolveExecutable(configuredPath: configured)
        adbPathLabel.stringValue = configured.isEmpty
            ? tr("Automatic: %@", located ?? tr("ADB not found"))
            : tr("Custom: %@", configured)
    }
    @objc private func chooseADB() {
        let picker = NSOpenPanel()
        picker.title = tr("Choose adb executable")
        picker.canChooseFiles = true; picker.canChooseDirectories = false; picker.allowsMultipleSelection = false
        guard picker.runModal() == .OK, let path = picker.url?.path,
              FileManager.default.isExecutableFile(atPath: path) else { return }
        UserDefaults.standard.set(path, forKey: "ADBExecutablePath"); updateADBPath()
    }
    @objc private func resetADB() { UserDefaults.standard.removeObject(forKey: "ADBExecutablePath"); updateADBPath() }

    @objc private func changeLanguage(_ s: NSPopUpButton) {
        Localizer.shared.setLanguage(Language.allCases[s.indexOfSelectedItem]); onChange()
    }
    private func reloadViewModes() {
        leftViewPopup.selectItem(at: AppSettings.viewMode(for: .left).rawValue)
        rightViewPopup.selectItem(at: AppSettings.viewMode(for: .right).rawValue)
    }
    @objc private func changeViewMode(_ sender: NSPopUpButton) {
        guard let mode = FileViewMode(rawValue: sender.indexOfSelectedItem) else { return }
        AppSettings.setViewMode(mode, for: sender === leftViewPopup ? .left : .right)
        onChange()
    }
    private func reloadFolderPriority() {
        leftFoldersCheckbox.state = AppSettings.foldersFirst(for: .left) ? .on : .off
        rightFoldersCheckbox.state = AppSettings.foldersFirst(for: .right) ? .on : .off
    }
    @objc private func toggleFolders(_ sender: NSButton) {
        AppSettings.setFoldersFirst(sender.state == .on,
                                    for: sender === leftFoldersCheckbox ? .left : .right)
        onChange()
    }
    @objc private func toggleConfirmTrash(_ s: NSButton) { AppSettings.confirmTrash = (s.state == .on) }
    @objc private func changeTerminal(_ s: NSPopUpButton) {
        handleAppPopup(s, fixed: terminalNames.map { ($0, $0) }, current: AppSettings.terminalApp) {
            AppSettings.terminalApp = $0
        }
    }
    /// "System Default" stores "" — openInEditor falls back to NSWorkspace.open.
    @objc private func changeEditor(_ s: NSPopUpButton) {
        handleAppPopup(s, fixed: [(tr("System Default"), "")] + editorNames.map { ($0, $0) },
                       current: AppSettings.editorApp) {
            AppSettings.editorApp = $0
        }
    }
}

extension GeneralSettingsView: SettingsPaneReloadable {
    func reloadFromModel() {
        updateADBPath()
        if let idx = Language.allCases.firstIndex(of: Localizer.shared.storedSelection) {
            languagePopup.selectItem(at: idx)
        }
        reloadViewModes()
        reloadFolderPriority()
        trashCheckbox.state = AppSettings.confirmTrash ? .on : .off
        Self.fillAppPopup(terminalPopup, fixed: terminalNames.map { ($0, $0) },
                          current: AppSettings.terminalApp)
        Self.fillAppPopup(editorPopup, fixed: [(tr("System Default"), "")] + editorNames.map { ($0, $0) },
                          current: AppSettings.editorApp)
    }
}
