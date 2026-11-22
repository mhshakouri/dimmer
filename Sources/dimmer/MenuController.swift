import AppKit

final class MenuController: NSObject, NSMenuDelegate {
    private let displays: DisplayController
    private var statusItem: NSStatusItem?

    init(displays: DisplayController) {
        self.displays = displays
    }

    func install() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let image = NSImage(systemSymbolName: "sun.max", accessibilityDescription: "Dimmer") {
            let configured = image.withSymbolConfiguration(.init(pointSize: 15, weight: .medium)) ?? image
            configured.isTemplate = true
            item.button?.image = configured
        } else {
            item.button?.title = "Dimmer"
        }
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        item.menu = menu
        statusItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            guard let button = item.button else { return }
            let screenRect = button.window?.convertToScreen(button.convert(button.bounds, to: nil))
            DebugLog.line("status-item visible \(item.isVisible) screen \(screenRect as Any)")
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        displays.refresh(forceServices: false)
        populate(menu)
    }

    private func populate(_ menu: NSMenu) {
        menu.removeAllItems()
        for display in displays.displays {
            let header = NSMenuItem(title: display.name, action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)

            if !display.isBuiltin && display.power == .on {
                let row = SliderRow(value: display.level * 100, maximum: 100)
                row.onChange = { [displays] newValue in
                    displays.setBrightness(id: display.id, fraction: newValue / 100)
                }
                let sliderItem = NSMenuItem()
                sliderItem.view = row
                menu.addItem(sliderItem)
                let title = display.mode == .software ? "Switch to DDC Brightness" : "Switch to Software Brightness"
                let modeItem = NSMenuItem(title: title, action: #selector(toggleBrightnessMode(_:)), keyEquivalent: "")
                modeItem.target = self
                modeItem.representedObject = NSNumber(value: display.id)
                menu.addItem(modeItem)
            }

            if !display.isBuiltin && (display.power != .on || displays.canTurnOff(display)) {
                let title = display.power == .on ? "Turn Off" : "Turn On"
                let power = NSMenuItem(title: title, action: #selector(togglePower(_:)), keyEquivalent: "")
                power.target = self
                power.representedObject = NSNumber(value: display.id)
                power.image = NSImage(systemSymbolName: "power", accessibilityDescription: nil)
                menu.addItem(power)
            }
            menu.addItem(.separator())
        }

        if Accessibility.isTrusted {
            let granted = NSMenuItem(title: "Accessibility Access Granted", action: nil, keyEquivalent: "")
            granted.isEnabled = false
            menu.addItem(granted)
        } else {
            let note = NSMenuItem(title: "Brightness keys need access", action: nil, keyEquivalent: "")
            note.isEnabled = false
            menu.addItem(note)
            let grant = NSMenuItem(
                title: "Grant Accessibility Access…",
                action: #selector(promptAccessibility),
                keyEquivalent: ""
            )
            grant.target = self
            menu.addItem(grant)
        }

        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        menu.addItem(quit)
    }

    @objc private func toggleBrightnessMode(_ sender: NSMenuItem) {
        guard let number = sender.representedObject as? NSNumber else { return }
        displays.toggleBrightnessMode(id: CGDirectDisplayID(number.uint32Value))
    }

    @objc private func togglePower(_ sender: NSMenuItem) {
        guard let number = sender.representedObject as? NSNumber else { return }
        displays.togglePower(id: CGDirectDisplayID(number.uint32Value))
    }

    @objc private func promptAccessibility() {
        Accessibility.prompt()
    }
}

final class SliderRow: NSView {
    let slider = NSSlider()
    var onChange: ((Double) -> Void)?

    init(value: Double, maximum: Double) {
        super.init(frame: NSRect(x: 0, y: 0, width: 240, height: 28))
        slider.minValue = 0
        slider.maxValue = maximum
        slider.doubleValue = min(maximum, max(0, value))
        slider.isContinuous = true
        slider.controlSize = .small
        slider.target = self
        slider.action = #selector(changed(_:))
        addSubview(icon("sun.min", x: 14))
        addSubview(icon("sun.max", x: 210))
        addSubview(slider)
        positionSubviews()
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        positionSubviews()
    }

    private func positionSubviews() {
        let width = bounds.width
        slider.frame = NSRect(x: 34, y: 2, width: max(40, width - 68), height: 24)
        if let high = subviews.last(where: { $0 !== slider && $0.frame.origin.x > 100 }) {
            high.frame.origin.x = width - 30
        }
    }

    private func icon(_ name: String, x: CGFloat) -> NSImageView {
        let view = NSImageView(frame: NSRect(x: x, y: 6, width: 16, height: 16))
        view.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
        view.contentTintColor = .secondaryLabelColor
        view.imageScaling = .scaleProportionallyDown
        return view
    }

    @objc private func changed(_ sender: NSSlider) {
        onChange?(sender.doubleValue)
    }
}
