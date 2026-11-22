import CoreGraphics
import Foundation
import IOKit
import IOKit.i2c

// Intel DDC uses the public IOFramebuffer I2C interface (IOI2CInterface.h) and the
// VESA DDC/CI packet. ddcctl and MonitorControl were the references; neither
// implementation is copied here. Apple Silicon does not expose this interface.

enum IntelDDC {
    private static var preferredBus: [CGDirectDisplayID: UInt32] = [:]

    static func write(displayID: CGDirectDisplayID, command: UInt8, value: UInt16) -> Bool {
        let high = UInt8((value >> 8) & 0xFF)
        let low = UInt8(value & 0xFF)
        var packet: [UInt8] = [0x51, 0x84, 0x03, command, high, low, 0]
        packet[6] = xor(0x6E, packet[0], packet[1], packet[2], packet[3], packet[4], packet[5])
        return send(displayID: displayID, packet: packet, readReply: false) != nil
    }

    static func read(displayID: CGDirectDisplayID, command: UInt8) -> VCPReading? {
        var packet: [UInt8] = [0x51, 0x82, 0x01, command, 0]
        packet[4] = xor(0x6E, packet[0], packet[1], packet[2], packet[3])
        guard let reply = send(displayID: displayID, packet: packet, readReply: true) else {
            return nil
        }
        return parse(reply)
    }

    private static func send(displayID: CGDirectDisplayID, packet: [UInt8], readReply: Bool) -> [UInt8]? {
        let framebuffer = CGDisplayIOServicePort(displayID)
        if framebuffer == 0 { return nil }

        var count: IOItemCount = 0
        guard IOFBGetI2CInterfaceCount(framebuffer, &count) == kIOReturnSuccess, count > 0 else {
            return nil
        }

        var buses = Array(0..<UInt32(count))
        if let cached = preferredBus[displayID], let index = buses.firstIndex(of: cached) {
            buses.remove(at: index)
            buses.insert(cached, at: 0)
        }

        for bus in buses {
            if let reply = send(framebuffer: framebuffer, bus: bus, packet: packet, readReply: readReply) {
                preferredBus[displayID] = bus
                return reply
            }
        }
        return nil
    }

    private static func send(
        framebuffer: io_service_t,
        bus: UInt32,
        packet: [UInt8],
        readReply: Bool
    ) -> [UInt8]? {
        var interface: io_service_t = 0
        guard IOFBCopyI2CInterfaceForBus(framebuffer, IOOptionBits(bus), &interface) == kIOReturnSuccess else {
            return nil
        }
        defer { IOObjectRelease(interface) }

        var connect: IOI2CConnectRef?
        guard IOI2CInterfaceOpen(interface, 0, &connect) == kIOReturnSuccess, let connect else {
            return nil
        }
        defer { IOI2CInterfaceClose(connect, 0) }

        var request = IOI2CRequest()
        request.sendTransactionType = IOOptionBits(kIOI2CSimpleTransactionType)
        request.sendAddress = 0x6E
        let packetCount = UInt32(packet.count)
        request.sendBytes = packetCount
        request.replyTransactionType = IOOptionBits(kIOI2CNoTransactionType)
        let started = packet.withUnsafeBytes { raw -> IOReturn in
            request.sendBuffer = vm_address_t(bitPattern: raw.baseAddress)
            return IOI2CSendRequest(connect, 0, &request)
        }
        guard started == kIOReturnSuccess, request.result == kIOReturnSuccess else {
            return nil
        }
        if !readReply { return [] }

        usleep(30_000)
        var reply = [UInt8](repeating: 0, count: 11)
        let replyCount = UInt32(reply.count)
        var readRequest = IOI2CRequest()
        readRequest.sendTransactionType = IOOptionBits(kIOI2CNoTransactionType)
        readRequest.replyTransactionType = IOOptionBits(kIOI2CDDCciReplyTransactionType)
        readRequest.replyAddress = 0x6F
        readRequest.replyBytes = replyCount
        let readStarted = reply.withUnsafeMutableBytes { raw -> IOReturn in
            readRequest.replyBuffer = vm_address_t(bitPattern: raw.baseAddress)
            return IOI2CSendRequest(connect, 0, &readRequest)
        }
        guard readStarted == kIOReturnSuccess, readRequest.result == kIOReturnSuccess else {
            return nil
        }
        return reply
    }

    private static func parse(_ reply: [UInt8]) -> VCPReading? {
        let layouts = [(6, 7, 8, 9), (5, 6, 7, 8)]
        for layout in layouts {
            guard reply.count > layout.3 else { continue }
            let max = (UInt16(reply[layout.0]) << 8) | UInt16(reply[layout.1])
            let current = (UInt16(reply[layout.2]) << 8) | UInt16(reply[layout.3])
            if max > 0 && max <= 1000 && current <= max {
                return VCPReading(current: current, max: max)
            }
        }
        return nil
    }

    private static func xor(_ seed: UInt8, _ bytes: UInt8...) -> UInt8 {
        bytes.reduce(seed) { $0 ^ $1 }
    }
}

@_silgen_name("CGDisplayIOServicePort")
func CGDisplayIOServicePort(_ display: CGDirectDisplayID) -> io_service_t
