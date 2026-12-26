import AppKit

struct TransferRateSampler {
    private var lastSample: (value: Double, time: TimeInterval)?
    private var rate: Double = 0

    mutating func sample(_ value: Double, at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Double {
        guard let previous = lastSample, value >= previous.value else {
            // A destination-size based download may truncate an existing file.
            lastSample = (value, now)
            rate = 0
            return 0
        }
        let elapsed = now - previous.time
        guard elapsed >= 0.4 else { return rate }
        // ACKs arrive in bursts. Measure over the whole gap instead of treating
        // each intervening UI tick as a new zero-speed measurement.
        guard value > previous.value else {
            if elapsed >= 5 { rate = 0 }
            return rate
        }
        let current = (value - previous.value) / elapsed
        rate = rate == 0 ? current : rate * 0.6 + current * 0.4
        lastSample = (value, now)
        return rate
    }
}

/// On macOS 26 a bar switched from indeterminate to determinate can keep
/// drawing the moving segment while byte updates arrive. Keep each native
/// indicator in one mode and show only the one matching the current phase.
final class TransferProgressBar: NSView {
    private let progress = NSProgressIndicator()
    private let activity = NSProgressIndicator()

    init(controlSize: NSControl.ControlSize) {
        super.init(frame: .zero)
        progress.isIndeterminate = false
        progress.maxValue = 1
        activity.isIndeterminate = true
        activity.isHidden = true
        for bar in [progress, activity] {
            bar.style = .bar
            bar.controlSize = controlSize
            bar.translatesAutoresizingMaskIntoConstraints = false
            addSubview(bar)
            NSLayoutConstraint.activate([
                bar.leadingAnchor.constraint(equalTo: leadingAnchor),
                bar.trailingAnchor.constraint(equalTo: trailingAnchor),
                bar.topAnchor.constraint(equalTo: topAnchor),
                bar.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    func update(fraction: Double?, percentLabel: NSTextField) {
        if let fraction {
            progress.doubleValue = fraction
            percentLabel.stringValue = "\(Int((fraction * 100).rounded()))%"
            if !activity.isHidden {
                activity.stopAnimation(nil)
                activity.isHidden = true
                progress.isHidden = false
            }
        } else {
            percentLabel.stringValue = ""
            if activity.isHidden {
                progress.isHidden = true
                activity.isHidden = false
                activity.startAnimation(nil)
            }
        }
    }
}

class ProgressSheet: NSWindowController {
    let operation: FileOperation
    private weak var lastPhase: FileOperation?
    private let progressBar = TransferProgressBar(controlSize: .regular)
    private var operationLabel: NSTextField!
    private var fileLabel: NSTextField!
    private let percentLabel = NSTextField(labelWithString: "")
    private let statsLabel = NSTextField(labelWithString: "")
    private var cancelButton: NSButton!
    private var timer: Timer?
    private var rateSampler = TransferRateSampler()

    /// Invoked when the user clicks "Move to Background": the sheet is dismissed
    /// but the operation keeps running. The owner re-homes the op (e.g. into the
    /// transfer queue). Distinct from cancel (which stops the op) and completion.
    var onMoveToBackground: (() -> Void)?

    init(operation: FileOperation) {
        self.operation = operation
        let hasStats = operation.phases != nil || operation.bytesTransferred != nil || operation.transferUnits != nil || operation.transferUnitsProvider != nil
        let window = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: hasStats ? 460 : 420, height: hasStats ? 164 : 140),
            styleMask: [.titled, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        window.title = operation.title
        super.init(window: window)
        setupUI()
        updateUI()
        startUpdating()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func setupUI() {
        guard let contentView = window?.contentView else { return }

        operationLabel = NSTextField(labelWithString: "\(operation.title)...")
        operationLabel.font = NSFont.boldSystemFont(ofSize: 13)
        operationLabel.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(operationLabel)

        fileLabel = NSTextField(labelWithString: "")
        fileLabel.font = NSFont.systemFont(ofSize: 11)
        fileLabel.textColor = .secondaryLabelColor
        fileLabel.lineBreakMode = .byTruncatingMiddle
        fileLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        fileLabel.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(fileLabel)

        for label in [percentLabel, statsLabel] {
            label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            label.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(label)
        }
        statsLabel.textColor = .secondaryLabelColor

        progressBar.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(progressBar)

        cancelButton = NSButton(title: tr("Cancel"), target: self, action: #selector(cancelClicked))
        cancelButton.bezelStyle = .rounded
        cancelButton.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(cancelButton)

        let backgroundButton = NSButton(title: tr("Move to Background"),
                                        target: self, action: #selector(backgroundClicked))
        backgroundButton.bezelStyle = .rounded
        backgroundButton.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(backgroundButton)

        NSLayoutConstraint.activate([
            operationLabel.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 20),
            operationLabel.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 20),
            operationLabel.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -20),

            fileLabel.topAnchor.constraint(equalTo: operationLabel.bottomAnchor, constant: 8),
            fileLabel.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 20),
            fileLabel.trailingAnchor.constraint(lessThanOrEqualTo: percentLabel.leadingAnchor, constant: -8),
            percentLabel.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -20),
            percentLabel.firstBaselineAnchor.constraint(equalTo: fileLabel.firstBaselineAnchor),

            progressBar.topAnchor.constraint(equalTo: fileLabel.bottomAnchor, constant: 12),
            progressBar.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 20),
            progressBar.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -20),

            statsLabel.topAnchor.constraint(equalTo: progressBar.bottomAnchor, constant: 6),
            statsLabel.leadingAnchor.constraint(equalTo: progressBar.leadingAnchor),
            statsLabel.trailingAnchor.constraint(equalTo: progressBar.trailingAnchor),
            cancelButton.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -10),
            cancelButton.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -20),

            backgroundButton.centerYAnchor.constraint(equalTo: cancelButton.centerYAnchor),
            backgroundButton.trailingAnchor.constraint(equalTo: cancelButton.leadingAnchor, constant: -10),
            backgroundButton.leadingAnchor.constraint(greaterThanOrEqualTo: contentView.leadingAnchor, constant: 20),
        ])
    }

    private func startUpdating() {
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            Task { @MainActor in
                self.updateUI()
            }
        }
    }

    private static let byteFmt: ByteCountFormatter = {
        let f = ByteCountFormatter(); f.countStyle = .file; return f
    }()

    /// Speed readout for a transfer. When `totalBytes > 0` (sizes known) it's
    /// byte/sec from `bytesRate`; otherwise it falls back to `filesRate` (files/s)
    /// so a speed always shows. Pure → unit-tested (`ProgressSpeedTests`).
    static func speedText(totalBytes: Int64, bytesRate: Double, filesRate: Double) -> String {
        if totalBytes > 0 {
            return bytesRate > 0 ? "\(byteFmt.string(fromByteCount: Int64(bytesRate)))/s" : "—"
        }
        return filesRate > 0 ? "\(Int(filesRate.rounded())) \(tr("files/s"))" : "—"
    }

    static func byteStats(bytes: Int64, total: Int64, rate: Double) -> String {
        let amount = "\(byteFmt.string(fromByteCount: bytes)) / \(byteFmt.string(fromByteCount: total))"
        let speed = speedText(totalBytes: total, bytesRate: rate, filesRate: 0)
        var duration = "—"
        if bytes < total, rate > 0,
           let seconds = Int64(exactly: ceil(Double(total - bytes) / rate)) {
            duration = seconds >= 3600
                ? String(format: "%lld:%02lld:%02lld", seconds / 3600, seconds / 60 % 60, seconds % 60)
                : String(format: "%02lld:%02lld", seconds / 60, seconds % 60)
        }
        return "\(amount)  ·  \(speed)  ·  \(tr("Time remaining %@", duration))"
    }

    @MainActor
    private func updateUI() {
        let operation = self.operation.activePhase ?? self.operation
        if operation !== lastPhase {
            rateSampler = TransferRateSampler()
            lastPhase = operation
        }
        fileLabel.stringValue = operation.currentFile
        var fraction: Double? = operation.indeterminate ? nil : operation.progress
        var stats = ""
        let units = operation.totalUnits
        if operation.totalBytes > 0 && (operation.bytesTransferred != nil || units > 0) {
            let bytes = operation.bytesTransferred?() ?? operation.transferredBytes
            fraction = FileOperation.byteProgressFraction(bytes: bytes, total: operation.totalBytes, isComplete: operation.isComplete)
            stats = Self.byteStats(bytes: bytes, total: operation.totalBytes, rate: rateSampler.sample(Double(bytes)))
            if units > 1 { fileLabel.stringValue += "  ·  \(operation.completedUnits)/\(units)" }
        } else if units > 0 {
            fraction = Double(operation.completedUnits) / Double(units)
            let rate = rateSampler.sample(Double(operation.completedUnits))
            stats = "\(operation.completedUnits)/\(units)  ·  \(Self.speedText(totalBytes: 0, bytesRate: 0, filesRate: rate))"
        }
        statsLabel.stringValue = stats
        progressBar.update(fraction: fraction, percentLabel: percentLabel)
        if self.operation.isComplete {
            timer?.invalidate()
            window?.sheetParent?.endSheet(window!, returnCode: .OK)
        }
    }

    @objc private func cancelClicked() {
        operation.cancel()
        timer?.invalidate()
        window?.sheetParent?.endSheet(window!, returnCode: .cancel)
    }

    @objc private func backgroundClicked() {
        // Dismiss the sheet but DO NOT cancel — the operation keeps running and
        // the owner re-homes it (into the transfer queue) via onMoveToBackground.
        timer?.invalidate()
        onMoveToBackground?()
        window?.sheetParent?.endSheet(window!, returnCode: .continue)
    }

    func beginSheet(on parent: NSWindow, completion: @escaping () -> Void) {
        parent.beginSheet(window!) { _ in
            completion()
        }
    }
}
