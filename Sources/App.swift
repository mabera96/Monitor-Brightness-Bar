import AppKit
import ServiceManagement
import SwiftUI
import os

// MARK: - Model

@MainActor
final class BrightnessModel: ObservableObject {
    enum Kind { case builtIn, ddc, software }

    struct Screen: Identifiable {
        let id: CGDirectDisplayID
        let name: String
        var kind: Kind
        var value: Double
    }

    @Published var screens: [Screen] = []
    /// The "All displays" slider. It has its own value and moves only when you drag it,
    /// so changing one display never moves it.
    @Published var master: Double = 1
    @Published var launchAtLogin = SMAppService.mainApp.status == .enabled
    /// Brightness keys adjust whichever display the mouse is on.
    @Published var keysFollowMouse = UserDefaults.standard.object(forKey: "keysFollowMouse") as? Bool ?? true
    @Published private(set) var keysActive = false

    private let keys = BrightnessKeys()
    private let hud = BrightnessHUD()

    private let log = Logger(subsystem: "com.mabera.BrightnessBar", category: "brightness")
    private var ddc: [CGDirectDisplayID: DDCService] = [:]
    private var lastWrite: [CGDirectDisplayID: Date] = [:]
    private var pendingReload: DispatchWorkItem?
    private var masterInitialized = false

    /// Coalesces bursts of display-change notifications and gives a newly connected
    /// monitor time to finish waking before it is probed over DDC.
    func scheduleReload(after delay: TimeInterval = 1.5, retryMissing: Bool = true) {
        pendingReload?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.reload(retryMissing: retryMissing) }
        }
        pendingReload = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func reload(retryMissing: Bool = true) {
        var count: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetOnlineDisplayList(count, &ids, &count)
        ids = ids.filter { CGDisplayMirrorsDisplay($0) == kCGNullDirectDisplay }

        let externals = ids.filter { CGDisplayIsBuiltin($0) == 0 }
        ddc = DDCService.servicesByDisplay(for: externals)

        let previous = Dictionary(uniqueKeysWithValues: screens.map { ($0.id, $0) })
        screens = ids.sorted { CGDisplayIsBuiltin($0) > CGDisplayIsBuiltin($1) }.map { id in
            if CGDisplayIsBuiltin(id) != 0 {
                return Screen(id: id, name: Self.name(for: id) ?? "Built-in Display", kind: .builtIn,
                              value: BuiltInBrightness.get(id) ?? 1)
            }
            // Start as DDC whenever a service exists; only repeated failed reads demote it.
            let kind: Kind = ddc[id] != nil ? .ddc : .software
            return Screen(id: id, name: Self.name(for: id) ?? "External Display", kind: kind,
                          value: previous[id]?.value ?? 1)
        }
        log.info("reload: \(self.screens.map { "\($0.id) \($0.name) \(String(describing: $0.kind))" }.joined(separator: ", "), privacy: .public)")

        // A display that left software mode keeps its dimmed gamma unless it is reset.
        let leftSoftware = previous.values.contains { old in
            old.kind == .software && screens.first(where: { $0.id == old.id })?.kind != .software
        }
        if leftSoftware { reapplySoftwareDimming() }

        if !masterInitialized, !screens.isEmpty {
            masterInitialized = true
            // Start the "All displays" slider at the average once the first DDC reads are in.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                self.master = self.screens.map(\.value).reduce(0, +) / Double(max(self.screens.count, 1))
            }
        }

        for screen in screens where screen.kind == .ddc { probe(screen.id, attemptsLeft: 4, demoteOnFailure: true) }

        // A monitor that was just plugged in may not have its DDC service registered yet.
        if retryMissing, externals.contains(where: { ddc[$0] == nil }) {
            scheduleReload(after: 3, retryMissing: false)
        }
    }

    /// Re-reads values the user may have changed elsewhere (brightness keys, monitor buttons).
    func refresh() {
        for i in screens.indices where screens[i].kind == .builtIn {
            if let v = BuiltInBrightness.get(screens[i].id) { screens[i].value = v }
        }
        for screen in screens where screen.kind == .ddc {
            if let last = lastWrite[screen.id], Date().timeIntervalSince(last) < 3 { continue }
            probe(screen.id, attemptsLeft: 1, demoteOnFailure: false)
        }
    }

    /// Reads a DDC display's brightness. After a reload it retries, a second apart, before
    /// deciding the monitor has no DDC and falling back to software dimming.
    private func probe(_ id: CGDirectDisplayID, attemptsLeft: Int, demoteOnFailure: Bool) {
        guard let service = ddc[id] else { return }
        service.readBrightness { reading in
            DispatchQueue.main.async {
                guard let index = self.screens.firstIndex(where: { $0.id == id }),
                      self.screens[index].kind == .ddc, self.ddc[id] === service else { return }
                if let reading {
                    if let last = self.lastWrite[id], Date().timeIntervalSince(last) < 3 { return }
                    self.screens[index].value = Double(reading.current) / Double(reading.max)
                } else if attemptsLeft > 1 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                        self.probe(id, attemptsLeft: attemptsLeft - 1, demoteOnFailure: demoteOnFailure)
                    }
                } else if demoteOnFailure {
                    self.log.error("display \(id) did not answer DDC; using software dimming")
                    self.screens[index].kind = .software
                }
            }
        }
    }

    func set(_ id: CGDirectDisplayID, to value: Double) {
        guard let index = screens.firstIndex(where: { $0.id == id }) else { return }
        let v = min(max(value, 0), 1)
        screens[index].value = v
        lastWrite[id] = Date()
        switch screens[index].kind {
        case .builtIn: BuiltInBrightness.set(id, v)
        case .ddc: ddc[id]?.setBrightness(fraction: v)
        case .software: GammaDimmer.set(id, v)
        }
    }

    func setAll(to value: Double) {
        master = value
        log.debug("set all to \(value)")
        for screen in screens { set(screen.id, to: value) }
    }

    /// Resets every display's gamma, then dims again only the displays still in software mode.
    private func reapplySoftwareDimming() {
        GammaDimmer.restoreAll()
        for screen in screens where screen.kind == .software && screen.value < 1 {
            GammaDimmer.set(screen.id, screen.value)
        }
    }

    // MARK: Brightness keys

    func startKeys() {
        keys.onStep = { [weak self] id, up, fine in self?.step(id, up: up, fine: fine) ?? false }
        keys.onBuiltInKey = { [weak self] in
            // macOS changed the built-in display; pick up the new level for the panel.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { self?.refreshBuiltIn() }
        }
        keys.onStateChange = { [weak self] in
            guard let self else { return }
            self.keysActive = self.keys.isRunning
        }
        if keysFollowMouse { keys.start(prompt: true) }
    }

    func setKeysFollowMouse(_ on: Bool) {
        keysFollowMouse = on
        UserDefaults.standard.set(on, forKey: "keysFollowMouse")
        if on { keys.start(prompt: true) } else { keys.stop() }
    }

    func openAccessibilitySettings() {
        keys.start(prompt: true)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    /// One brightness-key press on an external display: 16 steps, or 64 with Option-Shift,
    /// snapped to the step grid the way macOS does for the built-in display.
    func step(_ id: CGDirectDisplayID, up: Bool, fine: Bool) -> Bool {
        guard let screen = screens.first(where: { $0.id == id }), screen.kind != .builtIn else { return false }
        let size = fine ? 1.0 / 64 : 1.0 / 16
        // Snap to the grid, but always move by at least half a step.
        let target = up
            ? floor((screen.value + 1.5 * size) / size) * size
            : ceil((screen.value - 1.5 * size) / size) * size
        set(id, to: target)
        let value = screens.first(where: { $0.id == id })?.value ?? target
        hud.show(value: value, name: screen.name, on: id)
        return true
    }

    private func refreshBuiltIn() {
        for i in screens.indices where screens[i].kind == .builtIn {
            if let v = BuiltInBrightness.get(screens[i].id) { screens[i].value = v }
        }
    }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            NSLog("BrightnessBar: launch at login change failed: \(error)")
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    private static func name(for id: CGDirectDisplayID) -> String? {
        NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
        }?.localizedName
    }
}

