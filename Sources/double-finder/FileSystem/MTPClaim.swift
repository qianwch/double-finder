import AppKit
import Clibmtp
import Darwin

/// The native claim actually returned kIOReturnExclusiveAccess. Merely seeing
/// a USB user client in the registry is not a reason to offer process control.
struct MTPBusy: LocalizedError {
    let clients: [USBOccupancy.Client]
    var errorDescription: String? { "Could not take over the MTP connection" }
}

enum MTPClaim {
    // Serialize libmtp initialisation, probes, and open/claim retries. Established
    // sessions continue to use their own per-device queue for transfers.
    static let queue = DispatchQueue(label: "net.qian.double-finder.mtp.open", qos: .userInitiated)

    // Optional extension in our libusb build. A stock or replacement LGPL
    // library still works for normal MTP connections.
    private typealias ClaimMode = @convention(c) (UInt64, Int32) -> Int32
    private static let mode: ClaimMode? = {
        let defaultHandle = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
        guard let symbol = dlsym(defaultHandle, "libusb_darwin_mtp_claim_mode") else { return nil }
        return unsafeBitCast(symbol, to: ClaimMode.self)
    }()
    static var supportsSeize: Bool { mode != nil }

    /// Only contention warrants a retry. After an explicit quit, try immediately
    /// and then in short bursts to beat a possible camera service relaunch.
    static func retry<T>(afterRelease: Bool,
                         wait: (UInt32) -> Void = { usleep($0 * 1000) },
                         attempt: () throws -> T) throws -> T {
        let delays: [UInt32] = afterRelease
            ? [4, 8, 16, 32, 64, 125, 250, 500, 750, 1000] : [25, 100]
        for delay in delays {
            do { return try attempt() }
            catch is MTPBusy { wait(delay) }
        }
        return try attempt()
    }

    /// Call only on queue. No probe of other devices between release and open.
    static func open(_ device: AndroidDevice, seize: Bool, afterRelease: Bool) throws
        -> UnsafeMutablePointer<LIBMTP_mtpdevice_t> {
        LIBMTP_Init()
        LIBMTP_Set_Debug(0)
        var raw = LIBMTP_raw_device_t()
        raw.bus_location = device.busLocation
        raw.devnum = device.devNumber
        if let known = AndroidDeviceScanner.entry(device.vendorID, device.productID) {
            raw.device_entry = known
        } else {
            raw.device_entry.vendor_id = device.vendorID
            raw.device_entry.product_id = device.productID
        }
        let number = seize ? device.mtpInterface.map(Int32.init) ?? -1 : -1
        return try retry(afterRelease: afterRelease) {
            if device.usbSession != 0 && USBOccupancy.snapshot(device) == nil {
                throw MTPError.disconnected
            }
            // Both calls must run on the same thread as the synchronous open.
            // The driver only uses OpenSeize after an ordinary claim is refused.
            _ = mode?(device.usbSession, number)
            let handle = LIBMTP_Open_Raw_Device_Uncached(&raw)
            let result = mode?(0, -1)
            if let handle { return handle }
            if result == 2 { throw MTPError.disconnected }
            let current = USBOccupancy.snapshot(device)
            if device.usbSession != 0 && current == nil { throw MTPError.disconnected }
            if result == 1 {
                throw MTPBusy(clients: current?.clients ?? [])
            }
            if result == 3 || (result == nil && current?.clients.isEmpty == false) {
                throw MTPError.deviceBusy
            }
            throw MTPError.openFailed
        }
    }
}

/// Snapshot before confirmation and re-read immediately before sending anything.
/// Never match a process by a display name, or send to a process group.
struct MTPReleaseTarget: Equatable {
    let client: USBOccupancy.Client
    let start: UInt64
    let path: String

    static func read(_ client: USBOccupancy.Client) -> Self? {
        guard client.pid > 1, client.pid != getpid() else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        var path = [CChar](repeating: 0, count: 4096)
        guard proc_pidinfo(client.pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_uid == getuid(), info.pbi_ruid == getuid(),
              proc_pidpath(client.pid, &path, UInt32(path.count)) > 0 else { return nil }
        return Self(client: client, start: info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec,
                    path: String(cString: path))
    }

    private var isCameraService: Bool { path == "/usr/libexec/ptpcamerad" }

    func canRelease(current: Self?, clients: [USBOccupancy.Client], regularApp: Bool) -> Bool {
        current == self && clients.contains(client) &&
            (isCameraService || (regularApp && path.contains(".app/Contents/MacOS/") &&
                                 !path.hasPrefix("/System/Library/")))
    }

    @MainActor static func candidates(_ busy: MTPBusy) -> [Self] {
        let eligible: [Self] = busy.clients.compactMap { client in
            guard let target = read(client) else { return nil }
            let app = NSRunningApplication(processIdentifier: client.pid)
            return target.canRelease(current: target, clients: busy.clients,
                                     regularApp: app?.activationPolicy == .regular) ? target : nil
        }
        // Prefer the system camera helper to quitting an entire user app.
        return eligible.sorted { $0.isCameraService && !$1.isCameraService }
    }

    /// Only called from a separate confirmation sheet naming this exact process.
    @MainActor func requestExit(for device: AndroidDevice, force: Bool) throws {
        guard device.usbSession != 0, device.mtpInterface != nil,
              let snapshot = USBOccupancy.snapshot(device) else { throw MTPError.disconnected }
        let app = NSRunningApplication(processIdentifier: client.pid)
        guard canRelease(current: Self.read(client), clients: snapshot.clients,
                         regularApp: app?.activationPolicy == .regular) else {
            throw MTPError(message: "The USB client changed. Connect again to check the current owner.")
        }
        let sent: Bool
        if isCameraService {
            sent = kill(client.pid, force ? SIGKILL : SIGTERM) == 0
        } else {
            sent = (force ? app?.forceTerminate() : app?.terminate()) == true
        }
        if !sent { throw MTPError(message: "macOS could not quit the selected process.") }
    }
}
