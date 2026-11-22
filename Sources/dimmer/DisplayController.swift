import AppKit
import CoreGraphics

struct DisplayState {
    enum Power {
        case on
        case ddcOff
        case softwareOff
    }

    var id: CGDirectDisplayID
    var name: String
    var isBuiltin: Bool
    var vendorID: UInt32
    var productID: UInt32
    var serial: UInt32
    var service: CFTypeRef?
    var brightness: UInt16?
    var maxBrightness: UInt16
    var power: Power
}

extension NSScreen {
    var displayID: CGDirectDisplayID {
        let key = NSDeviceDescriptionKey(rawValue: "NSScreenNumber")
        guard let number = deviceDescription[key] as? NSNumber else { return 0 }
        return CGDirectDisplayID(number.uint32Value)
    }
}

final class DisplayController {
    private(set) var displays: [DisplayState] = []
    private var services: [ExternalAVService] = []
    private var sliderFlush: [CGDirectDisplayID: DispatchWorkItem] = [:]
    private let hud = BrightnessHUD()
    private let ddcLock = NSLock()
    private var observing = false

    func refresh(forceServices: Bool) {
        let online = NSScreen.screens.map { screen -> DisplayState in
            let id = screen.displayID
            let builtin = CGDisplayIsBuiltin(id) != 0
            return DisplayState(
                id: id,
                name: builtin ? "Built-in Display" : screen.localizedName,
                isBuiltin: builtin,
                vendorID: CGDisplayVendorNumber(id),
                productID: CGDisplayModelNumber(id),
                serial: CGDisplaySerialNumber(id),
                service: nil,
                brightness: nil,
                maxBrightness: 100,
                power: .on
            )
        }

        var next: [DisplayState] = []
        var seen = Set<CGDirectDisplayID>()
        for var display in online {
            seen.insert(display.id)
            if let existing = displays.first(where: { $0.id == display.id }) {
                display.brightness = existing.brightness
                display.maxBrightness = existing.maxBrightness == 0 ? 100 : existing.maxBrightness
                display.service = existing.service
                display.power = existing.power == .softwareOff ? DisplayState.Power.on : existing.power
            }
            next.append(display)
        }
        for existing in displays where !seen.contains(existing.id) && existing.power != .on {
            next.append(existing)
        }
        displays = next

        let missingService = displays.contains { !$0.isBuiltin && $0.power != .softwareOff && $0.service == nil }
        if forceServices || services.isEmpty || missingService {
            services = ExternalAVService.discover()
            DebugLog.line("av services \(services.count)")
        }
        assignServices()
    }

    func observeConfiguration() {
        guard !observing else { return }
        observing = true
        let pointer = Unmanaged.passUnretained(self).toOpaque()
        CGDisplayRegisterReconfigurationCallback({ _, flags, userInfo in
            guard let userInfo, !flags.contains(.beginConfigurationFlag) else { return }
            let controller = Unmanaged<DisplayController>.fromOpaque(userInfo).takeUnretainedValue()
            DispatchQueue.main.async {
                controller.refresh(forceServices: true)
            }
        }, pointer)
    }

    func readAllBrightness() {
        for index in displays.indices where !displays[index].isBuiltin && displays[index].power == .on {
            guard let reading = readVCP(displays[index], command: VCP.brightness) else { continue }
            displays[index].brightness = reading.current
            displays[index].maxBrightness = reading.max
        }
    }

    func adjustBrightness(id: CGDirectDisplayID, direction: Int, fine: Bool) {
        guard let index = displays.firstIndex(where: { $0.id == id }), !displays[index].isBuiltin else { return }
        if displays[index].brightness == nil {
            if let reading = readVCP(displays[index], command: VCP.brightness) {
                displays[index].brightness = reading.current
                displays[index].maxBrightness = reading.max
            }
        }
        let maxValue = displays[index].maxBrightness == 0 ? 100 : displays[index].maxBrightness
        let current = displays[index].brightness ?? maxValue / 2
        let step: UInt16 = fine ? 1 : max(1, maxValue / 16)
        let next: UInt16
        if direction > 0 {
            next = current >= maxValue ? maxValue : min(maxValue, current &+ step)
        } else if current <= step {
            next = 0
        } else {
            next = current - step
        }
        guard writeVCP(displays[index], command: VCP.brightness, value: next) else { return }
        displays[index].brightness = next
        displays[index].maxBrightness = maxValue
        showHUD(id: id, value: next, max: maxValue)
    }

