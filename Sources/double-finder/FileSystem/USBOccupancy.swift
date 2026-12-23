import Foundation
import IOKit

/// Registry snapshots never claim the phone. A user client is evidence of an
/// open handle, not proof of exclusivity. Only a failed claim can establish that.
enum USBOccupancy {
    struct Client: Hashable {
        let pid: pid_t
        let name: String

        static func parse(_ creator: String, excluding ownPID: pid_t) -> Client? {
            let parts = creator.split(separator: ",", maxSplits: 1).map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            guard parts.count == 2, parts[0].hasPrefix("pid "),
                  let pid = pid_t(parts[0].dropFirst(4)), pid > 1, pid != ownPID,
                  !parts[1].isEmpty else { return nil }
            return Client(pid: pid, name: parts[1])
        }
    }

    struct Device {
        let device: AndroidDevice
        let clients: [Client]
        var holders: [String] { Array(Set(clients.map(\.name))).sorted() }
    }

    static func snapshot(_ target: AndroidDevice) -> Device? {
        mtpDevices().first { $0.device.matches(target) }
    }

    /// libusb/Darwin derives bus from the high byte of locationID, and devnum
    /// from USB Address. Two phones with the same VID/PID are independent.
    static func mtpDevices() -> [Device] {
        guard let matching = IOServiceMatching("IOUSBHostDevice") else { return [] }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS
        else { return [] }
        defer { IOObjectRelease(iterator) }

        var found: [Device] = []
        while case let node = IOIteratorNext(iterator), node != 0 {
            defer { IOObjectRelease(node) }
            guard let vendor = number(node, "idVendor")?.uint16Value,
                  let product = number(node, "idProduct")?.uint16Value,
                  let location = number(node, "locationID")?.uint32Value,
                  let address = number(node, "USB Address")?.uint8Value,
                  let session = number(node, "sessionID")?.uint64Value, session != 0 else { continue }

            let known = AndroidDeviceScanner.entry(vendor, product)
            let name = stringProperty(node, "USB Product Name") ?? registryName(of: node)
            var interfaces: [(UInt8, [Client])] = []
            forEachChild(node) { child in
                guard let index = number(child, "bInterfaceNumber")?.uint8Value else { return }
                let image = number(child, "bInterfaceClass")?.intValue == 6 &&
                    number(child, "bInterfaceSubClass")?.intValue == 1 &&
                    number(child, "bInterfaceProtocol")?.intValue == 1
                let mtp = registryName(of: child).uppercased() == "MTP" ||
                    stringProperty(child, "USB Interface Name")?.uppercased() == "MTP"
                // Never offer a takeover just because a camera speaks PTP.
                guard mtp || (image && (known != nil || name.localizedCaseInsensitiveContains("android")))
                else { return }
                interfaces.append((index, clients(of: child)))
            }
            guard !interfaces.isEmpty || known != nil else { continue }
            // No unambiguous interface? Normal opens remain available, but no seizure.
            let interface = interfaces.count == 1 ? interfaces[0] : nil
            let device = AndroidDevice(
                vendor: known?.vendor.map { String(cString: $0) } ?? "",
                product: known?.product.map { String(cString: $0) } ?? name,
                vendorID: vendor, productID: product, busLocation: location >> 24,
                devNumber: address, rawIndex: found.count, usbSession: session,
                mtpInterface: interface?.0)
            found.append(Device(device: device, clients: interface?.1 ?? []))
        }
        return found
    }

    /// Only direct clients of this particular MTP interface are actionable.
    /// Device-wide handles and adjacent interfaces such as ADB are unrelated.
    private static func clients(of interface: io_registry_entry_t) -> [Client] {
        var found = Set<Client>()
        forEachChild(interface) { child in
            guard className(of: child).hasSuffix("InterfaceUserClient"),
                  let creator = stringProperty(child, "IOUserClientCreator"),
                  let client = Client.parse(creator, excluding: getpid()) else { return }
            found.insert(client)
        }
        return found.sorted { $0.pid < $1.pid }
    }

    private static func forEachChild(_ node: io_registry_entry_t, _ body: (io_registry_entry_t) -> Void) {
        var children: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(node, kIOServicePlane, &children) == KERN_SUCCESS else { return }
        defer { IOObjectRelease(children) }
        while case let child = IOIteratorNext(children), child != 0 {
            defer { IOObjectRelease(child) }
            body(child)
        }
    }

    private static func number(_ node: io_registry_entry_t, _ key: String) -> NSNumber? {
        IORegistryEntryCreateCFProperty(node, key as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? NSNumber
    }

    private static func stringProperty(_ entry: io_registry_entry_t, _ key: String) -> String? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? String
    }

    private static func className(of entry: io_registry_entry_t) -> String {
        var buffer = [CChar](repeating: 0, count: 128)
        guard IOObjectGetClass(entry, &buffer) == KERN_SUCCESS else { return "" }
        return String(cString: buffer)
    }

    private static func registryName(of entry: io_registry_entry_t) -> String {
        var buffer = [CChar](repeating: 0, count: 128)
        guard IORegistryEntryGetName(entry, &buffer) == KERN_SUCCESS else { return "" }
        return String(cString: buffer)
    }

}