// MARK: - UI

struct BrightnessRow: View {
    let icon: String
    let title: String
    let subtitle: String?
    let value: Double
    let onChange: (Double) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: icon).frame(width: 18).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 13, weight: .medium)).lineLimit(1)
                    if let subtitle {
                        Text(subtitle).font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Text("\(Int((value * 100).rounded()))%")
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 6) {
                Image(systemName: "sun.min").font(.system(size: 10)).foregroundStyle(.secondary)
                Slider(value: Binding(get: { value }, set: onChange), in: 0...1)
                    .controlSize(.small)
                Image(systemName: "sun.max").font(.system(size: 12)).foregroundStyle(.secondary)
            }
        }
    }
}

struct PanelView: View {
    @ObservedObject var model: BrightnessModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Brightness").font(.headline)
                Spacer()
                Button { model.reload() } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless)
                    .help("Rescan displays")
            }

            if model.screens.count > 1 {
                BrightnessRow(icon: "rectangle.on.rectangle", title: "All displays", subtitle: nil,
                              value: model.master) { model.setAll(to: $0) }
                Divider()
            }

            ForEach(model.screens) { screen in
                BrightnessRow(
                    icon: screen.kind == .builtIn ? "laptopcomputer" : "display",
                    title: screen.name,
                    subtitle: screen.kind == .software ? "Software dimming (no DDC)" : nil,
                    value: screen.value
                ) { model.set(screen.id, to: $0) }
            }

            if model.screens.isEmpty {
                Text("No displays found.").foregroundStyle(.secondary)
            }

            Divider()

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Brightness keys follow the mouse")
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { model.keysFollowMouse },
                        set: { model.setKeysFollowMouse($0) }))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                }
                if model.keysFollowMouse && !model.keysActive {
                    HStack(spacing: 6) {
                        Text("Needs Accessibility permission.").foregroundStyle(.secondary)
                        Button("Open Settings") { model.openAccessibilitySettings() }
                            .buttonStyle(.link)
                    }
                    .font(.system(size: 11))
                }
            }
            .font(.system(size: 12))

            HStack {
                Toggle("Open at login", isOn: Binding(
                    get: { model.launchAtLogin },
                    set: { model.setLaunchAtLogin($0) }))
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
                    .buttonStyle(.borderless)
            }
            .font(.system(size: 12))
        }
        .padding(16)
        .frame(width: 300)
    }
}

// MARK: - App

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let model = BrightnessModel()
    private var statusItem: NSStatusItem!
    private let popover = NSPopover()

    func applicationDidFinishLaunching(_ notification: Notification) {
        model.reload()
        model.startKeys()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "circle.lefthalf.filled", accessibilityDescription: "Brightness")
            button.action = #selector(togglePopover)
            button.target = self
        }

        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView: PanelView(model: model))

        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.model.scheduleReload() }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if model.screens.contains(where: { $0.kind == .software }) { GammaDimmer.restoreAll() }
    }

    @objc private func togglePopover() {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            model.refresh()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }
}

@main
enum BrightnessBarApp {
    static func main() {
        MainActor.assumeIsolated {
            let app = NSApplication.shared
            let delegate = AppDelegate()
            app.delegate = delegate
            app.setActivationPolicy(.accessory)
            withExtendedLifetime(delegate) { app.run() }
        }
    }
}
