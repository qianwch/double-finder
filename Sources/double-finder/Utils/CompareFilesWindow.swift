import AppKit

final class CompareFilesWindow: NSWindowController, NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate {
    struct Side {
        let path: String
        let text: FileComparison.Text
    }

    private let left: Side
    private let right: Side
    private let rows: [DiffEngine.Row]
    private let index: ComparisonDisplayRows
    private var visible: [Int]
    private let overview: ComparisonOverview
    private let table = NSTableView()
    private let scroll = NSScrollView()
    private let leftDetail = NSTextView.scrollableTextView()
    private let rightDetail = NSTextView.scrollableTextView()
    private let leftLine = NSTextField(labelWithString: "")
    private let rightLine = NSTextField(labelWithString: "")
    private var syntaxEnabled = true
    private var inlineCache: (row: Int, left: [NSRange], right: [NSRange])?
    private static let codeFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    var onClose: (() -> Void)?

    init(left: Side, right: Side, rows: [DiffEngine.Row]) {
        self.left = left
        self.right = right
        self.rows = rows
        index = ComparisonDisplayRows(rows)
        visible = index.visible(in: .all)
        overview = ComparisonOverview(rows: rows)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1040, height: 680),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable],
                              backing: .buffered, defer: false)
        window.title = tr("Compare by Content")
        window.minSize = NSSize(width: 700, height: 380)
        window.center()
        super.init(window: window)
        window.delegate = self
        setupUI()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func setupUI() {
        guard let content = window?.contentView else { return }
        let toolbar = makeToolbar()
        let leftHeader = fileHeader(left.path)
        let rightHeader = fileHeader(right.path)
        for (id, width) in [("lnum", 52), ("ltext", 400), ("rnum", 52), ("rtext", 400)] {
            let column = NSTableColumn(identifier: .init(id))
            column.width = CGFloat(width)
            column.resizingMask = id.hasSuffix("num") ? [] : .autoresizingMask
            table.addTableColumn(column)
        }
        table.style = .plain
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.headerView = nil
        table.dataSource = self
        table.delegate = self
        table.rowHeight = 20
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.focusRingType = .none
        table.backgroundColor = .textBackgroundColor
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(updateOverview),
                                               name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        overview.onNavigate = { [weak self] row in self?.select(source: row) }

        let detailsHeader = NSTextField(labelWithString: tr("Line details"))
        detailsHeader.font = .systemFont(ofSize: 11, weight: .semibold)
        detailsHeader.textColor = .secondaryLabelColor
        let details = NSStackView(views: [detailRow(leftDetail, label: leftLine, side: tr("Left")),
                                          detailRow(rightDetail, label: rightLine, side: tr("Right"))])
        details.orientation = .vertical
        details.alignment = .leading
        details.spacing = 1
        for row in details.arrangedSubviews { row.widthAnchor.constraint(equalTo: details.widthAnchor).isActive = true }

        let topRule = rule(), headerRule = rule(), detailRule = rule()
        let headerDivider = NSBox()
        headerDivider.boxType = .separator
        let views = [toolbar, topRule, leftHeader, rightHeader, headerDivider, headerRule, overview,
                     scroll, detailRule, detailsHeader, details] as [NSView]
        for view in views { view.translatesAutoresizingMaskIntoConstraints = false; content.addSubview(view) }
        for line in [topRule, headerRule, detailRule] {
            NSLayoutConstraint.activate([line.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                                         line.trailingAnchor.constraint(equalTo: content.trailingAnchor)])
        }
        NSLayoutConstraint.activate([
            toolbar.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            toolbar.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            toolbar.topAnchor.constraint(equalTo: content.topAnchor),
            toolbar.heightAnchor.constraint(equalToConstant: 42),
            topRule.topAnchor.constraint(equalTo: toolbar.bottomAnchor),
            overview.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            overview.widthAnchor.constraint(equalToConstant: 30),
            overview.topAnchor.constraint(equalTo: scroll.topAnchor), overview.bottomAnchor.constraint(equalTo: scroll.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: overview.trailingAnchor),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            leftHeader.topAnchor.constraint(equalTo: topRule.bottomAnchor),
            leftHeader.leadingAnchor.constraint(equalTo: scroll.leadingAnchor),
            leftHeader.widthAnchor.constraint(equalTo: scroll.widthAnchor, multiplier: 0.5),
            leftHeader.heightAnchor.constraint(equalToConstant: 47),
            rightHeader.topAnchor.constraint(equalTo: leftHeader.topAnchor),
            rightHeader.heightAnchor.constraint(equalTo: leftHeader.heightAnchor),
            rightHeader.leadingAnchor.constraint(equalTo: leftHeader.trailingAnchor),
            rightHeader.trailingAnchor.constraint(equalTo: scroll.trailingAnchor),
            headerDivider.leadingAnchor.constraint(equalTo: rightHeader.leadingAnchor),
            headerDivider.topAnchor.constraint(equalTo: rightHeader.topAnchor),
            headerDivider.bottomAnchor.constraint(equalTo: rightHeader.bottomAnchor),
            headerDivider.widthAnchor.constraint(equalToConstant: 1),
            headerRule.topAnchor.constraint(equalTo: leftHeader.bottomAnchor),
            scroll.topAnchor.constraint(equalTo: headerRule.bottomAnchor),
            detailRule.topAnchor.constraint(equalTo: scroll.bottomAnchor),
            detailsHeader.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            detailsHeader.topAnchor.constraint(equalTo: detailRule.bottomAnchor, constant: 5),
            details.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 10),
            details.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -10),
            details.topAnchor.constraint(equalTo: detailsHeader.bottomAnchor, constant: 4),
            details.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -6),
        ])
    }

    private func rule() -> NSBox {
        let box = NSBox()
        box.boxType = .separator
        box.heightAnchor.constraint(equalToConstant: 1).isActive = true
        return box
    }

    private func makeToolbar() -> NSStackView {
        let filters = NSSegmentedControl(labels: [tr("All lines"), tr("Differences only"), tr("Context lines")],
                                         trackingMode: .selectOne, target: self, action: #selector(changeFilter(_:)))
        filters.selectedSegment = 0
        filters.setAccessibilityLabel(tr("Compare by Content"))
        func navigation(_ key: String, _ icon: String, _ action: Selector) -> NSButton {
            let title = tr(key)
            let image = NSImage(systemSymbolName: icon, accessibilityDescription: title)!
            let button = NSButton(image: image, target: self, action: action)
            button.bezelStyle = .texturedRounded
            button.toolTip = title
            button.setAccessibilityLabel(title)
            button.isEnabled = !index.sectionStarts.isEmpty
            return button
        }
        let nav = NSStackView(views: [navigation("Previous Difference", "chevron.up", #selector(prevDifference)),
                                      navigation("Next Difference", "chevron.down", #selector(nextDifference))])
        nav.spacing = 2
        let count = index.sectionStarts.count
        let status = NSTextField(labelWithString: count == 0 ? tr("No differences") : tr("%d differences", count))
        status.font = .systemFont(ofSize: 11)
        status.textColor = .secondaryLabelColor
        let syntax = NSButton(checkboxWithTitle: tr("Syntax highlighting"), target: self, action: #selector(toggleSyntax(_:)))
        syntax.isEnabled = left.text.hasSyntax || right.text.hasSyntax
        syntax.state = syntax.isEnabled ? .on : .off
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let bar = NSStackView(views: [filters, nav, status, spacer, syntax])
        bar.spacing = 10
        return bar
    }

    private func fileHeader(_ path: String) -> NSView {
        let box = NSView()
        let file = NSTextField(labelWithString: (path as NSString).lastPathComponent)
        file.font = .systemFont(ofSize: 13, weight: .semibold)
        let parent = NSTextField(labelWithString: ((path as NSString).deletingLastPathComponent as NSString).abbreviatingWithTildeInPath)
        parent.font = .systemFont(ofSize: 10)
        parent.textColor = .secondaryLabelColor
        let icon = NSImageView(image: NSImage(systemSymbolName: "doc.text", accessibilityDescription: nil)!)
        icon.contentTintColor = .secondaryLabelColor
        for label in [file, parent] {
            label.lineBreakMode = .byTruncatingMiddle
            label.toolTip = path
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        for view in [icon, file, parent] as [NSView] { view.translatesAutoresizingMaskIntoConstraints = false; box.addSubview(view) }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 9), icon.centerYAnchor.constraint(equalTo: box.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 18),
            file.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8), file.topAnchor.constraint(equalTo: box.topAnchor, constant: 6),
            file.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -8),
            parent.leadingAnchor.constraint(equalTo: file.leadingAnchor), parent.trailingAnchor.constraint(equalTo: file.trailingAnchor),
            parent.topAnchor.constraint(equalTo: file.bottomAnchor, constant: 1),
        ])
        return box
    }

    private func detailRow(_ scroll: NSScrollView, label: NSTextField, side: String) -> NSView {
        label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        label.textColor = .secondaryLabelColor
        label.stringValue = side
        label.widthAnchor.constraint(equalToConstant: 82).isActive = true
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        if let text = scroll.documentView as? NSTextView {
            text.setAccessibilityLabel(side)
            text.isEditable = false
            text.textContainerInset = NSSize(width: 3, height: 3)
            text.textContainer?.widthTracksTextView = true
        }
        let row = NSStackView(views: [label, scroll])
        row.spacing = 5
        row.heightAnchor.constraint(equalToConstant: 38).isActive = true
        scroll.heightAnchor.constraint(equalTo: row.heightAnchor).isActive = true
        return row
    }

    func show() {
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(table)
        select(source: index.sectionStarts.first ?? 0)
    }
    func windowWillClose(_ notification: Notification) { onClose?() }

    private var selectedSource: Int? {
        visible.indices.contains(table.selectedRow) ? visible[table.selectedRow] : nil
    }

    /// Jump in source coordinates; a filtered-out destination maps to the closest visible line.
    private func select(source: Int) {
        guard !visible.isEmpty else { updateDetails(); updateOverview(); return }
        var lo = 0, hi = visible.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if visible[mid] < source { lo = mid + 1 } else { hi = mid }
        }
        var row = min(lo, visible.count - 1)
        if row > 0 && abs(visible[row - 1] - source) < abs(visible[row] - source) { row -= 1 }
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        table.scrollRowToVisible(row)
        updateDetails()
        updateOverview()
    }

    @objc private func changeFilter(_ sender: NSSegmentedControl) {
        guard let mode = ComparisonDisplayRows.Filter(rawValue: sender.selectedSegment) else { return }
        let original = selectedSource ?? index.sectionStarts.first ?? 0
        visible = index.visible(in: mode)
        table.reloadData()
        select(source: original)
    }

    @objc private func toggleSyntax(_ sender: NSButton) {
        let original = selectedSource
        syntaxEnabled = sender.state == .on
        // Update the rendered cells in place without moving the selection or viewport.
        let range = table.rows(in: scroll.contentView.bounds)
        if range.length > 0 {
            table.reloadData(forRowIndexes: IndexSet(integersIn: range.location..<NSMaxRange(range)),
                             columnIndexes: IndexSet([1, 3]))
        }
        if original != nil { updateDetails() }
    }

    @objc private func nextDifference() { jump(forward: true) }
    @objc private func prevDifference() { jump(forward: false) }

    private func jump(forward: Bool) {
        guard let first = index.sectionStarts.first, let last = index.sectionStarts.last else { return }
        let current = selectedSource ?? -1
        select(source: forward ? index.sectionStarts.first(where: { $0 > current }) ?? first
                               : index.sectionStarts.last(where: { $0 < current }) ?? last)
    }

    @objc private func updateOverview() {
        let range = table.rows(in: scroll.contentView.bounds)
        if range.length > 0, visible.indices.contains(range.location), visible.indices.contains(NSMaxRange(range) - 1) {
            overview.viewport = visible[range.location]..<(visible[NSMaxRange(range) - 1] + 1)
        } else { overview.viewport = 0..<0 }
        overview.current = selectedSource
    }

    func numberOfRows(in tableView: NSTableView) -> Int { visible.count }
    func tableViewSelectionDidChange(_ notification: Notification) { updateDetails(); updateOverview() }

    private func updateDetails() {
        for (scroll, label, isLeft) in [(leftDetail, leftLine, true), (rightDetail, rightLine, false)] {
            guard let text = scroll.documentView as? NSTextView else { continue }
            let title = isLeft ? tr("Left") : tr("Right")
            if let index = selectedSource, let number = rows[index].lineNumber(left: isLeft) {
                label.stringValue = "\(title)  \(number)"
                text.textStorage?.setAttributedString(styledText(index: index, isLeft: isLeft, number: number))
            } else {
                label.stringValue = title
                text.string = ""
            }
            text.scrollRangeToVisible(NSRange(location: 0, length: 0))
        }
    }

    private func styledText(index: Int, isLeft: Bool, number: Int) -> NSAttributedString {
        let doc = isLeft ? left.text : right.text
        let value = NSMutableAttributedString(string: doc.lines[number - 1], attributes: [
            .font: Self.codeFont, .foregroundColor: NSColor.labelColor,
        ])
        if syntaxEnabled {
            for token in doc.tokens(at: number - 1) {
                value.addAttribute(.foregroundColor, value: token.kind.compareColor, range: token.range)
            }
        }
        if case let .changed(l, r) = rows[index] {
            if inlineCache?.row != index {
                let changes = DiffEngine.inlineChanges(left: left.text.lines[l - 1], right: right.text.lines[r - 1])
                inlineCache = (index, changes.left, changes.right)
            }
            let color: NSColor = isLeft ? .systemRed : .systemGreen
            for range in (isLeft ? inlineCache?.left : inlineCache?.right) ?? [] {
                value.addAttribute(.backgroundColor, value: color.withAlphaComponent(0.30), range: range)
                value.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: range)
            }
        }
        return value
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let column = tableColumn, visible.indices.contains(row) else { return nil }
        let id = column.identifier
        let cell = tableView.makeView(withIdentifier: id, owner: nil) as? NSTextField ?? NSTextField(labelWithString: "")
        cell.identifier = id
        let key = id.rawValue
        let isLeft = key.hasPrefix("l"), isNumber = key.hasSuffix("num")
        cell.maximumNumberOfLines = 1
        cell.lineBreakMode = .byTruncatingTail
        cell.alignment = isNumber ? .right : .left
        let source = visible[row]
        if let n = rows[source].lineNumber(left: isLeft) {
            if isNumber {
                cell.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular)
                cell.textColor = .secondaryLabelColor
                cell.stringValue = "\(n)  "
            } else { cell.attributedStringValue = styledText(index: source, isLeft: isLeft, number: n) }
        } else { cell.stringValue = "" }
        return cell
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        guard visible.indices.contains(row) else { return nil }
        let view = tableView.makeView(withIdentifier: .init("comparisonRow"), owner: nil) as? ComparisonRowView ?? ComparisonRowView()
        view.identifier = .init("comparisonRow")
        view.kind = rows[visible[row]]
        view.gapAbove = row > 0 && visible[row - 1] + 1 < visible[row]
        view.needsDisplay = true
        return view
    }
}

