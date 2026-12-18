# BrightnessBar

A small macOS menu bar app that controls brightness on your Mac's built-in display and on external monitors from one place.

- **Built-in display:** uses the same system brightness control as the brightness keys.
- **External monitors:** changes the monitor's real backlight over DDC/CI, the protocol most monitors support for their on-screen menu settings.
- **Fallback:** if a monitor doesn't respond to DDC, BrightnessBar dims the picture in software instead and labels it "Software dimming".
- One slider per display, plus an "All displays" slider that sets every display at once. It moves only when you drag it.
- Picks up monitors as you plug them in or unplug them, and gives a new monitor a few seconds to answer DDC before falling back to software dimming.
- **Brightness keys follow the mouse:** press the brightness keys and the display under the mouse changes. On the built-in display macOS handles the keys as usual. On an external display BrightnessBar takes the key, changes that monitor in 16 steps (64 with Option-Shift) and shows a small level indicator in its top-right corner. You can turn this off in the panel.
- Optional "Open at login" switch.

## Requirements

- Apple Silicon Mac (M1 or later)
- macOS 14 or later
- Xcode or the Xcode Command Line Tools (for `swiftc`)

## Build and install

```bash
git clone https://github.com/mabera96/Monitor-Brightness-Bar.git
cd Monitor-Brightness-Bar
./build.sh            # builds build/BrightnessBar.app
./build.sh --install  # builds, copies to /Applications, and launches it
```

The app is ad-hoc signed. It runs from your own build without extra steps.

The brightness-key feature needs Accessibility permission (System Settings → Privacy & Security → Accessibility). macOS asks the first time. An ad-hoc signature changes with every build, so after you rebuild, remove BrightnessBar from that list and allow it again.

## Checking it after a macOS update

```bash
./selftest.sh               # run every check
./selftest.sh --if-updated  # run only if macOS changed since the last passing run
```

The self-test builds the app, checks the built-in display and each monitor's DDC connection by writing the level each display already has (so nothing visibly changes), checks brightness-key decoding, and confirms the installed app launches. A run with a monitor unplugged is marked incomplete, so the next run tries again.

## How it works

| Display | Method |
| --- | --- |
| Built-in | `DisplayServicesGetBrightness` / `DisplayServicesSetBrightness` from the private DisplayServices framework |
| External | DDC/CI VCP code `0x10` (luminance) sent over I²C with `IOAVServiceWriteI2C` / `IOAVServiceReadI2C` |
| External, no DDC | `CGSetDisplayTransferByFormula` gamma dimming |
| Brightness keys | A `CGEventTap` on system-defined events (`NX_KEYTYPE_BRIGHTNESS_UP/DOWN`), routed by the display under the cursor |

External monitors are matched to their I²C service by walking the I/O Registry and comparing each framebuffer's vendor, product and serial numbers with the CoreGraphics display.

## Limitations

- macOS has no public API for this. The private calls it uses could change in a future macOS release.
- Some monitors, docks and adapters block DDC. Those monitors fall back to software dimming.
- Software dimming replaces Night Shift's warm tint on that display while it is dimmed.
- Intel Macs are not supported.

## License

MIT
