# BrightnessBar

A small macOS menu bar app that controls brightness on your Mac's built-in display and on external monitors from one place.

- **Built-in display:** uses the same system brightness control as the brightness keys.
- **External monitors:** changes the monitor's real backlight over DDC/CI, the protocol most monitors support for their on-screen menu settings.
- **Fallback:** if a monitor doesn't respond to DDC, BrightnessBar dims the picture in software instead and labels it "Software dimming".
- One slider per display, plus an "All displays" slider that sets every display at once. It moves only when you drag it.
- Picks up monitors as you plug them in or unplug them, and gives a new monitor a few seconds to answer DDC before falling back to software dimming.
- Optional "Open at login" switch.

## Requirements

- Apple Silicon Mac (M1 or later)
- macOS 14 or later
- Xcode or the Xcode Command Line Tools (for `swiftc`)

## Build and install

```bash
git clone https://github.com/mabera96/BrightnessBar.git
cd BrightnessBar
./build.sh            # builds build/BrightnessBar.app
./build.sh --install  # builds, copies to /Applications, and launches it
```

The app is ad-hoc signed. It runs from your own build without extra steps.

## How it works

| Display | Method |
| --- | --- |
| Built-in | `DisplayServicesGetBrightness` / `DisplayServicesSetBrightness` from the private DisplayServices framework |
| External | DDC/CI VCP code `0x10` (luminance) sent over I²C with `IOAVServiceWriteI2C` / `IOAVServiceReadI2C` |
| External, no DDC | `CGSetDisplayTransferByFormula` gamma dimming |

External monitors are matched to their I²C service by walking the I/O Registry and comparing each framebuffer's vendor, product and serial numbers with the CoreGraphics display.

## Limitations

- macOS has no public API for this. The private calls it uses could change in a future macOS release.
- Some monitors, docks and adapters block DDC. Those monitors fall back to software dimming.
- Software dimming replaces Night Shift's warm tint on that display while it is dimmed.
- Intel Macs are not supported.

## License

MIT
