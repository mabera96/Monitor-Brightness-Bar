// Checks the system calls BrightnessBar depends on, without visibly changing any screen:
// every write sets a display to the level it already has.
import AppKit

@main
enum SelfTest {
    nonisolated(unsafe) static var failures = 0
    nonisolated(unsafe) static var warnings = 0

    static func pass(_ s: String) { print("PASS  \(s)") }
    static func warn(_ s: String) { warnings += 1; print("WARN  \(s)") }
    static func fail(_ s: String) { failures += 1; print("FAIL  \(s)") }

    static func main() {
        MainActor.assumeIsolated { run() }
        print("RESULT failures=\(failures) warnings=\(warnings)")
        exit(failures == 0 ? 0 : 1)
    }

    @MainActor
    static func run() {
        _ = NSApplication.shared
        var count: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetOnlineDisplayList(count, &ids, &count)
        ids = ids.filter { CGDisplayMirrorsDisplay($0) == kCGNullDirectDisplay }
        let names = Dictionary(uniqueKeysWithValues: NSScreen.screens.compactMap { screen -> (CGDirectDisplayID, String)? in
            guard let n = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            return (n.uint32Value, screen.localizedName)
        })
        print("INFO  displays: \(ids.map { names[$0] ?? "display \($0)" }.joined(separator: ", "))")

        // Built-in display (private DisplayServices framework).
        for id in ids where CGDisplayIsBuiltin(id) != 0 {
            guard let value = BuiltInBrightness.get(id) else {
                fail("built-in: DisplayServicesGetBrightness unavailable or failed"); continue
            }
            guard BuiltInBrightness.set(id, value) else {
                fail("built-in: DisplayServicesSetBrightness failed"); continue
            }
            let after = BuiltInBrightness.get(id) ?? -1
            if abs(after - value) < 0.02 {
                pass(String(format: "built-in: read %.0f%%, wrote the same value, read back %.0f%%", value * 100, after * 100))
            } else {
                fail(String(format: "built-in: wrote %.2f but read back %.2f", value, after))
            }
        }
        if !ids.contains(where: { CGDisplayIsBuiltin($0) != 0 }) {
            warn("built-in display not online (lid closed?); built-in check skipped")
        }

        // External displays over DDC/CI.
        let externals = ids.filter { CGDisplayIsBuiltin($0) == 0 }
        if externals.isEmpty { warn("no external monitor connected; DDC checks skipped") }
        let services = DDCService.servicesByDisplay(for: externals)
        for id in externals {
            let name = names[id] ?? "display \(id)"
            guard let service = services[id] else {
                warn("\(name): no DDC service matched; the app would use software dimming"); continue
            }
            let sem = DispatchSemaphore(value: 0)
            var first: (current: Int, max: Int)?
            service.readBrightness { first = $0; sem.signal() }
            sem.wait()
            guard let first else { fail("\(name): DDC read failed"); continue }
            service.setBrightness(fraction: Double(first.current) / Double(first.max))
            usleep(400_000)
            var second: (current: Int, max: Int)?
            service.readBrightness { second = $0; sem.signal() }
            sem.wait()
            if let second, second.current == first.current {
                pass("\(name): DDC read \(first.current)/\(first.max), wrote the same value, read back \(second.current)")
            } else {
                fail("\(name): DDC write check failed (before \(first.current), after \(second.map { "\($0.current)" } ?? "no reply"))")
            }
        }

        // Brightness key decoding.
        let cases: [(Int, Int, Bool?, Bool?)] = [(2, 0x0A, true, true), (3, 0x0A, false, true), (3, 0x0B, false, false), (16, 0x0A, nil, nil)]
        var keysOK = true
        for (code, state, up, down) in cases {
            let data1 = (code << 16) | (state << 8)
            guard let ns = NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: [], timestamp: 0,
                                               windowNumber: 0, context: nil, subtype: 8, data1: data1, data2: -1),
                  let cg = ns.cgEvent else { keysOK = false; continue }
            let key = BrightnessKey(cg)
            if key?.isUp != up || key?.isDown != down { keysOK = false }
        }
        keysOK ? pass("brightness key events decode correctly") : fail("brightness key events no longer decode as expected")
    }
}
