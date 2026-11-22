import AppKit
import ApplicationServices
import IOKit.hidsystem

final class BrightnessKeyTap {
    private let displays: DisplayController
    private var machPort: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var retry: Timer?

    init(displays: DisplayController) {
        self.displays = displays
    }

    func start() {
        if install() { return }
        retry = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] timer in
            if self?.install() == true {
                timer.invalidate()
            }
        }
    }

    func stop() {
        retry?.invalidate()
        retry = nil
        if let machPort {
            CGEvent.tapEnable(tap: machPort, enable: false)
            CFMachPortInvalidate(machPort)
        }
        if let runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        }
        machPort = nil
        runLoopSource = nil
    }

    private func install() -> Bool {
        if machPort != nil { return true }
        guard Accessibility.isTrusted else { return false }
        let mask = CGEventMask(1) << UInt64(NSEvent.EventType.systemDefined.rawValue)
        let info = Unmanaged.passUnretained(self).toOpaque()
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, userInfo in
                guard let userInfo else { return Unmanaged.passUnretained(event) }
                let tap = Unmanaged<BrightnessKeyTap>.fromOpaque(userInfo).takeUnretainedValue()
                return tap.handle(type: type, event: event)
            },
            userInfo: info
        ) else {
            DebugLog.line("event tap was not created")
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        machPort = port
        runLoopSource = source
        DebugLog.line("event tap installed")
        return true
    }

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let machPort {
                CGEvent.tapEnable(tap: machPort, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }
        guard let direction = brightnessDirection(event) else {
            return Unmanaged.passUnretained(event)
        }
        guard let screen = screenUnderCursor(), CGDisplayIsBuiltin(screen.displayID) == 0 else {
            return Unmanaged.passUnretained(event)
        }
        let fine = event.flags.contains(.maskShift) && event.flags.contains(.maskAlternate)
        let displayID = screen.displayID
        DispatchQueue.main.async { [displays] in
            displays.adjustBrightness(id: displayID, direction: direction, fine: fine)
        }
        return nil
    }

    private func brightnessDirection(_ event: CGEvent) -> Int? {
        guard let nsEvent = NSEvent(cgEvent: event) else { return nil }
        guard nsEvent.type == .systemDefined, nsEvent.subtype.rawValue == NX_SUBTYPE_AUX_CONTROL_BUTTONS else {
            return nil
        }
        let data = nsEvent.data1
        let keyCode = (data & 0xFFFF0000) >> 16
        let keyFlags = data & 0xFFFF
        let keyState = (keyFlags & 0xFF00) >> 8
        guard keyState == NX_KEYDOWN else { return nil }
        if keyCode == NX_KEYTYPE_BRIGHTNESS_UP { return 1 }
        if keyCode == NX_KEYTYPE_BRIGHTNESS_DOWN { return -1 }
        return nil
    }

    private func screenUnderCursor() -> NSScreen? {
        let location = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(location) }
    }
}

enum Accessibility {
    static var isTrusted: Bool {
        AXIsProcessTrusted()
    }

    static func promptIfNeeded() {
        guard !isTrusted else { return }
        prompt()
    }

    static func prompt() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [key: true] as CFDictionary
        AXIsProcessTrustedWithOptions(options)
    }
}
