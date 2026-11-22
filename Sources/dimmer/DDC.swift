// Apple Silicon DDC/CI framing is adapted from MonitorControl's Arm64DDC.swift
// (MIT). Copyright © MonitorControl. See LICENSES/MonitorControl-MIT.txt.
// Service discovery follows that code's IORegistry walk: an IOMobileFramebufferShim
// (or AppleCLCD2) followed by its DCPAVServiceProxy.

import CoreGraphics
import Foundation
import IOKit

enum VCP {
    static let brightness: UInt8 = 0x10
    static let powerMode: UInt8 = 0xD6
    static let powerOn: UInt16 = 0x01
    static let powerOff: UInt16 = 0x04
}

struct VCPReading {
    var current: UInt16
    var max: UInt16
}

enum DDC {
    static func write(service: CFTypeRef?, displayID: CGDirectDisplayID, command: UInt8, value: UInt16) -> Bool {
        #if arch(arm64)
        guard let service else { return false }
        return Arm64DDC.write(service: service, command: command, value: value)
        #else
        _ = service
        return IntelDDC.write(displayID: displayID, command: command, value: value)
        #endif
    }

    static func read(service: CFTypeRef?, displayID: CGDirectDisplayID, command: UInt8) -> VCPReading? {
        #if arch(arm64)
        guard let service else { return nil }
        return Arm64DDC.read(service: service, command: command)
        #else
        _ = service
        return IntelDDC.read(displayID: displayID, command: command)
        #endif
    }
}

struct ExternalAVService {
    var service: CFTypeRef
    var name: String
    var vendorID: UInt32
    var productID: UInt32
    var serial: UInt32

    static func discover() -> [ExternalAVService] {
        #if arch(arm64)
        return Arm64DDC.discover()
        #else
        return []
        #endif
    }
}

enum Arm64DDC {
    private static let chipAddress: UInt8 = 0x37
    private static let dataAddress: UInt8 = 0x51

    static func write(service: CFTypeRef, command: UInt8, value: UInt16) -> Bool {
        let packet = framed(payload: [command, UInt8(value >> 8), UInt8(value & 0xFF)], includeDataAddress: true)
        var ok = false
        for _ in 0..<2 {
            usleep(10_000)
            ok = writePacket(service, packet) || ok
        }
        return ok
    }

    static func read(service: CFTypeRef, command: UInt8) -> VCPReading? {
        let variants: [(includeDataAddress: Bool, offset: UInt32)] = [
            (true, UInt32(dataAddress)),
            (false, 0),
        ]
        for _ in 0..<2 {
            for variant in variants {
                let packet = framed(payload: [command], includeDataAddress: variant.includeDataAddress)
                guard writePacket(service, packet) else { continue }
                usleep(40_000)
                guard let reply = readPacket(service, offset: variant.offset, count: 12) else { continue }
                DebugLog.line("ddc reply \(reply.map { String(format: "%02x", $0) }.joined(separator: " "))")
                if let reading = accepted(reply, command: command) {
                    return reading
                }
            }
        }
        return nil
    }

    static func discover() -> [ExternalAVService] {
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        if root == 0 { return [] }
        defer { IOObjectRelease(root) }

        var iterator: io_iterator_t = 0
        let options = IOOptionBits(kIORegistryIterateRecursively)
        guard IORegistryEntryCreateIterator(root, kIOServicePlane, options, &iterator) == KERN_SUCCESS else {
            return []
        }
        defer { IOObjectRelease(iterator) }

        var pending: FramebufferInfo?
        var found: [ExternalAVService] = []
        while true {
            let entry = IOIteratorNext(iterator)
            if entry == 0 { break }
            defer { IOObjectRelease(entry) }

            guard let name = registryName(entry) else { continue }
            if name == "IOMobileFramebufferShim" || name == "AppleCLCD2" {
                pending = framebufferInfo(entry)
            } else if name == "DCPAVServiceProxy" {
                let location = registryString(entry, key: "Location")
                if location == "External",
                   let created = IOAVServiceCreateWithService(kCFAllocatorDefault, entry)?.takeRetainedValue() {
                    let info = pending ?? FramebufferInfo()
                    found.append(ExternalAVService(
                        service: created,
                        name: info.name,
                        vendorID: info.vendorID,
                        productID: info.productID,
                        serial: info.serial
                    ))
                }
                pending = nil
            }
        }
        return found
    }

    private struct FramebufferInfo {
        var name = ""
        var vendorID: UInt32 = 0
        var productID: UInt32 = 0
        var serial: UInt32 = 0
    }

