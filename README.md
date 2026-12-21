# Dimmer

Menu-bar control for external displays. Brightness keys follow the pointer. There is no Dock icon.

## Build and run

Requires the Swift toolchain from Xcode or the Command Line Tools, on macOS 14 or later. Apple Silicon is the tested target.

```sh
swift build -c release
./scripts/make-app.sh
open Dimmer.app
```

`scripts/make-app.sh` builds the release binary, wraps it in `Dimmer.app` (`LSUIElement`), generates `AppIcon.icns` from `Resources/AppIcon.png`, and ad-hoc signs the bundle so macOS can remember Accessibility permission. The signature changes on every rebuild, so Accessibility has to be granted again after a rebuild.

```sh
./scripts/make-dmg.sh
```

That builds the app and writes `Dimmer.dmg`. Open the disk image and drag Dimmer onto the Applications folder.

The app is ad-hoc signed and not notarized, so Gatekeeper blocks the first launch. Right-click `Dimmer.app` and choose Open, or allow it under System Settings → Privacy & Security → Open Anyway. After that, enable Dimmer under Accessibility.

Quit from the menu. That also restores a display Dimmer disconnected in software, and restores the original gamma table.

## Release

`scripts/make-app.sh` builds `AppIcon.icns` from `Resources/AppIcon.png` with `sips` and `iconutil`, then copies it into `Dimmer.app`.

Cut a release by pushing a version tag:

```sh
git tag v0.1.0
git push origin v0.1.0
```

Or open the **Release** workflow in the GitHub Actions tab, choose **Run workflow**, and enter the version. The workflow stamps `CFBundleShortVersionString` from the tag (without the leading `v`), builds `Dimmer.dmg` on macOS, and publishes a GitHub Release with `Dimmer.dmg`, `Dimmer.dmg.sha256`, and auto-generated notes.

The published DMG is ad-hoc signed and not notarized. On first launch, right-click `Dimmer.app` and choose Open, or allow it under System Settings → Privacy & Security → Open Anyway.

## Accessibility

Brightness keys are delivered as media-key events. Dimmer installs a `CGEvent` tap on `NSEvent` system-defined events and watches `NX_KEYTYPE_BRIGHTNESS_UP` / `NX_KEYTYPE_BRIGHTNESS_DOWN`.

macOS only delivers that tap to clients with Accessibility permission. On first launch Dimmer asks for it (System Settings → Privacy & Security → Accessibility). Until it is granted, the menu still lists displays, the slider, and power, but the keys are left alone.

If the pointer is on the built-in display, the event is not swallowed and macOS keeps handling it. If the pointer is on an external display, Dimmer changes that display and shows a brightness HUD there. Steps are 1/16 of the range, same as the macOS brightness keys. Hold Shift and Option for single-step changes.

## Displays

External brightness starts as DDC/CI VCP `0x10`. A failed Get VCP does not block Set VCP: Dimmer remembers the last level and keeps sending it. If Get VCP never returns a value, Dimmer switches that display to software brightness (the display's gamma table, scaled the way MonitorControl does) and says **Switch to DDC Brightness** in the menu. The other way around is **Switch to Software Brightness**. Software zero stays dim rather than black, so it is separate from Turn Off. Quit restores the original gamma table.

- Apple Silicon: private `IOAVService` I2C on the external `DCPAVServiceProxy`, the same route MonitorControl and m1ddc use. On the Mi Monitor attached to this Mac, that service answers EDID but not VCP `0x10`, including chip `0xB7` and a 200 ms reply wait, so Dimmer stays on software brightness.
- Intel: public `IOI2C` on the display framebuffer. This path is compiled in and was not run on hardware here.

The built-in display has no DDC power control. Turn Off disconnects it with `CGSConfigureDisplayEnabled`, and Turn On uses the same call. External displays still try VCP `0xD6` (`0x01` on, `0x04` off) when they are not hosting the menu bar. Turning off the menu-bar display, or a failed DDC power write, uses that CoreGraphics disconnect instead. The display stays in the menu as **Turn On**. **Turn Off** is disabled when that display is the only one still on. Software disconnect is undone on Quit. A crash or force-quit can leave a display disconnected until you reconnect the cable, change it in System Settings → Displays, or log out.

Turning the built-in panel off removes it from the public display list, so Dimmer reads the private display slots (`CGSGetDisplayList`) and keeps **Built-in Display** in the menu as **Turn On**. If that panel is off and every real external display is then unplugged, Dimmer turns the built-in panel back on immediately. macOS inserts a virtual display in that moment; Dimmer does not treat it as a monitor that is still attached. When the lid is closed, Dimmer waits until the lid opens. If the built-in display id has already gone invalid, Dimmer sleeps the displays and wakes them, which is the same recovery as closing and opening the lid.

## Credits

Apple Silicon DDC/CI packet layout, checksum, and retry timing in `Sources/dimmer/DDC.swift`, and the software-brightness gamma scaling in `Sources/dimmer/SoftwareBrightness.swift`, are adapted from [MonitorControl](https://github.com/MonitorControl/MonitorControl) (MIT). The license is in `LICENSES/MonitorControl-MIT.txt`.

Also used as references, with no source copied:

- [m1ddc](https://github.com/waydabber/m1ddc) (MIT) — `IOAVService` DDC/CI on Apple Silicon.
- [ddcctl](https://github.com/kfix/ddcctl) (GPL-3) — Intel framebuffer I2C. Dimmer's Intel path is written against the public `IOI2CInterface` API and the VESA DDC/CI packet, not from ddcctl source.

Nothing here comes from BetterDisplay or any other closed-source app.
