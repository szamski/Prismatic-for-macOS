#!/usr/bin/env swift
//
// apex-probe.swift — smoke-test the SteelSeries Apex Pro (VID 0x1038, PID 0x1610)
// vendor HID interface: draws a test pattern on the OLED and sets every key to a color.
//
//   swift tools/apex-probe.swift            # OLED border + diagonal, all keys blue
//   swift tools/apex-probe.swift oled       # OLED only
//   swift tools/apex-probe.swift rgb 255 0 0
//
// Both commands are HID *Feature* reports (no report ID, 642 bytes) on UsagePage 0xFFC0:
//   OLED : [0x61][640 bytes, 128x40, 1 bit/pixel, row-major, MSB = leftmost][0x00]
//   RGB  : [0x3A][count][ (keycode, R, G, B) × count ]

import Foundation
import IOKit
import IOKit.hid

func intProp(_ d: IOHIDDevice, _ k: String) -> Int? {
    (IOHIDDeviceGetProperty(d, k as CFString) as? NSNumber)?.intValue
}

let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
IOHIDManagerSetDeviceMatching(manager, nil)
_ = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
let devices = (IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>) ?? []
guard let dev = devices.first(where: {
    intProp($0, kIOHIDVendorIDKey) == 0x1038 && intProp($0, kIOHIDProductIDKey) == 0x1610
        && intProp($0, kIOHIDPrimaryUsagePageKey) == 0xFFC0
}) else { print("Apex Pro vendor interface not found"); exit(1) }

let openResult = IOHIDDeviceOpen(dev, IOOptionBits(kIOHIDOptionsTypeNone))
print("open: " + String(format: "0x%08x", openResult))
guard openResult == kIOReturnSuccess else { exit(2) }

func sendFeature(_ bytes: [UInt8]) -> IOReturn {
    bytes.withUnsafeBufferPointer {
        IOHIDDeviceSetReport(dev, kIOHIDReportTypeFeature, 0, $0.baseAddress!, bytes.count)
    }
}

func oledTestFrame() -> [UInt8] {
    var report = [UInt8](repeating: 0, count: 642)
    report[0] = 0x61
    func set(_ x: Int, _ y: Int) {
        guard (0..<128).contains(x), (0..<40).contains(y) else { return }
        let bit = x + y * 128
        report[1 + bit / 8] |= UInt8(0x80 >> (bit % 8))
    }
    for x in 0..<128 { set(x, 0); set(x, 39) }
    for y in 0..<40 { set(0, y); set(127, y) }
    for i in 0..<40 { set(i * 128 / 40, i) }          // diagonal
    for x in 8..<24 { for y in 8..<16 { set(x, y) } } // filled block, top-left (orientation marker)
    return report
}

let keycodes: [UInt8] = [
    0x04,0x05,0x06,0x07,0x08,0x09,0x0A,0x0B,0x0C,0x0D,0x0E,0x0F,0x10,0x11,0x12,0x13,0x14,0x15,0x16,0x17,
    0x18,0x19,0x1A,0x1B,0x1C,0x1D,0x1E,0x1F,0x20,0x21,0x22,0x23,0x24,0x25,0x26,0x27,0x28,0x29,0x2A,0x2B,
    0x2C,0x2D,0x2E,0x2F,0x30,0x32,0x33,0x34,0x35,0x36,0x37,0x38,0x39,0x3A,0x3B,0x3C,0x3D,0x3E,0x3F,0x40,
    0x41,0x42,0x43,0x44,0x45,0x46,0x47,0x48,0x49,0x4A,0x4B,0x4C,0x4D,0x4E,0x4F,0x50,0x51,0x52,0x64,0xE0,
    0xE1,0xE2,0xE3,0xE4,0xE5,0xE6,0xE7,0xF0,0x31,0x87,0x88,0x89,0x8A,0x8B,0x53,0x54,0x55,0x56,0x57,0x58,
    0x59,0x5A,0x5B,0x5C,0x5D,0x5E,0x5F,0x60,0x61,0x62,0x63,0xFB,
]

func allKeys(_ r: UInt8, _ g: UInt8, _ b: UInt8) -> [UInt8] {
    var report = [UInt8](repeating: 0, count: 642)
    let n = min(keycodes.count, (642 - 2) / 4)
    report[0] = 0x3A
    report[1] = UInt8(n)
    for i in 0..<n {
        report[2 + i * 4] = keycodes[i]
        report[3 + i * 4] = r; report[4 + i * 4] = g; report[5 + i * 4] = b
    }
    return report
}

let args = Array(CommandLine.arguments.dropFirst())
let mode = args.first ?? "all"
if mode == "all" || mode == "oled" {
    print("OLED: " + String(format: "0x%08x", sendFeature(oledTestFrame())))
}
if mode == "all" || mode == "rgb" {
    let v = args.dropFirst().compactMap { UInt8($0) }
    let (r, g, b) = v.count == 3 ? (v[0], v[1], v[2]) : (0, 80, 255)
    print("RGB: " + String(format: "0x%08x", sendFeature(allKeys(r, g, b))))
}
IOHIDDeviceClose(dev, IOOptionBits(kIOHIDOptionsTypeNone))
