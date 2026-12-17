import Foundation
import IOKit
import IOKit.hid

// UI-free core for the SteelSeries Apex Pro (VID 0x1038, PID 0x1610). Everything here is
// `nonisolated` because the app target defaults to MainActor isolation and playback runs
// on a background thread.

nonisolated enum ApexError: LocalizedError {
    case notFound
    case openFailed(Int32)
    case writeFailed(Int32)
    /// The keyboard was unplugged (or powered off) while connected.
    case disconnected

    var errorDescription: String? {
        switch self {
        case .notFound:
            return "Apex Pro not found. Connect the keyboard over USB."
        case .openFailed(let code):
            return String(format: "Couldn't open the Apex Pro (0x%08X). Quit SteelSeries GG if it's running.", UInt32(bitPattern: code))
        case .disconnected:
            return "Apex Pro disconnected. Playback resumes when it's plugged back in."
        case .writeFailed(let code):
            return String(format: "Failed to send data to the Apex Pro (0x%08X).", UInt32(bitPattern: code))
        }
    }
}

nonisolated struct ApexColor: Equatable, Codable {
    var r: UInt8
    var g: UInt8
    var b: UInt8
    static let black = ApexColor(r: 0, g: 0, b: 0)
}

/// Wire format of the Apex Pro vendor interface (UsagePage 0xFFC0).
///
/// Both lighting and OLED are HID *Feature* reports with **no report ID**, 642 bytes long
/// (the descriptor declares a 0x282-byte feature report). The first payload byte is a command:
///
///   RGB  : [0x3A][count][ (keycode, R, G, B) × count ]            — per-key "direct" mode
///   OLED : [0x61][640 bytes][0x00]                                 — 128×40, 1 bit/pixel,
///          row-major, MSB = leftmost pixel (16 bytes per row)
///
/// Sources: OpenRGB `SteelSeriesApexController` (RGB) and `apex-tux` (OLED framebuffer).
nonisolated enum ApexProtocol {
    static let vendorID = 0x1038
    static let productID = 0x1610
    static let usagePage = 0xFFC0

    static let reportLength = 642
    static let oledWidth = 128
    static let oledHeight = 40
    static let oledBytes = oledWidth * oledHeight / 8   // 640
    static let maxKeysPerReport = (reportLength - 2) / 4 // 160

    static let cmdDirectColors: UInt8 = 0x3A
    static let cmdOnboard: UInt8 = 0x3B   // hand lighting back to the keyboard's own profile
    static let cmdOLED: UInt8 = 0x61

    /// Packs a 128×40 bitmap (`true` = lit) into a ready-to-send OLED report.
    static func oledReport(pixels: [Bool]) -> [UInt8] {
        precondition(pixels.count == oledWidth * oledHeight)
        var report = [UInt8](repeating: 0, count: reportLength)
        report[0] = cmdOLED
        for i in 0..<pixels.count where pixels[i] {
            report[1 + i / 8] |= UInt8(0x80 >> (i % 8))
        }
        return report
    }

    static func blankOLEDReport() -> [UInt8] {
        var report = [UInt8](repeating: 0, count: reportLength)
        report[0] = cmdOLED
        return report
    }

    /// Builds a per-key color report. Keys not listed keep their previous color.
    static func keyReport(_ colors: [(code: UInt8, color: ApexColor)]) -> [UInt8] {
        let n = min(colors.count, maxKeysPerReport)
        var report = [UInt8](repeating: 0, count: reportLength)
        report[0] = cmdDirectColors
        report[1] = UInt8(n)
        for i in 0..<n {
            let o = 2 + i * 4
            report[o] = colors[i].code
            report[o + 1] = colors[i].color.r
            report[o + 2] = colors[i].color.g
            report[o + 3] = colors[i].color.b
        }
        return report
    }
}

