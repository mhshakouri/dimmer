<p align="center">
  <img src="Resources/AppIcon.png" alt="Dimmer app icon" width="128" />
</p>

<h1 align="center">Dimmer</h1>

<p align="center">
  Lightweight macOS menu-bar utility for external display brightness and power.
</p>

<p align="center">
  <a href="https://github.com/mhshakouri/dimmer/releases/latest"><img alt="Latest Release" src="https://img.shields.io/github/v/release/mhshakouri/dimmer"></a>
  <a href="https://github.com/mhshakouri/dimmer/actions/workflows/ci.yml"><img alt="macOS Build" src="https://img.shields.io/github/actions/workflow/status/mhshakouri/dimmer/ci.yml?branch=main&amp;label=macOS%20Build"></a>
  <a href="https://github.com/mhshakouri/dimmer"><img alt="macOS 14+" src="https://img.shields.io/badge/macOS-14%2B-111111?logo=apple&amp;logoColor=white"></a>
  <a href="https://github.com/mhshakouri/dimmer"><img alt="Swift" src="https://img.shields.io/badge/Swift-6-F05138?logo=swift&amp;logoColor=white"></a>
</p>

Dimmer lives in the menu bar and has no Dock icon. Brightness keys follow the pointer: on an external display they change that display, and on the built-in display macOS keeps handling them.

## Install

1. Download [`Dimmer.dmg`](https://github.com/mhshakouri/dimmer/releases/latest) from the latest GitHub Release.
2. Open the disk image and drag **Dimmer** onto **Applications**.
3. First launch: the app is ad-hoc signed and not notarized, so Gatekeeper blocks it. Right-click `Dimmer.app` and choose **Open**, or allow it under **System Settings → Privacy & Security → Open Anyway**.
4. Grant Accessibility when Dimmer asks (**System Settings → Privacy & Security → Accessibility**). Brightness keys need that permission. Until it is granted, the menu still lists displays, sliders, and power.

Requires macOS 14 or later. Quit from the menu. Quit also turns software-disconnected displays back on and restores the original gamma tables.

## Features

- Brightness keys target the external display under the pointer, with a HUD on that display
- Per-display brightness sliders in the menu
- DDC/CI hardware brightness, with a software gamma fallback when a display does not answer
- Switch a display between **DDC Brightness** and **Software Brightness** from the menu
- Turn an external or built-in display off and back on
- Keep **Built-in Display** in the menu after it is turned off, and wake it when every external display is unplugged

## How It Works

### Brightness

External brightness starts as DDC/CI VCP `0x10`. A failed Get VCP does not block Set VCP: Dimmer remembers the last level and keeps sending it. If Get VCP never returns a value, Dimmer switches that display to software brightness and shows **Switch to DDC Brightness** in the menu. Software brightness scales the display's gamma table. Zero stays dim rather than black, so it is separate from Turn Off.

- **Apple Silicon:** private `IOAVService` I2C on the external `DCPAVServiceProxy`, the same route MonitorControl and m1ddc use. On the Mi Monitor attached to the development Mac, that service answers EDID but not VCP `0x10`, so Dimmer stays on software brightness for that display.
- **Intel:** public `IOI2C` on the display framebuffer. This path is compiled in and was not run on hardware here.

Brightness keys arrive as media-key events. Dimmer installs a `CGEvent` tap and watches `NX_KEYTYPE_BRIGHTNESS_UP` / `NX_KEYTYPE_BRIGHTNESS_DOWN`. Steps are 1/16 of the range, matching the macOS brightness keys. Hold Shift and Option for 1/64 steps.

### Power

The built-in display has no DDC power control. Turn Off disconnects it with `CGSConfigureDisplayEnabled`, and Turn On uses the same call. External displays try VCP `0xD6` (`0x01` on, `0x04` off) when they are not hosting the menu bar. Turning off the menu-bar display, or a failed DDC power write, uses the CoreGraphics disconnect instead. The display stays in the menu as **Turn On**. **Turn Off** is disabled when that display is the only one still on.

Software disconnect is undone on Quit. A crash or force-quit can leave a display disconnected until you reconnect the cable, change it in **System Settings → Displays**, or log out.

### Built-in display wake

Turning the built-in panel off removes it from the public display list, so Dimmer reads the private display slots (`CGSGetDisplayList`) and keeps **Built-in Display** in the menu as **Turn On**. If that panel is off and every real external display is then unplugged, Dimmer turns the built-in panel back on immediately. macOS inserts a virtual display in that moment; Dimmer does not treat it as a monitor that is still attached. When the lid is closed, Dimmer waits until the lid opens. If the built-in display id has already gone invalid, Dimmer sleeps the displays and wakes them, which is the same recovery as closing and opening the lid.

## Build from Source

Requires the Swift toolchain from Xcode or the Command Line Tools, on macOS 14 or later. Apple Silicon is the tested target.

```sh
swift build -c release
./scripts/make-app.sh
open Dimmer.app
```

`scripts/make-app.sh` builds the release binary, wraps it in `Dimmer.app` (`LSUIElement`), generates `AppIcon.icns` from `Resources/AppIcon.png` with `sips` and `iconutil`, and ad-hoc signs the bundle so macOS can remember Accessibility permission. The signature changes on every rebuild, so Accessibility has to be granted again after a rebuild.

```sh
./scripts/make-dmg.sh
```

That builds the app and writes `Dimmer.dmg`. Open the disk image and drag Dimmer onto Applications. The image is ad-hoc signed and not notarized, so first launch uses the same Gatekeeper steps as Install.

## Releasing

Cut a release by pushing a version tag:

```sh
git tag v0.1.0
git push origin v0.1.0
```

Or open the **Release** workflow in the GitHub Actions tab, choose **Run workflow**, and enter the version. The workflow stamps `CFBundleShortVersionString` from the tag without the leading `v`, builds `Dimmer.dmg` on macOS, and publishes a GitHub Release with `Dimmer.dmg`, `Dimmer.dmg.sha256`, and auto-generated notes.

The published DMG is ad-hoc signed and not notarized. On first launch, right-click `Dimmer.app` and choose Open, or allow it under System Settings → Privacy & Security → Open Anyway.

Pull requests and pushes to `main` run the **CI** workflow on `macos-15`, which builds the app and `Dimmer.dmg`.

## Credits

Apple Silicon DDC/CI packet layout, checksum, and retry timing in `Sources/dimmer/DDC.swift`, and the software-brightness gamma scaling in `Sources/dimmer/SoftwareBrightness.swift`, are adapted from [MonitorControl](https://github.com/MonitorControl/MonitorControl) (MIT). The license is in `LICENSES/MonitorControl-MIT.txt`.

Also used as references, with no source copied:

- [m1ddc](https://github.com/waydabber/m1ddc) (MIT) — `IOAVService` DDC/CI on Apple Silicon.
- [ddcctl](https://github.com/kfix/ddcctl) (GPL-3) — Intel framebuffer I2C. Dimmer's Intel path is written against the public `IOI2CInterface` API and the VESA DDC/CI packet, not from ddcctl source.

Nothing here comes from BetterDisplay or any other closed-source app.
