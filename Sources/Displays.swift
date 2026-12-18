import AppKit
import CoreGraphics
import Foundation
import IOKit

// MARK: - Built-in display (private DisplayServices framework)

enum BuiltInBrightness {
    private typealias GetFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias SetFn = @convention(c) (CGDirectDisplayID, Float) -> Int32

    private static let handle = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_NOW)
    private static let getFn: GetFn? = handle.flatMap { dlsym($0, "DisplayServicesGetBrightness") }.map { unsafeBitCast($0, to: GetFn.self) }
    private static let setFn: SetFn? = handle.flatMap { dlsym($0, "DisplayServicesSetBrightness") }.map { unsafeBitCast($0, to: SetFn.self) }

    static func get(_ id: CGDirectDisplayID) -> Double? {
        guard let getFn else { return nil }
        var value: Float = 0
        return getFn(id, &value) == 0 ? Double(value) : nil
    }

    @discardableResult
    static func set(_ id: CGDirectDisplayID, _ value: Double) -> Bool {
        guard let setFn else { return false }
        return setFn(id, Float(min(max(value, 0), 1))) == 0
    }
}

// MARK: - External displays over DDC/CI (Apple Silicon IOAVService)

final class DDCService: @unchecked Sendable {
    private typealias CreateFn = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
    private typealias I2CFn = @convention(c) (CFTypeRef, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn

    private static let iokit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW)
    private static let createFn: CreateFn? = iokit.flatMap { dlsym($0, "IOAVServiceCreateWithService") }.map { unsafeBitCast($0, to: CreateFn.self) }
    private static let writeFn: I2CFn? = iokit.flatMap { dlsym($0, "IOAVServiceWriteI2C") }.map { unsafeBitCast($0, to: I2CFn.self) }
    private static let readFn: I2CFn? = iokit.flatMap { dlsym($0, "IOAVServiceReadI2C") }.map { unsafeBitCast($0, to: I2CFn.self) }

    private static let address: UInt32 = 0x37
    private static let subaddress: UInt32 = 0x51
    private static let brightnessCode: UInt8 = 0x10

    private let service: CFTypeRef
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var pending: Int?
    private var writing = false
    private(set) var maxValue = 100

    init?(ioService: io_service_t, label: String) {
        guard let createFn = Self.createFn, let av = createFn(kCFAllocatorDefault, ioService)?.takeRetainedValue() else { return nil }
        service = av
        queue = DispatchQueue(label: "ddc.\(label)")
    }

    /// Reads brightness on the service's serial queue, so reads never interleave with writes.
    func readBrightness(completion: @escaping @Sendable ((current: Int, max: Int)?) -> Void) {
        queue.async { completion(self.readNow()) }
    }

    private func readNow() -> (current: Int, max: Int)? {
        guard let writeFn = Self.writeFn, let readFn = Self.readFn else { return nil }
        for _ in 0..<3 {
            var request: [UInt8] = [0x82, 0x01, Self.brightnessCode, 0]
            request[3] = 0x6E ^ 0x51 ^ 0x82 ^ 0x01 ^ Self.brightnessCode
            guard writeFn(service, Self.address, Self.subaddress, &request, UInt32(request.count)) == kIOReturnSuccess else {
                usleep(50_000); continue
            }
            usleep(50_000)
            var reply = [UInt8](repeating: 0, count: 12)
            guard readFn(service, Self.address, Self.subaddress, &reply, UInt32(reply.count)) == kIOReturnSuccess else {
                usleep(50_000); continue
            }
            var checksum: UInt8 = 0x50
            for byte in reply[0..<10] { checksum ^= byte }
            guard reply[2] == 0x02, reply[3] == 0x00, reply[4] == Self.brightnessCode, checksum == reply[10] else {
                usleep(50_000); continue
            }
            let maximum = Int(reply[6]) << 8 | Int(reply[7])
            let current = Int(reply[8]) << 8 | Int(reply[9])
            guard maximum > 0 else { continue }
            maxValue = maximum
            return (current, maximum)
        }
        return nil
    }

    /// Queues a brightness write. Rapid slider moves coalesce to the latest value.
    func setBrightness(fraction: Double) {
        let value = Int((min(max(fraction, 0), 1) * Double(maxValue)).rounded())
        lock.lock()
        pending = value
        let shouldStart = !writing
        writing = true
        lock.unlock()
        if shouldStart { queue.async { self.drain() } }
    }

