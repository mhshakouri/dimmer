import AppKit
import CoreGraphics
import Darwin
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
    private let builtinIDKey = "builtin.id"
    /// External ids CoreGraphics reported as removed. Cleared if the display comes back.
    /// The built-in panel is never stored here: disabling it also posts a remove event.
    private var removedIDs = Set<CGDirectDisplayID>()
    private var watchdog: Timer?
    private var sleepWakeInFlight = false
    private var lastSleepWake = Date.distantPast

    func refresh(forceServices: Bool) {
        let online = NSScreen.screens.compactMap { screen -> DisplayState? in
            let id = screen.displayID
            if DisplaySlot(id).isVirtual { return nil }
            let builtin = CGDisplayIsBuiltin(id) == 1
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
            if display.isBuiltin {
                rememberBuiltin(display.id)
            }
            next.append(display)
        }
        for existing in displays where !seen.contains(existing.id) && existing.power != .on && (existing.isBuiltin || !removedIDs.contains(existing.id)) {
            next.append(existing)
        }
        let slots = DisplayList.slots()
        for slot in slots where slot.isBuiltin {
            rememberBuiltin(slot.id)
        }
        if !next.contains(where: \.isBuiltin) {
            if let slot = slots.first(where: \.isBuiltin) {
                next.append(builtinEntry(id: slot.id, power: slot.isActive ? .on : .softwareOff))
            } else if let id = rememberedBuiltinID {
                next.append(builtinEntry(id: id, power: .softwareOff))
            }
        }
        displays = next

        let missingService = displays.contains { !$0.isBuiltin && $0.power != .softwareOff && $0.service == nil }
        if forceServices || services.isEmpty || missingService {
            services = ExternalAVService.discover()
            DebugLog.line("av services \(services.count)")
        }
        assignServices()
        applyBrightness()
        restoreBuiltinIfStranded(allowSleepWake: false)
    }

    func noteDisplayRemoved(_ id: CGDirectDisplayID) {
        // Disabling the built-in panel posts the same remove flag as an unplug.
        guard CGDisplayIsBuiltin(id) != 1 else { return }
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
            // Enable before this callback returns. After an unplug the built-in id
            // stays valid only for a moment, and a virtual display is what remains.
            if removed {
                controller.restoreBuiltinIfStranded(allowSleepWake: false)
            }
            DispatchQueue.main.async {
                if removed {
                    controller.noteDisplayRemoved(display)
                }
                controller.refresh(forceServices: true)
            }
        }, pointer)
        watchdog?.invalidate()
        watchdog = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            if self.restoreBuiltinIfStranded(allowSleepWake: true) {
                self.refresh(forceServices: false)
            }
        }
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

    /// Turns the built-in panel on when no real display is lit.
    /// Returns true when an enable was submitted.
    @discardableResult
    private func restoreBuiltinIfStranded(allowSleepWake: Bool) -> Bool {
        let slots = DisplayList.slots()
        for slot in slots where slot.isBuiltin {
            rememberBuiltin(slot.id)
        }
        guard !slots.contains(where: \.isLit) else { return false }
        guard !lidIsClosed() else {
            DebugLog.line("built-in display stays off until the lid opens")
            return false
        }
        var ids: [CGDirectDisplayID] = []
        if let slot = slots.first(where: { $0.isBuiltin && !$0.isActive }) {
            ids.append(slot.id)
        }
        if let remembered = rememberedBuiltinID, !ids.contains(remembered) {
            ids.append(remembered)
        }
        guard !ids.isEmpty else { return false }
        DebugLog.line("no real display is lit, turning built-in display on \(ids)")
        forceEnable(ids)
        guard allowSleepWake else { return true }
        let after = DisplayList.slots()
        let builtinBack = after.contains { $0.isBuiltin && $0.isActive }
        if !builtinBack && !after.contains(where: \.isLit) && !after.contains(where: \.isBuiltin) {
            scheduleSleepWake()
        }
        return true
    }

    private func scheduleSleepWake() {
        guard !sleepWakeInFlight else { return }
        guard Date().timeIntervalSince(lastSleepWake) > 30 else { return }
        guard !lidIsClosed() else { return }
        sleepWakeInFlight = true
        lastSleepWake = Date()
        DebugLog.line("built-in display id is gone, sleeping and waking displays")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.sleepWakeDisplays()
            DispatchQueue.main.async {
                self?.sleepWakeInFlight = false
                self?.refresh(forceServices: true)
            }
        }
    }

    /// Display ids are already invalid in this state. A power cycle is what brings the panel back.
    private func sleepWakeDisplays() {
        func run(_ path: String, _ args: [String]) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = args
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try? process.run()
            process.waitUntilExit()
        }
        run("/usr/bin/pmset", ["displaysleepnow"])
        Thread.sleep(forTimeInterval: 3)
        run("/usr/bin/caffeinate", ["-u", "-t", "2"])
    }

    private func forceEnable(_ ids: [CGDirectDisplayID]) {
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return }
        var armed = false
        for id in ids where id != 0 {
            if CGSConfigureDisplayEnabled(config, id, true) == .success {
                armed = true
            }
        }
        guard armed else {
            CGCancelDisplayConfiguration(config)
            return
        }
        // The commit often returns an error after the panel is already back on.
        _ = CGCompleteDisplayConfiguration(config, .forSession)
    }

    private var rememberedBuiltinID: CGDirectDisplayID? {
        let value = defaults.integer(forKey: builtinIDKey)
        guard value > 0 else { return nil }
        return CGDirectDisplayID(value)
    }

    private func rememberBuiltin(_ id: CGDirectDisplayID) {
        guard id != 0, CGDisplayIsBuiltin(id) == 1 else { return }
        defaults.set(Int(id), forKey: builtinIDKey)
    }

    private func builtinEntry(id: CGDirectDisplayID, power: DisplayState.Power) -> DisplayState {
        DisplayState(
            id: id,
            name: "Built-in Display",
            isBuiltin: true,
            vendorID: CGDisplayVendorNumber(id),
            productID: CGDisplayModelNumber(id),
            serial: CGDisplaySerialNumber(id),
            service: nil,
            level: 1,
            maxBrightness: 100,
            mode: .ddc,
            ddcResponded: nil,
            power: power
        )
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
        let value = raw.takeRetainedValue()
        if CFGetTypeID(value) == CFBooleanGetTypeID() {
            return CFBooleanGetValue(unsafeBitCast(value, to: CFBoolean.self))
        }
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
        if displays[index].isBuiltin {
            rememberBuiltin(id)
        }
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

/// One CoreGraphics display slot, including a panel Dimmer has switched off.
private struct DisplaySlot {
    static let virtualVendor: UInt32 = 0x756e6b6e // "unkn"
    static let virtualModel: UInt32 = 0x76697274 // "virt"

    var id: CGDirectDisplayID
    var isBuiltin: Bool
    var isActive: Bool
    var isOnline: Bool
    var isAsleep: Bool
    var width: Int
    var vendor: UInt32
    var model: UInt32

    init(_ id: CGDirectDisplayID) {
        self.id = id
        // These queries return 0xFFFFFFFF for an invalid id, so only an exact 1 counts.
        isBuiltin = CGDisplayIsBuiltin(id) == 1
        isActive = CGDisplayIsActive(id) == 1
        isOnline = CGDisplayIsOnline(id) == 1
        isAsleep = CGDisplayIsAsleep(id) == 1
        width = Int(CGDisplayPixelsWide(id))
        vendor = CGDisplayVendorNumber(id)
        model = CGDisplayModelNumber(id)
    }

    /// Stand-in macOS inserts when every physical display is gone. It is active and has no panel.
    var isVirtual: Bool {
        !isBuiltin && vendor == Self.virtualVendor && model == Self.virtualModel
    }

    /// Empty connector slot: offline, not built in, and 1×1 or smaller.
    var isPhantom: Bool { !isBuiltin && !isOnline && width <= 1 }

    var isLit: Bool { isActive && !isAsleep && !isVirtual }
}

private enum DisplayList {
    typealias GetList = @convention(c) (
        UInt32,
        UnsafeMutablePointer<CGDirectDisplayID>?,
        UnsafeMutablePointer<UInt32>?
    ) -> CGError

    static let getList: GetList? = {
        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
        if let symbol = dlsym(rtldDefault, "CGSGetDisplayList") {
            return unsafeBitCast(symbol, to: GetList.self)
        }
        guard let sky = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY),
              let symbol = dlsym(sky, "CGSGetDisplayList") else { return nil }
        return unsafeBitCast(symbol, to: GetList.self)
    }()

    static func slots() -> [DisplaySlot] {
        let ids = allIDs()
        return ids.map(DisplaySlot.init).filter { !$0.isPhantom }
    }

    private static func allIDs() -> [CGDirectDisplayID] {
        if let getList {
            var ids = [CGDirectDisplayID](repeating: 0, count: 32)
            var count: UInt32 = 0
            let rc = ids.withUnsafeMutableBufferPointer { buffer in
                getList(32, buffer.baseAddress, &count)
            }
            if rc == .success, count > 0 {
                return Array(ids.prefix(Int(count)))
            }
        }
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }
}
