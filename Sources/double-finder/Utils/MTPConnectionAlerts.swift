import AppKit

@MainActor
enum MTPConnectionAlerts {
    /// The menu lists only eligible processes. The text also lists any clients
    /// that can only be dealt with manually. Never infer ownership from order.
    static func busy(device: AndroidDevice, clients: [USBOccupancy.Client],
                     targets: [MTPReleaseTarget]) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = tr("Could not take over the MTP connection")
        var lines = [device.displayName,
                     tr("The interface is still busy after macOS requested its release. Stop any active transfers, then retry.")]
        if !clients.isEmpty {
            lines.append(tr("Processes with this interface open may include idle clients.") + "\n" +
                clients.map { "\($0.name) (PID \($0.pid))" }.joined(separator: "\n"))
        }
        if clients.contains(where: { $0.name.hasPrefix("Double Finder") }) {
            lines.append(tr("If another copy of Double Finder is using the phone, eject it there first."))
        }
        alert.informativeText = lines.joined(separator: "\n\n")
        alert.addButton(withTitle: tr("Retry"))
        alert.addButton(withTitle: tr("Cancel"))
        alert.addButton(withTitle: tr("Copy Details"))
        if !targets.isEmpty {
            let menu = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 320, height: 26), pullsDown: false)
            for target in targets {
                menu.addItem(withTitle: "\(target.client.name) (PID \(target.client.pid))")
                menu.lastItem?.toolTip = target.path
            }
            alert.accessoryView = menu
            alert.addButton(withTitle: tr("Quit Process…"))
        }
        return alert
    }

    static func confirmExit(_ target: MTPReleaseTarget) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = tr("Quit this process and reconnect?")
        alert.informativeText = "\(target.client.name) (PID \(target.client.pid))\n\(target.path)\n\n" +
            tr("Quitting affects all devices using this process. Transfers may stop. Force quitting can lose unsaved changes.")
        alert.addButton(withTitle: tr("Cancel"))
        alert.addButton(withTitle: tr("Quit and Retry"))
        alert.addButton(withTitle: tr("Force Quit and Retry")).hasDestructiveAction = true
        return alert
    }

    static func exitChoice(_ response: NSApplication.ModalResponse) -> Bool? {
        switch response {
        case .alertSecondButtonReturn: return false
        case .alertThirdButtonReturn: return true
        default: return nil
        }
    }
}
