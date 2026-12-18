import AppKit
import CoreGraphics
import IOKit

enum BrightnessMode {
    case ddc
    case software
}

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
    var level: Double
    var maxBrightness: UInt16
    var mode: BrightnessMode
    var ddcResponded: Bool?
    var power: Power

    var identity: String {
        "\(vendorID)-\(productID)-\(serial)-\(name)"
    }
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
    private let gamma = SoftwareBrightness()
    private let ddcLock = NSLock()
    private var observing = false
    private let defaults = UserDefaults.standard
    /// Display ids CoreGraphics reported as removed. Cleared if the display comes back.
    private var removedIDs = Set<CGDirectDisplayID>()
    /// Built-in ids we already tried to wake for the current "no external left" state.
    private var suppressedWakeIDs = Set<CGDirectDisplayID>()
    private var lidWakeTimer: Timer?

    func refresh(forceServices: Bool) {
        let online = NSScreen.screens.map { screen -> DisplayState in
            let id = screen.displayID
            let builtin = CGDisplayIsBuiltin(id) != 0
            let name = builtin ? "Built-in Display" : screen.localizedName
            var draft = DisplayState(
                id: id,
                name: name,
                isBuiltin: builtin,
                vendorID: CGDisplayVendorNumber(id),
                productID: CGDisplayModelNumber(id),
                serial: CGDisplaySerialNumber(id),
                service: nil,
                level: 1,
                maxBrightness: 100,
                mode: .ddc,
                ddcResponded: nil,
                power: .on
            )
            if let saved = savedLevel(draft) {
                draft.level = saved
            }
            if let savedMode = savedMode(draft) {
                draft.mode = savedMode
            }
            return draft
        }

        let present = coreGraphicsDisplayIDs()
        removedIDs.subtract(present)

        var next: [DisplayState] = []
        var seen = Set<CGDirectDisplayID>()
        for var display in online {
            seen.insert(display.id)
            if let existing = displays.first(where: { $0.id == display.id }) {
                display.level = existing.level
                display.maxBrightness = existing.maxBrightness == 0 ? 100 : existing.maxBrightness
                display.mode = existing.mode
                display.ddcResponded = existing.ddcResponded
                display.service = existing.service
                display.power = existing.power == .softwareOff ? DisplayState.Power.on : existing.power
            }
            next.append(display)
        }
        for existing in displays where !seen.contains(existing.id) && existing.power != .on && !removedIDs.contains(existing.id) {
            next.append(existing)
        }
        displays = next

        let missingService = displays.contains { !$0.isBuiltin && $0.power != .softwareOff && $0.service == nil }
        if forceServices || services.isEmpty || missingService {
            services = ExternalAVService.discover()
            DebugLog.line("av services \(services.count)")
        }
        assignServices()
        applyBrightness()
        wakeBuiltinIfNoExternalRemains()
    }

    func noteDisplayRemoved(_ id: CGDirectDisplayID) {
        removedIDs.insert(id)
    }

    func observeConfiguration() {
        guard !observing else { return }
        observing = true
        let pointer = Unmanaged.passUnretained(self).toOpaque()
        CGDisplayRegisterReconfigurationCallback({ display, flags, userInfo in
            guard let userInfo, !flags.contains(.beginConfigurationFlag) else { return }
            let controller = Unmanaged<DisplayController>.fromOpaque(userInfo).takeUnretainedValue()
            let removed = flags.contains(.removeFlag)
            DispatchQueue.main.async {
                if removed {
                    controller.noteDisplayRemoved(display)
                }
                controller.refresh(forceServices: true)
            }
        }, pointer)
    }

    func adjustBrightness(id: CGDirectDisplayID, direction: Int, fine: Bool) {
        guard let index = displays.firstIndex(where: { $0.id == id }), !displays[index].isBuiltin else { return }
        let step = fine ? (1.0 / 64) : (1.0 / 16)
        let next = min(1, max(0, displays[index].level + Double(direction) * step))
        commitLevel(index: index, level: next)
    }

    func setBrightness(id: CGDirectDisplayID, fraction: Double) {
        guard let index = displays.firstIndex(where: { $0.id == id }), !displays[index].isBuiltin else { return }
        let next = min(1, max(0, fraction))
        displays[index].level = next
        saveLevel(displays[index])
        showHUD(id: id, fraction: next)
        sliderFlush[id]?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let index = self.displays.firstIndex(where: { $0.id == id }) else { return }
            self.apply(index: index)
        }
        sliderFlush[id] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04, execute: work)
    }

    func toggleBrightnessMode(id: CGDirectDisplayID) {
        guard let index = displays.firstIndex(where: { $0.id == id }), !displays[index].isBuiltin else { return }
        if displays[index].mode == .software {
            displays[index].mode = .ddc
            gamma.restore(displayID: id)
        } else {
            displays[index].mode = .software
        }
        saveMode(displays[index])
        apply(index: index)
        DebugLog.line("\(displays[index].name) brightness mode \(displays[index].mode)")
    }

    func togglePower(id: CGDirectDisplayID) {
        guard let index = displays.firstIndex(where: { $0.id == id }) else { return }
        if displays[index].power == .on {
            powerOff(index: index)
        } else {
            powerOn(index: index)
        }
    }

    func canTurnOff(_ display: DisplayState) -> Bool {
        guard display.power == .on else { return false }
        let anotherOn = displays.contains { $0.id != display.id && $0.power == .on }
        let anotherScreen = NSScreen.screens.contains { $0.displayID != display.id }
        return anotherOn && anotherScreen
    }

    func restoreSoftwareDisabled() {
        for display in displays where display.power == .softwareOff {
            _ = setSoftwareEnabled(display.id, enabled: true)
        }
        gamma.restoreAll()
    }

    private func commitLevel(index: Int, level: Double) {
        displays[index].level = level
        saveLevel(displays[index])
        apply(index: index)
        showHUD(id: displays[index].id, fraction: level)
    }

    private func applyBrightness() {
        for index in displays.indices where !displays[index].isBuiltin && displays[index].power == .on {
            if displays[index].ddcResponded == nil {
                probeDDC(index: index)
            }
            apply(index: index)
        }
    }

    private func probeDDC(index: Int) {
        guard savedMode(displays[index]) == nil else {
            displays[index].ddcResponded = displays[index].mode == .ddc
            return
        }
        if let reading = readVCP(displays[index], command: VCP.brightness), reading.max > 0 {
            displays[index].ddcResponded = true
            displays[index].mode = .ddc
            displays[index].maxBrightness = reading.max
            if savedLevel(displays[index]) == nil {
                displays[index].level = min(1, Double(reading.current) / Double(reading.max))
            }
            DebugLog.line("\(displays[index].name) DDC brightness \(reading.current)/\(reading.max)")
            return
        }
        displays[index].ddcResponded = false
        displays[index].mode = .software
        DebugLog.line("\(displays[index].name) DDC read failed, using software brightness")
    }

    private func apply(index: Int) {
        let display = displays[index]
        guard !display.isBuiltin, display.power == .on else { return }
        if display.mode == .software {
            gamma.set(displayID: display.id, fraction: display.level)
            return
        }
        gamma.restore(displayID: display.id)
        let maxValue = max(display.maxBrightness, 1)
        let value = UInt16((display.level * Double(maxValue)).rounded())
        _ = writeVCP(display, command: VCP.brightness, value: min(value, maxValue))
    }

    /// When every external display is gone and the built-in panel is still off, turn it back on.
    /// A display Dimmer itself switched off still counts as attached until CoreGraphics removes it.
    private func wakeBuiltinIfNoExternalRemains() {
        let present = coreGraphicsDisplayIDs()
        let externalRemains = displays.contains { display in
            guard !display.isBuiltin, !removedIDs.contains(display.id) else { return false }
            if display.power != .on { return true }
            return present.contains(display.id)
        }
        guard !externalRemains else {
            suppressedWakeIDs.removeAll()
            lidWakeTimer?.invalidate()
            lidWakeTimer = nil
            return
        }
        guard let index = displays.firstIndex(where: { $0.isBuiltin && $0.power != .on }) else {
            lidWakeTimer?.invalidate()
            lidWakeTimer = nil
            return
        }
        let id = displays[index].id
        guard !suppressedWakeIDs.contains(id) else { return }
        if lidIsClosed() {
            scheduleLidWake()
            DebugLog.line("built-in display stays off until the lid opens")
            return
        }
        DebugLog.line("no external displays remain, turning built-in display on")
        powerOn(index: index)
        if displays[index].id == id, displays[index].power != .on {
            suppressedWakeIDs.insert(id)
        }
    }

    private func scheduleLidWake() {
        guard lidWakeTimer == nil else { return }
        lidWakeTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] timer in
            guard let self else {
                timer.invalidate()
                return
            }
            guard !self.lidIsClosed() else { return }
            timer.invalidate()
            self.lidWakeTimer = nil
            self.wakeBuiltinIfNoExternalRemains()
        }
    }

    private func lidIsClosed() -> Bool {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != IO_OBJECT_NULL else { return false }
        defer { IOObjectRelease(service) }
        guard let raw = IORegistryEntryCreateCFProperty(
            service,
            "AppleClamshellState" as CFString,
            kCFAllocatorDefault,
            0
        ) else { return false }
        let value = raw.takeRetainedValue() as AnyObject
        guard let number = value as? NSNumber else { return false }
        return number.intValue != 0
    }

    private func coreGraphicsDisplayIDs() -> Set<CGDirectDisplayID> {
        var ids = Set(listedDisplayIDs(CGGetOnlineDisplayList))
        ids.formUnion(listedDisplayIDs(CGGetActiveDisplayList))
        ids.formUnion(NSScreen.screens.map(\.displayID))
        return ids
    }

    private func listedDisplayIDs(
        _ list: (UInt32, UnsafeMutablePointer<CGDirectDisplayID>?, UnsafeMutablePointer<UInt32>?) -> CGError
    ) -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard list(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard list(count, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    private func powerOff(index: Int) {
        let id = displays[index].id
        guard canTurnOff(displays[index]) else { return }
        let hostsMenuBar = CGMainDisplayID() == id
        if !displays[index].isBuiltin && !hostsMenuBar,
           writeVCP(displays[index], command: VCP.powerMode, value: VCP.powerOff) {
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

    private func showHUD(id: CGDirectDisplayID, fraction: Double) {
        guard let screen = NSScreen.screens.first(where: { $0.displayID == id }) else { return }
        hud.show(fraction: fraction, on: screen)
    }

    private func savedLevel(_ display: DisplayState) -> Double? {
        let key = "level." + display.identity
        guard defaults.object(forKey: key) != nil else { return nil }
        return min(1, max(0, defaults.double(forKey: key)))
    }

    private func saveLevel(_ display: DisplayState) {
        defaults.set(display.level, forKey: "level." + display.identity)
    }

    private func savedMode(_ display: DisplayState) -> BrightnessMode? {
        switch defaults.string(forKey: "mode." + display.identity) {
        case "ddc": return .ddc
        case "software": return .software
        default: return nil
        }
    }

    private func saveMode(_ display: DisplayState) {
        defaults.set(display.mode == .ddc ? "ddc" : "software", forKey: "mode." + display.identity)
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
