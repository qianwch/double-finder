import AppKit

/// Two tracks summarize the complete alignment while the table shows a filtered view.
final class ComparisonOverview: NSView {
    private let rowCount: Int
    private let marks: [UInt8]
    var onNavigate: ((Int) -> Void)?
    var viewport: Range<Int> = 0..<0 { didSet { if viewport != oldValue { needsDisplay = true } } }
    var current: Int? { didSet { if current != oldValue { needsDisplay = true } } }

    init(rows: [DiffEngine.Row]) {
        rowCount = rows.count
        let count = min(1024, rows.count)
        var bins = [UInt8](repeating: 0, count: count)
        for (index, row) in rows.enumerated() {
            let bin = index * count / rows.count
            switch row {
            case .same: break
            case .changed: bins[bin] |= 1
            case .leftOnly: bins[bin] |= 2
            case .rightOnly: bins[bin] |= 4
            }
        }
        marks = bins
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel(tr("Difference overview"))
        toolTip = tr("Click to jump to a line in the comparison")
    }

    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    private var track: NSRect {
        NSRect(x: 5, y: 4, width: max(1, bounds.width - 10),
               height: min(max(1, bounds.height - 8), CGFloat(rowCount) * 5))
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
        guard rowCount > 0 else { return }
        let rect = track
        NSColor.quaternaryLabelColor.setFill()
        rect.fill()
        let half = rect.width / 2
        let step = rect.height / CGFloat(marks.count)
        for (index, mark) in marks.enumerated() where mark != 0 {
            let y = rect.minY + CGFloat(index) * step
            for (x, flag, color) in [(rect.minX, UInt8(2), NSColor.systemRed), (rect.midX, UInt8(4), NSColor.systemGreen)] {
                guard mark & flag != 0 || mark & 1 != 0 else { continue }
                (mark & flag != 0 ? color : NSColor.systemOrange).setFill()
                NSRect(x: x, y: y, width: half - 0.5, height: max(1, step)).fill()
            }
        }
        let scale = rect.height / CGFloat(rowCount)
        if !viewport.isEmpty {
            let box = NSRect(x: rect.minX - 1, y: rect.minY + CGFloat(viewport.lowerBound) * scale,
                             width: rect.width + 2, height: max(2, CGFloat(viewport.count) * scale))
            NSColor.labelColor.withAlphaComponent(0.65).setStroke()
            NSBezierPath(rect: box.insetBy(dx: 0.5, dy: 0.5)).stroke()
        }
        if let current {
            let y = rect.minY + (CGFloat(current) + 0.5) * scale
            let marker = NSBezierPath()
            marker.move(to: NSPoint(x: 0, y: y - 3))
            marker.line(to: NSPoint(x: 5, y: y))
            marker.line(to: NSPoint(x: 0, y: y + 3))
            marker.close()
            NSColor.controlAccentColor.setFill()
            marker.fill()
        }
    }

    override func mouseDown(with event: NSEvent) { navigate(event) }
    override func mouseDragged(with event: NSEvent) { navigate(event) }

    private func navigate(_ event: NSEvent) {
        guard rowCount > 0 else { return }
        let y = convert(event.locationInWindow, from: nil).y
        let fraction = min(1, max(0, (y - track.minY) / track.height))
        onNavigate?(min(rowCount - 1, Int(fraction * CGFloat(rowCount))))
    }
}