private extension DiffEngine.Row {
    func lineNumber(left: Bool) -> Int? {
        switch self {
        case let .same(l, r), let .changed(l, r): return left ? l : r
        case .leftOnly(let n): return left ? n : nil
        case .rightOnly(let n): return left ? nil : n
        }
    }
}

private extension TokenKind {
    // Use darker inks on light backgrounds and lighter inks on dark backgrounds.
    // Difference fills and the selection outline remain independent of these inks.
    private static func ink(_ light: String, _ dark: String) -> NSColor {
        let a = NSColor(hexString: light)!, b = NSColor(hexString: dark)!
        return NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? b : a
        }
    }

    private static let keywordInk = ink("772A91", "DEAAF5")
    private static let stringInk = ink("854018", "F4B889")
    private static let commentInk = ink("30634F", "9AC8AE")
    private static let numberInk = ink("154F8A", "96CFFF")

    var compareColor: NSColor {
        switch self {
        case .keyword: return Self.keywordInk
        case .string: return Self.stringInk
        case .comment: return Self.commentInk
        case .number: return Self.numberInk
        }
    }
}

private final class ComparisonRowView: NSTableRowView {
    var kind: DiffEngine.Row = .same(left: 0, right: 0)
    var gapAbove = false

    override func drawBackground(in dirtyRect: NSRect) {
        super.drawBackground(in: dirtyRect)
        let half = bounds.width / 2
        let left = NSRect(x: 0, y: 0, width: half, height: bounds.height)
        let right = left.offsetBy(dx: half, dy: 0)
        func tint(_ rect: NSRect, _ color: NSColor, alpha: CGFloat) { color.withAlphaComponent(alpha).setFill(); rect.fill() }
        func missing(_ rect: NSRect) {
            tint(rect, .secondaryLabelColor, alpha: 0.085)
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(rect: rect).addClip()
            let hatch = NSBezierPath()
            for x in stride(from: rect.minX - rect.height, to: rect.maxX, by: 8) {
                hatch.move(to: NSPoint(x: x, y: rect.minY))
                hatch.line(to: NSPoint(x: x + rect.height, y: rect.maxY))
            }
            NSColor.separatorColor.withAlphaComponent(0.28).setStroke()
            hatch.stroke()
            NSGraphicsContext.restoreGraphicsState()
        }
        switch kind {
        case .same: break
        case .changed: tint(bounds, .systemOrange, alpha: 0.11)
        case .leftOnly: tint(left, .systemRed, alpha: 0.14); missing(right)
        case .rightOnly: missing(left); tint(right, .systemGreen, alpha: 0.14)
        }
        for x in [CGFloat.zero, half] {
            tint(NSRect(x: x, y: 0, width: 52, height: bounds.height), .secondaryLabelColor, alpha: 0.065)
            NSColor.separatorColor.setFill()
            NSRect(x: x + 51, y: 0, width: 1, height: bounds.height).fill()
        }
        NSColor.separatorColor.setFill()
        NSRect(x: half, y: 0, width: 1, height: bounds.height).fill()
        if gapAbove { NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill() }
    }

    override func drawSelection(in dirtyRect: NSRect) {
        // Preserve syntax foreground and difference backgrounds on the focused line.
        NSColor.controlAccentColor.setStroke()
        NSBezierPath(rect: bounds.insetBy(dx: 0.5, dy: 0.5)).stroke()
    }
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
}