    private func drain() {
        while true {
            lock.lock()
            guard let value = pending else { writing = false; lock.unlock(); return }
            pending = nil
            lock.unlock()
            write(value)
            usleep(30_000) // monitors need a short gap between DDC commands
        }
    }

    private func write(_ value: Int) {
        guard let writeFn = Self.writeFn else { return }
        var packet: [UInt8] = [0x84, 0x03, Self.brightnessCode, UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF), 0]
        packet[5] = packet[0..<5].reduce(UInt8(0x6E ^ 0x51)) { $0 ^ $1 }
        for _ in 0..<2 {
            if writeFn(service, Self.address, Self.subaddress, &packet, UInt32(packet.count)) == kIOReturnSuccess { return }
            usleep(20_000)
        }
    }

    // MARK: Matching I/O registry services to CoreGraphics displays

    private struct Candidate {
        var vendor: UInt32?
        var model: UInt32?
        var serial: UInt32?
        let service: io_service_t
    }

    /// Walks the I/O registry in order. Each external DCPAVServiceProxy sits below the
    /// framebuffer whose DisplayAttributes describe the attached monitor.
    static func servicesByDisplay(for displayIDs: [CGDirectDisplayID]) -> [CGDirectDisplayID: DDCService] {
        var iterator = io_iterator_t()
        guard IORegistryCreateIterator(kIOMainPortDefault, kIOServicePlane, IOOptionBits(kIORegistryIterateRecursively), &iterator) == KERN_SUCCESS else { return [:] }
        defer { IOObjectRelease(iterator) }

        var candidates: [Candidate] = []
        var lastAttributes: [String: Any]?
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            var classBuffer = [CChar](repeating: 0, count: 128)
            IOObjectGetClass(entry, &classBuffer)
            let className = String(cString: classBuffer)

            if className == "AppleCLCD2" || className == "IOMobileFramebufferShim" {
                if let attrs = IORegistryEntryCreateCFProperty(entry, "DisplayAttributes" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String: Any] {
                    lastAttributes = attrs["ProductAttributes"] as? [String: Any]
                }
                IOObjectRelease(entry)
            } else if className == "DCPAVServiceProxy" {
                let location = IORegistryEntryCreateCFProperty(entry, "Location" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String
                if location == "External" {
                    candidates.append(Candidate(
                        vendor: (lastAttributes?["LegacyManufacturerID"] as? NSNumber)?.uint32Value,
                        model: (lastAttributes?["ProductID"] as? NSNumber)?.uint32Value,
                        serial: (lastAttributes?["SerialNumber"] as? NSNumber)?.uint32Value,
                        service: entry))
                } else {
                    IOObjectRelease(entry)
                }
                lastAttributes = nil
            } else {
                IOObjectRelease(entry)
            }
        }

        var result: [CGDirectDisplayID: DDCService] = [:]
        var unmatchedDisplays: [CGDirectDisplayID] = []
        for id in displayIDs {
            let vendor = CGDisplayVendorNumber(id), model = CGDisplayModelNumber(id), serial = CGDisplaySerialNumber(id)
            let scored = candidates.enumerated().map { index, c -> (Int, Int) in
                var score = 0
                if c.vendor == vendor { score += 1 }
                if c.model == model { score += 2 }
                if let s = c.serial, s != 0, s == serial { score += 4 }
                return (index, score)
            }
            if let best = scored.max(by: { $0.1 < $1.1 }), best.1 >= 3 {
                let candidate = candidates.remove(at: best.0)
                if let ddc = DDCService(ioService: candidate.service, label: "\(id)") { result[id] = ddc }
                IOObjectRelease(candidate.service)
            } else {
                unmatchedDisplays.append(id)
            }
        }
        // Fallback: pair whatever is left in order.
        for id in unmatchedDisplays where !candidates.isEmpty {
            let candidate = candidates.removeFirst()
            if let ddc = DDCService(ioService: candidate.service, label: "\(id)") { result[id] = ddc }
            IOObjectRelease(candidate.service)
        }
        candidates.forEach { IOObjectRelease($0.service) }
        return result
    }
}

// MARK: - Software dimming fallback (for monitors without DDC)

enum GammaDimmer {
    static func set(_ id: CGDirectDisplayID, _ value: Double) {
        let v = Float(max(value, 0.08))
        CGSetDisplayTransferByFormula(id, 0, v, 1, 0, v, 1, 0, v, 1)
    }

    static func restoreAll() { CGDisplayRestoreColorSyncSettings() }
}