    func setBrightness(id: CGDirectDisplayID, value: UInt16) {
        guard let index = displays.firstIndex(where: { $0.id == id }), !displays[index].isBuiltin else { return }
        let maxValue = max(displays[index].maxBrightness, 1)
        let clamped = min(value, maxValue)
        displays[index].brightness = clamped
        showHUD(id: id, value: clamped, max: maxValue)
        sliderFlush[id]?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.commitBrightness(id: id)
        }
        sliderFlush[id] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: work)
    }

    func togglePower(id: CGDirectDisplayID) {
        guard let index = displays.firstIndex(where: { $0.id == id }), !displays[index].isBuiltin else { return }
        if displays[index].power == .on {
            powerOff(index: index)
        } else {
            powerOn(index: index)
        }
    }

    func canTurnOff(_ display: DisplayState) -> Bool {
        guard !display.isBuiltin, display.power == .on else { return false }
        return NSScreen.screens.contains { $0.displayID != display.id }
    }

    func restoreSoftwareDisabled() {
        for display in displays where display.power == .softwareOff {
            _ = setSoftwareEnabled(display.id, enabled: true)
        }
    }

    private func commitBrightness(id: CGDirectDisplayID) {
        guard let index = displays.firstIndex(where: { $0.id == id }),
              let value = displays[index].brightness else { return }
        _ = writeVCP(displays[index], command: VCP.brightness, value: value)
    }

    private func powerOff(index: Int) {
        let id = displays[index].id
        guard canTurnOff(displays[index]) else { return }
        let hostsMenuBar = CGMainDisplayID() == id
        if !hostsMenuBar, writeVCP(displays[index], command: VCP.powerMode, value: VCP.powerOff) {
            displays[index].power = .ddcOff
            return
        }
        displays[index].power = .softwareOff
        if !setSoftwareEnabled(id, enabled: false) {
            displays[index].power = .on
        }
    }

    private func powerOn(index: Int) {
        let display = displays[index]
        if display.power == .softwareOff {
            guard setSoftwareEnabled(display.id, enabled: true) else { return }
            displays[index].power = .on
        }
        if displays[index].service != nil || display.power == .ddcOff {
            _ = writeVCP(displays[index], command: VCP.powerMode, value: VCP.powerOn)
        }
        displays[index].power = .on
    }

    private func showHUD(id: CGDirectDisplayID, value: UInt16, max: UInt16) {
        guard let screen = NSScreen.screens.first(where: { $0.displayID == id }) else { return }
        let range = Swift.max(max, 1)
        hud.show(fraction: Double(value) / Double(range), on: screen)
    }

    private func readVCP(_ display: DisplayState, command: UInt8) -> VCPReading? {
        ddcLock.lock()
        defer { ddcLock.unlock() }
        return DDC.read(service: display.service, displayID: display.id, command: command)
    }

    private func writeVCP(_ display: DisplayState, command: UInt8, value: UInt16) -> Bool {
        ddcLock.lock()
        defer { ddcLock.unlock() }
        let ok = DDC.write(service: display.service, displayID: display.id, command: command, value: value)
        DebugLog.line("write \(command) = \(value) ok=\(ok) display=\(display.name)")
        return ok
    }

    private func assignServices() {
        var used = Set<Int>()
        let onlineExternals = displays.filter { !$0.isBuiltin && $0.power != .softwareOff }.count
        for index in displays.indices {
            displays[index].service = nil
            guard !displays[index].isBuiltin, displays[index].power != .softwareOff else { continue }
            var best: (offset: Int, score: Int)?
            for (offset, service) in services.enumerated() where !used.contains(offset) {
                let score = matchScore(displays[index], service)
                if best == nil || score > best!.score {
                    best = (offset, score)
                }
            }
            guard let best else { continue }
            let onlyPair = services.count == 1 && onlineExternals == 1
            if best.score > 0 || onlyPair {
                displays[index].service = services[best.offset].service
                used.insert(best.offset)
                DebugLog.line("matched \(displays[index].name) score \(best.score)")
            }
        }
    }

    private func matchScore(_ display: DisplayState, _ service: ExternalAVService) -> Int {
        var score = 0
        if service.productID != 0 && service.productID == display.productID { score += 4 }
        if service.vendorID != 0 && service.vendorID == display.vendorID { score += 4 }
        if service.serial != 0 && service.serial == display.serial { score += 2 }
        if !service.name.isEmpty && service.name.compare(display.name, options: .caseInsensitive) == .orderedSame {
            score += 2
        }
        return score
    }

    private func setSoftwareEnabled(_ displayID: CGDirectDisplayID, enabled: Bool) -> Bool {
        guard CGDisplayIsBuiltin(displayID) == 0 else { return false }
        if !enabled && !NSScreen.screens.contains(where: { $0.displayID != displayID }) {
            return false
        }
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return false }
        let configured = CGSConfigureDisplayEnabled(config, displayID, enabled)
        if configured != .success {
            CGCancelDisplayConfiguration(config)
            return false
        }
        let completed = CGCompleteDisplayConfiguration(config, .forSession) == .success
        DebugLog.line("software enabled=\(enabled) display=\(displayID) ok=\(completed)")
        return completed
    }
}

@_silgen_name("CGSConfigureDisplayEnabled")
func CGSConfigureDisplayEnabled(
    _ config: CGDisplayConfigRef,
    _ display: CGDirectDisplayID,
    _ enabled: Bool
) -> CGError
