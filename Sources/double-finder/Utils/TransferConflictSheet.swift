import AppKit

/// A decision about one destination. Comparing never dismisses the question.
final class TransferConflictSheet: NSWindowController {
    private let conflict: TransferPlan.Conflict
    private let source: VirtualFS
    private let destination: TransferConflictDestination
    private var choice = TransferPlan.Choice.cancel
    private var actions: [TransferPlan.Choice] = []
    private let status = NSTextField(labelWithString: "")
    private var comparison: Task<Void, Never>?
    private var comparisonWindow: CompareFilesWindow?

    init(_ conflict: TransferPlan.Conflict, source: VirtualFS, destination: TransferConflictDestination) {
        self.conflict = conflict
        self.source = source
        self.destination = destination
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 640, height: 290),
                            styleMask: [.titled], backing: .buffered, defer: false)
        super.init(window: panel)
        setup(panel.contentView!)
    }

    required init?(coder: NSCoder) { fatalError() }

    func beginSheet(on parent: NSWindow, completion: @escaping (TransferPlan.Choice) -> Void) {
        parent.beginSheet(window!) { [self] _ in completion(choice) }
    }

    func cancel() { finish(.cancel) }

    private func finish(_ answer: TransferPlan.Choice) {
        guard let window, let parent = window.sheetParent else { return }
        comparison?.cancel()
        comparisonWindow?.close()
        choice = answer
        parent.endSheet(window)
    }

    private func button(_ title: String, _ answer: TransferPlan.Choice) -> NSButton {
        let button = NSButton(title: title, target: self, action: #selector(choose(_:)))
        button.tag = actions.count
        actions.append(answer)
        if answer == .cancel { button.keyEquivalent = "\u{1b}" }
        return button
    }

    @objc private func choose(_ sender: NSButton) { finish(actions[sender.tag]) }

    private let moreChoices: [(String, TransferPlan.Choice)] = [
        (tr("Keep Both"), .rename),
        (TransferConflictMode.rename.title, .apply(.rename)),
        (TransferConflictMode.newer.title, .apply(.newer)),
        (TransferConflictMode.larger.title, .apply(.larger)),
        (TransferConflictMode.smaller.title, .apply(.smaller))
    ]

    @objc private func more(_ sender: NSPopUpButton) {
        let index = sender.indexOfSelectedItem - 1
        if moreChoices.indices.contains(index) { finish(moreChoices[index].1) }
    }

    private func setup(_ content: NSView) {
        let heading = NSTextField(labelWithString: conflict.canOverwrite
            ? tr("A file with that name already exists")
            : tr("Only regular files can be overwritten during a merge."))
        heading.font = .systemFont(ofSize: 15, weight: .semibold)
        let path = label(conflict.relativePath, size: 12, color: .secondaryLabelColor)
        let left = details(conflict.source, title: tr("Source"), other: conflict.existing)
        let right = details(conflict.existing,
                            title: conflict.existingIsSource ? tr("Other selected file") : tr("Destination"),
                            other: conflict.source)
        let sides = NSStackView(views: [left, right])
        sides.distribution = .fillEqually
        sides.spacing = 14
        var rows: [NSView] = [heading, path, sides]
        let buttons = NSStackView(views: [button(tr("Cancel"), .cancel), NSView()])
        buttons.spacing = 8
        if conflict.canOverwrite {
            let compare = NSButton(title: tr("Compare by Content"), target: self, action: #selector(compare(_:)))
            let popup = NSPopUpButton(frame: .zero, pullsDown: true)
            popup.addItem(withTitle: tr("More options"))
            popup.addItems(withTitles: moreChoices.map(\.0))
            popup.target = self
            popup.action = #selector(more(_:))
            status.font = .systemFont(ofSize: 12)
            status.lineBreakMode = .byTruncatingMiddle
            status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            rows.append(NSStackView(views: [compare, status, NSView(), popup]))
            buttons.addArrangedSubview(button(tr("Skip All"), .skipAll))
            buttons.addArrangedSubview(button(tr("Overwrite All"), .overwriteAll))
        }
        buttons.addArrangedSubview(button(tr("Skip"), .skip))
        if conflict.canOverwrite {
            buttons.addArrangedSubview(button(tr("Overwrite"), .overwrite))
        }
        let rule = NSBox()
        rule.boxType = .separator
        rows += [rule, buttons]
        let stack = NSStackView(views: rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.setCustomSpacing(3, after: heading)
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        for row in rows { row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 22),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -22),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -18)
        ])
        window?.setContentSize(NSSize(width: max(640, content.fittingSize.width), height: content.fittingSize.height))
    }

    private func label(_ text: String, size: CGFloat, color: NSColor = .labelColor) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.isSelectable = true
        field.toolTip = text
        field.lineBreakMode = .byTruncatingMiddle
        field.maximumNumberOfLines = 1
        field.font = .systemFont(ofSize: size)
        field.textColor = color
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    private func details(_ item: FileItem, title: String, other: FileItem) -> NSView {
        let header = NSTextField(labelWithString: title)
        header.font = .systemFont(ofSize: 12, weight: .semibold)
        header.textColor = .secondaryLabelColor
        let path = label(item.path, size: 13)
        let bytes = ByteCountFormatter()
        bytes.countStyle = .file
        bytes.includesActualByteCount = true
        let length = item.isSymlink ? tr("Symbolic link") : item.isDirectory ? tr("Folder")
            : bytes.string(fromByteCount: item.size)
        let size = label(length, size: 12)
        let format = DateFormatter()
        format.dateFormat = abs(item.modified.timeIntervalSince(other.modified)) < 1
            ? "yyyy-MM-dd HH:mm:ss.SSS" : "yyyy-MM-dd HH:mm:ss"
        let date = label(format.string(from: item.modified), size: 12)
        if item.modified > other.modified && date.stringValue != format.string(from: other.modified) {
            date.textColor = .controlAccentColor
        }
        if conflict.canOverwrite && item.size > other.size { size.font = .systemFont(ofSize: 12, weight: .semibold) }
        let column = NSStackView(views: [header, path, size, date])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 5
        column.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        column.wantsLayer = true
        column.layer?.cornerRadius = 9
        column.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.055).cgColor
        for row in [path, size, date] { row.widthAnchor.constraint(equalTo: column.widthAnchor, constant: -24).isActive = true }
        return column
    }

    @objc private func compare(_ sender: NSButton) {
        if let comparisonWindow { comparisonWindow.show(); return }
        func input(_ item: FileItem, _ fs: VirtualFS) -> FileComparison.Input {
            let local = fs is LocalFS
            let reference = FileReference(endpointID: local ? .local : .remote("transfer"), path: item.path)
            let request = FileContentRequest(reference: reference, size: item.size, modified: item.modified)
            return .init(request: request, fs: local ? nil : fs)
        }
        let target: VirtualFS
        switch destination {
        case .local: target = LocalFS()
        case .remote(let fs): target = fs
        }
        let a = input(conflict.source, source)
        let b = input(conflict.existing, conflict.existingIsSource ? source : target)
        sender.isEnabled = false
        status.stringValue = tr("Comparing…")
        comparison = Task { [weak self] in
            defer { sender.isEnabled = true }
            do {
                let result = try await FileComparison.compare(left: a, right: b)
                guard let self, !Task.isCancelled else { return }
                switch result {
                case let .text(left, right, rows):
                    status.stringValue = ""
                    let diff = CompareFilesWindow(left: .init(path: a.displayPath, text: left),
                                                  right: .init(path: b.displayPath, text: right), rows: rows)
                    comparisonWindow = diff
                    diff.onClose = { [weak self] in self?.comparisonWindow = nil }
                    diff.show()
                case .bytes(let identical, _):
                    status.stringValue = identical ? tr("The files are identical.") : tr("The files differ.")
                }
            } catch {
                self?.status.stringValue = tr("Compare failed")
                self?.status.toolTip = error.localizedDescription
            }
        }
    }
}
