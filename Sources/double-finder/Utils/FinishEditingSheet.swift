import AppKit

/// Explicit document lifetime: the user saves/closes the external document,
/// chooses its owned copy, then lets the caller resolve edits and unlink it.
final class FinishEditingSheet: NSWindowController {
    struct Entry {
        let localURL: URL
        let sourcePath: String
        let serverLabel: String
        let openedAt: Date
    }

    private let entries: [Entry]
    private let picker = NSPopUpButton()
    private let details = NSTextField(wrappingLabelWithString: "")

    init(entries: [Entry]) {
        self.entries = entries
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 620, height: 250),
                             styleMask: [.titled], backing: .buffered, defer: false)
        window.title = tr("Finish Editing Remote File")
        super.init(window: window)
        guard let content = window.contentView else { return }
        let instruction = NSTextField(wrappingLabelWithString: tr("Save and close this document in its external app before finishing. Its temporary copy will be deleted after any changes are handled."))
        instruction.frame = NSRect(x: 20, y: 178, width: 580, height: 46)
        content.addSubview(instruction)
        picker.frame = NSRect(x: 16, y: 138, width: 588, height: 28)
        picker.setAccessibilityLabel(tr("Open temporary copies"))
        for (index, entry) in entries.enumerated() {
            let name = (entry.sourcePath as NSString).lastPathComponent
            let server = entry.serverLabel.isEmpty ? "" : " — " + entry.serverLabel
            picker.addItem(withTitle: "\(index + 1). \(name)\(server)")
        }
        picker.target = self
        picker.action = #selector(selectionChanged)
        content.addSubview(picker)
        details.frame = NSRect(x: 20, y: 60, width: 580, height: 64)
        details.font = .systemFont(ofSize: 12)
        details.textColor = .secondaryLabelColor
        details.maximumNumberOfLines = 4
        content.addSubview(details)
        let cancel = NSButton(title: tr("Cancel"), target: self, action: #selector(cancelClicked))
        cancel.bezelStyle = .rounded
        cancel.keyEquivalent = "\u{1b}"
        cancel.frame = NSRect(x: 286, y: 14, width: 120, height: 32)
        content.addSubview(cancel)
        let finish = NSButton(title: tr("Finish Editing"), target: self, action: #selector(finishClicked))
        finish.bezelStyle = .rounded
        finish.keyEquivalent = "\r"
        finish.frame = NSRect(x: 410, y: 14, width: 190, height: 32)
        finish.isEnabled = !entries.isEmpty
        content.addSubview(finish)
        selectionChanged()
    }

    required init?(coder: NSCoder) { fatalError() }

    func beginSheet(on parent: NSWindow, completion: @escaping (Entry?) -> Void) {
        parent.beginSheet(window!) { [self] response in
            let index = picker.indexOfSelectedItem
            completion(response == .OK && entries.indices.contains(index) ? entries[index] : nil)
        }
    }

    @objc private func selectionChanged() {
        let index = picker.indexOfSelectedItem
        guard entries.indices.contains(index) else { details.stringValue = ""; return }
        let entry = entries[index]
        let time = DateFormatter.localizedString(from: entry.openedAt, dateStyle: .short, timeStyle: .medium)
        details.stringValue = entry.sourcePath + "\n" + tr("Opened: %@", time)
        details.toolTip = entry.sourcePath + "\n" + entry.localURL.path
    }

    @objc private func finishClicked() { window?.sheetParent?.endSheet(window!, returnCode: .OK) }
    @objc private func cancelClicked() { window?.sheetParent?.endSheet(window!, returnCode: .cancel) }
}
