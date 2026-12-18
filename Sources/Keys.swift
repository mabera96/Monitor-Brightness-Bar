import AppKit
import ApplicationServices
import SwiftUI

// MARK: - Brightness key interception

/// Watches the keyboard's brightness keys. When the mouse is on an external display it
/// swallows the key and calls `onStep` for that display. On the built-in display it lets
/// macOS handle the key as usual.
@MainActor
final class BrightnessKeys {
    /// (display under the mouse, up?, fine step?) -> true if the key was handled.
    var onStep: (CGDirectDisplayID, Bool, Bool) -> Bool = { _, _, _ in false }
    /// Called after macOS handles a key on the built-in display.
    var onBuiltInKey: () -> Void = {}
    /// Called when the tap starts or stops (for example after permission is granted).
    var onStateChange: () -> Void = {}

    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var trustTimer: Timer?

    var isRunning: Bool { tap != nil }
    var isTrusted: Bool { AXIsProcessTrusted() }

    func start(prompt: Bool) {
        guard tap == nil else { return }
        if !AXIsProcessTrusted() {
            if prompt {
                let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
                AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
            }
            waitForTrust()
            return
        }

        let systemDefined = CGEventMask(1) << 14 // NX_SYSDEFINED: media and brightness keys
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: systemDefined,
            callback: { _, type, event, refcon in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let keys = Unmanaged<BrightnessKeys>.fromOpaque(refcon).takeUnretainedValue()
                return MainActor.assumeIsolated { keys.handle(type: type, event: event) }
            },
            userInfo: refcon)
        else {
            waitForTrust()
            return
        }
        self.tap = tap
        runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        trustTimer?.invalidate()
        trustTimer = nil
        onStateChange()
    }

    func stop() {
        trustTimer?.invalidate()
        trustTimer = nil
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let runLoopSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes) }
        tap = nil
        runLoopSource = nil
        onStateChange()
    }

    /// Checks every 2 seconds until the user allows BrightnessBar in Accessibility settings.
    private func waitForTrust() {
        guard trustTimer == nil else { return }
        trustTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, AXIsProcessTrusted() else { return }
                self.trustTimer?.invalidate()
                self.trustTimer = nil
                self.start(prompt: false)
            }
        }
        onStateChange()
    }

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return pass
        }
        guard type.rawValue == 14, let key = BrightnessKey(event) else { return pass }

        let mouse = CGEvent(source: nil)?.location ?? event.location
        var display: CGDirectDisplayID = 0
        var count: UInt32 = 0
        guard CGGetDisplaysWithPoint(mouse, 1, &display, &count) == .success, count > 0 else { return pass }

        if CGDisplayIsBuiltin(display) != 0 {
            if !key.isDown { onBuiltInKey() }
            return pass
        }
        if key.isDown {
            let fine = event.flags.contains(.maskAlternate) && event.flags.contains(.maskShift)
            return onStep(display, key.isUp, fine) ? nil : pass
        }
        return nil // swallow the matching key release too
    }
}

/// A decoded NX_SYSDEFINED brightness key event.
struct BrightnessKey {
    let isUp: Bool
    let isDown: Bool

    private static let auxControlButtons: Int16 = 8 // NSEvent subtype for special keys
    private static let brightnessUp = 2             // NX_KEYTYPE_BRIGHTNESS_UP
    private static let brightnessDown = 3           // NX_KEYTYPE_BRIGHTNESS_DOWN

    init?(_ event: CGEvent) {
        guard let ns = NSEvent(cgEvent: event), ns.type == .systemDefined,
              ns.subtype.rawValue == Self.auxControlButtons else { return nil }
        self.init(data1: ns.data1)
    }

    init?(data1: Int) {
        let keyCode = (data1 & 0xFFFF_0000) >> 16
        guard keyCode == Self.brightnessUp || keyCode == Self.brightnessDown else { return nil }
        isUp = keyCode == Self.brightnessUp
        isDown = (data1 & 0xFF00) >> 8 == 0x0A // 0x0A key down, 0x0B key up
    }
}

// MARK: - On-screen level indicator

@MainActor
final class BrightnessHUD {
    private final class State: ObservableObject {
        @Published var value: Double = 0
        @Published var name = ""
    }

    private struct HUDView: View {
        @ObservedObject var state: State
        var body: some View {
            HStack(spacing: 10) {
                Image(systemName: "sun.max.fill").font(.system(size: 15, weight: .semibold))
                VStack(alignment: .leading, spacing: 4) {
                    Text(state.name).font(.system(size: 11, weight: .medium)).lineLimit(1)
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(.primary.opacity(0.15))
                            Capsule().fill(.primary).frame(width: max(6, geo.size.width * state.value))
                        }
                    }
                    .frame(height: 6)
                }
                Text("\(Int((state.value * 100).rounded()))%")
                    .font(.system(size: 12, weight: .medium).monospacedDigit())
                    .frame(width: 38, alignment: .trailing)
            }
            .padding(.horizontal, 16)
            .frame(width: 260, height: 54)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
    }

    private let state = State()
    private var panel: NSPanel?
    private var hideWork: DispatchWorkItem?

    func show(value: Double, name: String, on display: CGDirectDisplayID) {
        guard let screen = NSScreen.screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display
        }) else { return }
        state.value = value
        state.name = name

        let panel = self.panel ?? makePanel()
        self.panel = panel
        let size = NSSize(width: 260, height: 54)
        let area = screen.visibleFrame
        panel.setFrame(NSRect(x: area.maxX - size.width - 14, y: area.maxY - size.height - 10,
                              width: size.width, height: size.height), display: true)
        panel.alphaValue = 1
        panel.orderFrontRegardless()

        hideWork?.cancel()
        let work = DispatchWorkItem { [weak panel] in
            NSAnimationContext.runAnimationGroup({ $0.duration = 0.3; panel?.animator().alphaValue = 0 }) {
                MainActor.assumeIsolated { panel?.orderOut(nil) }
            }
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4, execute: work)
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.overlayWindow)))
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.contentView = NSHostingView(rootView: HUDView(state: state))
        return panel
    }
}