/// Opens the Apex Pro vendor interface and writes raw feature reports. Thread-safe.
nonisolated final class ApexProController: @unchecked Sendable {
    private var manager: IOHIDManager
    private var device: IOHIDDevice?
    private let lock = NSLock()

    init() {
        manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    }

    var isConnected: Bool {
        lock.lock(); defer { lock.unlock() }
        return device != nil
    }

    func connect() throws {
        lock.lock(); defer { lock.unlock() }
        if device != nil { return }
        // A manager that isn't attached to a run loop never sees later hot-plugs, so use a fresh one per attempt.
        IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatching(manager, nil)
        _ = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        guard let devices = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> else {
            throw ApexError.notFound
        }
        let match = devices.first {
            intProperty($0, kIOHIDVendorIDKey) == ApexProtocol.vendorID
                && intProperty($0, kIOHIDProductIDKey) == ApexProtocol.productID
                && intProperty($0, kIOHIDPrimaryUsagePageKey) == ApexProtocol.usagePage
        }
        guard let match else { throw ApexError.notFound }
        let result = IOHIDDeviceOpen(match, IOOptionBits(kIOHIDOptionsTypeNone))
        guard result == kIOReturnSuccess else { throw ApexError.openFailed(result) }
        device = match
    }

    /// True if the keyboard is still on the USB bus. A fresh manager is used because an unplugged
    /// device's handle stays "valid" until a write fails, and a write may never come (static/off modes).
    func isPresent() -> Bool {
        let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatching(m, [
            kIOHIDVendorIDKey: ApexProtocol.vendorID,
            kIOHIDProductIDKey: ApexProtocol.productID,
        ] as CFDictionary)
        _ = IOHIDManagerOpen(m, IOOptionBits(kIOHIDOptionsTypeNone))
        defer { IOHIDManagerClose(m, IOOptionBits(kIOHIDOptionsTypeNone)) }
        guard let devices = IOHIDManagerCopyDevices(m) as? Set<IOHIDDevice> else { return false }
        return devices.contains { intProperty($0, kIOHIDPrimaryUsagePageKey) == ApexProtocol.usagePage }
    }

    func disconnect() {
        lock.lock(); defer { lock.unlock() }
        if let device { IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone)) }
        device = nil
    }

    /// Sends a 642-byte feature report (see `ApexProtocol`).
    func sendFeature(_ report: [UInt8]) throws {
        lock.lock(); defer { lock.unlock() }
        guard let device else { throw ApexError.notFound }
        let result = report.withUnsafeBufferPointer {
            IOHIDDeviceSetReport(device, kIOHIDReportTypeFeature, 0, $0.baseAddress!, report.count)
        }
        guard result == kIOReturnSuccess else {
            // Unplugging reports kIOReturnNoDevice (0xE00002D8) or kIOReturnNotAttached (0xE00002D9).
            // Drop the dead handle either way so the next connect() opens the keyboard afresh;
            // keeping it is what left the app showing "connected" and never recovering on replug.
            let gone = result == kIOReturnNoDevice || result == kIOReturnNotAttached || result == kIOReturnNotOpen
            if gone {
                IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
                self.device = nil
                throw ApexError.disconnected
            }
            throw ApexError.writeFailed(result)
        }
    }

    func clearOLED() throws { try sendFeature(ApexProtocol.blankOLEDReport()) }

    /// Tells the keyboard to go back to its own stored lighting profile (output report, 64 bytes).
    func releaseToOnboard() throws {
        lock.lock(); defer { lock.unlock() }
        guard let device else { throw ApexError.notFound }
        var report = [UInt8](repeating: 0, count: 64)
        report[0] = ApexProtocol.cmdOnboard
        let result = report.withUnsafeBufferPointer {
            IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, 0, $0.baseAddress!, report.count)
        }
        guard result == kIOReturnSuccess else {
            if result == kIOReturnNoDevice || result == kIOReturnNotAttached {
                IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
                self.device = nil
                throw ApexError.disconnected
            }
            throw ApexError.writeFailed(result)
        }
    }

    private func intProperty(_ device: IOHIDDevice, _ key: String) -> Int? {
        (IOHIDDeviceGetProperty(device, key as CFString) as? NSNumber)?.intValue
    }
}