    private static func framed(payload: [UInt8], includeDataAddress: Bool) -> [UInt8] {
        let seed: UInt8 = includeDataAddress ? ((chipAddress << 1) ^ dataAddress) : (chipAddress << 1)
        var packet = [UInt8(0x80 | (payload.count + 1)), UInt8(payload.count)] + payload + [0]
        packet[packet.count - 1] = checksum(seed: seed, bytes: packet, end: packet.count - 2)
        return packet
    }

    private static func writePacket(_ service: CFTypeRef, _ packet: [UInt8]) -> Bool {
        var bytes = packet
        let count = UInt32(bytes.count)
        return bytes.withUnsafeMutableBytes { buffer in
            IOAVServiceWriteI2C(
                service,
                UInt32(chipAddress),
                UInt32(dataAddress),
                buffer.baseAddress,
                count
            ) == kIOReturnSuccess
        }
    }

    private static func readPacket(_ service: CFTypeRef, offset: UInt32, count: Int) -> [UInt8]? {
        var reply = [UInt8](repeating: 0, count: count)
        let replyCount = UInt32(reply.count)
        let ok = reply.withUnsafeMutableBytes { buffer in
            IOAVServiceReadI2C(service, UInt32(chipAddress), offset, buffer.baseAddress, replyCount) == kIOReturnSuccess
        }
        return ok ? reply : nil
    }

    private static func accepted(_ reply: [UInt8], command: UInt8) -> VCPReading? {
        guard reply.count >= 11, let reading = parse(reply) else { return nil }
        let checksumOK = checksum(seed: 0x50, bytes: reply, end: reply.count - 2) == reply[reply.count - 1]
        let signatureOK = reply[0] == 0x6E && reply[2] == 0x02 && reply[4] == command
        return (checksumOK || signatureOK) ? reading : nil
    }

    private static func parse(_ reply: [UInt8]) -> VCPReading? {
        let layouts = [(6, 7, 8, 9), (5, 6, 7, 8)]
        for layout in layouts {
            let maxIndex = layout.1
            let currentIndex = layout.3
            guard reply.count > currentIndex else { continue }
            let max = (UInt16(reply[layout.0]) << 8) | UInt16(reply[maxIndex])
            let current = (UInt16(reply[layout.2]) << 8) | UInt16(reply[currentIndex])
            if max > 0 && max <= 1000 && current <= max {
                return VCPReading(current: current, max: max)
            }
        }
        return nil
    }

    private static func checksum(seed: UInt8, bytes: [UInt8], end: Int) -> UInt8 {
        var value = seed
        guard end >= 0 else { return value }
        for index in 0...end {
            value ^= bytes[index]
        }
        return value
    }

    private static func framebufferInfo(_ entry: io_registry_entry_t) -> FramebufferInfo {
        var info = FramebufferInfo()
        guard let raw = IORegistryEntryCreateCFProperty(entry, "DisplayAttributes" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? NSDictionary,
              let product = raw["ProductAttributes"] as? NSDictionary else {
            return info
        }
        info.name = product["ProductName"] as? String ?? ""
        if let number = product["LegacyManufacturerID"] as? NSNumber {
            info.vendorID = number.uint32Value
        }
        if let number = product["ProductID"] as? NSNumber {
            info.productID = number.uint32Value
        }
        if let number = product["SerialNumber"] as? NSNumber {
            info.serial = number.uint32Value
        }
        return info
    }

    private static func registryName(_ entry: io_registry_entry_t) -> String? {
        var bytes = [CChar](repeating: 0, count: 128)
        guard IORegistryEntryGetName(entry, &bytes) == KERN_SUCCESS else { return nil }
        return String(cString: bytes)
    }

    private static func registryString(_ entry: io_registry_entry_t, key: String) -> String? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String
    }
}

@_silgen_name("IOAVServiceCreateWithService")
func IOAVServiceCreateWithService(_ allocator: CFAllocator?, _ service: io_service_t) -> Unmanaged<CFTypeRef>?

@_silgen_name("IOAVServiceWriteI2C")
func IOAVServiceWriteI2C(
    _ service: CFTypeRef,
    _ chipAddress: UInt32,
    _ dataAddress: UInt32,
    _ inputBuffer: UnsafeMutableRawPointer?,
    _ inputBufferSize: UInt32
) -> IOReturn

@_silgen_name("IOAVServiceReadI2C")
func IOAVServiceReadI2C(
    _ service: CFTypeRef,
    _ chipAddress: UInt32,
    _ offset: UInt32,
    _ outputBuffer: UnsafeMutableRawPointer?,
    _ outputBufferSize: UInt32
) -> IOReturn

enum DebugLog {
    static func line(_ message: String) {
        guard ProcessInfo.processInfo.environment["DIMMER_DEBUG"] == "1" else { return }
        fputs("dimmer: \(message)\n", stderr)
        fflush(stderr)
    }
}
