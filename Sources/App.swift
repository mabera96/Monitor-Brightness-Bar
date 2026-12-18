import AppKit
import ServiceManagement
import SwiftUI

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
    @Published var launchAtLogin = SMAppService.mainApp.status == .enabled

    private var ddc: [CGDirectDisplayID: DDCService] = [:]
    private var lastWrite: [CGDirectDisplayID: Date] = [:]

    var average: Double {
        screens.isEmpty ? 0 : screens.map(\.value).reduce(0, +) / Double(screens.count)
    }

    func reload() {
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
            let kind: Kind = ddc[id] != nil ? .ddc : .software
            return Screen(id: id, name: Self.name(for: id) ?? "External Display", kind: kind,
                          value: previous[id]?.value ?? 1)
        }
        refreshExternal(force: true)
    }

    /// Re-reads values the user may have changed elsewhere (brightness keys, monitor buttons).
    func refresh() {
        for i in screens.indices where screens[i].kind == .builtIn {
            if let v = BuiltInBrightness.get(screens[i].id) { screens[i].value = v }
        }
        refreshExternal(force: false)
    }

    private func refreshExternal(force: Bool) {
        for screen in screens where screen.kind == .ddc {
            guard let service = ddc[screen.id] else { continue }
            if !force, let last = lastWrite[screen.id], Date().timeIntervalSince(last) < 3 { continue }
            let id = screen.id
            service.readBrightness { reading in
                DispatchQueue.main.async {
                    guard let index = self.screens.firstIndex(where: { $0.id == id }) else { return }
                    if let reading {
                        self.screens[index].value = Double(reading.current) / Double(reading.max)
                    } else if force {
                        // Monitor did not answer DDC: fall back to dimming the picture.
                        self.screens[index].kind = .software
                    }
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
        for screen in screens { set(screen.id, to: value) }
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
                              value: model.average) { model.setAll(to: $0) }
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

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "sun.max.fill", accessibilityDescription: "Brightness")
            button.action = #selector(togglePopover)
            button.target = self
        }

        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView: PanelView(model: model))

        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.model.reload() }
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
