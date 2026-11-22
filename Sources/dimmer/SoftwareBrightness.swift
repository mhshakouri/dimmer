import CoreGraphics

// Scales the display gamma table. Same approach as MonitorControl's software
// brightness (MIT): keep the display's own curve and multiply it, with a floor
// so zero is dim rather than a black screen. See LICENSES/MonitorControl-MIT.txt.

struct GammaTable {
    var red: [CGGammaValue]
    var green: [CGGammaValue]
    var blue: [CGGammaValue]
    var count: UInt32
}

final class SoftwareBrightness {
    private var originals: [CGDirectDisplayID: GammaTable] = [:]
    private let floorLevel: CGGammaValue = 0.15

    func set(displayID: CGDirectDisplayID, fraction: Double) {
        guard let original = originalTable(for: displayID) else { return }
        let scale = floorLevel + (1 - floorLevel) * CGGammaValue(min(1, max(0, fraction)))
        write(displayID, table: scaled(original, by: scale))
    }

    func restore(displayID: CGDirectDisplayID) {
        guard let original = originals[displayID] else { return }
        write(displayID, table: original)
    }

    func restoreAll() {
        for id in originals.keys {
            restore(displayID: id)
        }
    }

    private func originalTable(for displayID: CGDirectDisplayID) -> GammaTable? {
        if let existing = originals[displayID] {
            return existing
        }
        guard var current = read(displayID) else { return nil }
        let peak = max(current.red.max() ?? 0, current.green.max() ?? 0, current.blue.max() ?? 0)
        if peak > 0.02 && peak < 0.98 {
            current = scaled(current, by: 1 / peak)
        }
        originals[displayID] = current
        return current
    }

    private func read(_ displayID: CGDirectDisplayID) -> GammaTable? {
        var red = [CGGammaValue](repeating: 0, count: 256)
        var green = [CGGammaValue](repeating: 0, count: 256)
        var blue = [CGGammaValue](repeating: 0, count: 256)
        var count: UInt32 = 0
        guard CGGetDisplayTransferByTable(displayID, 256, &red, &green, &blue, &count) == .success, count > 0 else {
            return nil
        }
        let used = Int(count)
        return GammaTable(
            red: Array(red.prefix(used)),
            green: Array(green.prefix(used)),
            blue: Array(blue.prefix(used)),
            count: count
        )
    }

    private func write(_ displayID: CGDirectDisplayID, table: GammaTable) {
        var red = table.red
        var green = table.green
        var blue = table.blue
        CGSetDisplayTransferByTable(displayID, table.count, &red, &green, &blue)
    }

    private func scaled(_ table: GammaTable, by factor: CGGammaValue) -> GammaTable {
        GammaTable(
            red: table.red.map { $0 * factor },
            green: table.green.map { $0 * factor },
            blue: table.blue.map { $0 * factor },
            count: table.count
        )
    }
}
