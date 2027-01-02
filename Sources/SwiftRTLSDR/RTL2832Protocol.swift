import Foundation

/// RTL2832U USB / SYS / DEMOD / I2C / GPIO register protocol.
final class RTL2832Protocol {
    static let nominalCrystalHz: UInt64 = 28_800_000
    static let defaultIFHz: UInt64 = 3_570_000

    /// Conventional Osmocom/Realtek 16-tap half-symmetric DVB-T FIR coefficients (`page 1, 0x1c..0x2f`).
    static let stockFIRCoefficients: [Int16] = [
        -54, -36, -41, -40, -32, -14, 14, 53,
        101, 156, 215, 273, 327, 372, 404, 421
    ]

    /// Narrowband Kaiser low-pass FIR (`fc = 0.015`, `beta = 2.5`, DC sum 2018) tuned for
    /// low sample rates (`<= 300 kS/s`), where the RTL2832U 4:1 prescaler runs the FIR at 7.2 MHz.
    static let narrowFIRCoefficients: [Int16] = [
        40, 50, 62, 74, 87, 100, 113, 126,
        139, 151, 161, 171, 179, 185, 189, 191
    ]

    static let stockFIRBytes: [UInt8] = try! encodeFIR(stockFIRCoefficients)
    static let narrowFIRBytes: [UInt8] = try! encodeFIR(narrowFIRCoefficients)

    /// Encodes 16 half-symmetric signed taps into the 20 RTL2832U FIR register bytes (`0x1c..0x2f`):
    /// 8 signed 8-bit taps (`-128...127`) followed by 4 packed pairs of signed 12-bit taps (`-2048...2047`).
    static func encodeFIR(_ coeffs: [Int16]) throws -> [UInt8] {
        guard coeffs.count == 16 else {
            throw RTLSDRError.invalidConfiguration("FIR requires exactly 16 half-symmetric taps (got \(coeffs.count))")
        }
        var out = [UInt8](repeating: 0, count: 20)
        for i in 0..<8 {
            guard (-128...127).contains(coeffs[i]) else {
                throw RTLSDRError.invalidConfiguration("FIR tap \(i) (\(coeffs[i])) out of 8-bit range (-128...127)")
            }
            out[i] = UInt8(bitPattern: Int8(coeffs[i]))
        }
        for i in 0..<4 {
            let a = coeffs[8 + 2 * i]
            let b = coeffs[8 + 2 * i + 1]
            guard (-2048...2047).contains(a), (-2048...2047).contains(b) else {
                throw RTLSDRError.invalidConfiguration("FIR taps \(8 + 2 * i)/\(8 + 2 * i + 1) out of 12-bit range (-2048...2047)")
            }
            let ua = UInt16(bitPattern: a) & 0x0fff
            let ub = UInt16(bitPattern: b) & 0x0fff
            out[8 + 3 * i] = UInt8((ua >> 4) & 0xff)
            out[8 + 3 * i + 1] = UInt8(((ua & 0x0f) << 4) | ((ub >> 8) & 0x0f))
            out[8 + 3 * i + 2] = UInt8(ub & 0xff)
        }
        return out
    }

    /// Demodulator initialization sequence (page, register, value, width in bytes).
    static let demodInitSequence: [(UInt8, UInt8, UInt16, Int)] = [
        (1, 1, 20, 1),
        (1, 1, 16, 1),
        (1, 21, 0, 1),
        (1, 22, 0, 1),
        (1, 23, 0, 1),
        (1, 24, 0, 1),
        (1, 25, 0, 1),
        (1, 26, 0, 1),
        (1, 27, 0, 1),
        (1, 28, 202, 1),
        (1, 29, 220, 1),
        (1, 30, 215, 1),
        (1, 31, 216, 1),
        (1, 32, 224, 1),
        (1, 33, 242, 1),
        (1, 34, 14, 1),
        (1, 35, 53, 1),
        (1, 36, 6, 1),
        (1, 37, 80, 1),
        (1, 38, 156, 1),
        (1, 39, 13, 1),
        (1, 40, 113, 1),
        (1, 41, 17, 1),
        (1, 42, 20, 1),
        (1, 43, 113, 1),
        (1, 44, 116, 1),
        (1, 45, 25, 1),
        (1, 46, 65, 1),
        (1, 47, 165, 1),
        (0, 25, 5, 1),
        (1, 147, 240, 1),
        (1, 148, 15, 1),
        (1, 17, 0, 1),
        (1, 4, 0, 1),
        (0, 97, 96, 1),
        (0, 6, 128, 1),
        (1, 177, 27, 1),
        (0, 13, 131, 1)
    ]

    let transport: USBTransport
    private(set) var writeAttempts: UInt64 = 0

    init(transport: USBTransport) {
        self.transport = transport
    }

    let timeoutMs: UInt32 = 500

    private func read(value: UInt16, index: UInt16, length: UInt16) throws -> [UInt8] {
        let bytes = try transport.controlIn(wValue: value, wIndex: index, length: length, timeoutMs: timeoutMs)
        guard bytes.count >= Int(length) else {
            throw RTLSDRError.protocolViolation("short USB control read (\(bytes.count) < \(length))")
        }
        return Array(bytes.prefix(Int(length)))
    }

    private func write(value: UInt16, index: UInt16, data: [UInt8]) throws {
        writeAttempts &+= 1
        try transport.controlOut(wValue: value, wIndex: index | 0x10, data: data, timeoutMs: timeoutMs)
    }

    func usbWriteU8(_ reg: UInt16, _ value: UInt8) throws {
        try write(value: reg, index: 0x100, data: [value])
    }

    func usbWriteU16(_ reg: UInt16, _ value: UInt16) throws {
        let lo = UInt8(value & 0xff)
        let hi = UInt8((value >> 8) & 0xff)
        writeAttempts &+= 1
        try transport.controlOut(wValue: reg, wIndex: 0x110, data: [lo, hi], timeoutMs: timeoutMs)
    }

    func sysWrite(_ reg: UInt16, _ value: UInt8) throws {
        try write(value: reg, index: 0x200, data: [value])
    }

    func sysRead(_ reg: UInt16) throws -> UInt8 {
        try read(value: reg, index: 0x200, length: 1)[0]
    }

    func demodWrite(page: UInt8, reg: UInt8, value: UInt16, width: Int) throws {
        let hi = UInt8((value >> 8) & 0xff)
        let lo = UInt8(value & 0xff)
        let data: [UInt8] = width == 2 ? [hi, lo] : [lo]
        try write(value: (UInt16(reg) << 8) | 0x20, index: UInt16(page), data: data)
        // Required demodulator synchronization readback
        _ = try read(value: 0x0120, index: 0x0a, length: 1)
    }

    func setI2CGate(open: Bool) throws {
        try demodWrite(page: 1, reg: 1, value: open ? 0x18 : 0x10, width: 1)
    }

    func withI2CGate<T>(_ body: () throws -> T) throws -> T {
        try setI2CGate(open: true)
        do {
            let result = try body()
            try setI2CGate(open: false)
            return result
        } catch {
            try? setI2CGate(open: false)
            throw error
        }
    }

    func i2cWrite(address: UInt8, reg: UInt8, value: UInt8) throws {
        try write(value: UInt16(address), index: 0x600, data: [reg, value])
    }

    func i2cRead(address: UInt8, reg: UInt8, length: UInt16) throws -> [UInt8] {
        try write(value: UInt16(address), index: 0x600, data: [reg])
        return try read(value: UInt16(address), index: 0x600, length: length)
    }

    func setGPIO(pin: UInt8, high: Bool) throws {
        let mask: UInt8 = 1 << pin
        let latch = try sysRead(0x3001)
        try sysWrite(0x3001, high ? (latch | mask) : (latch & ~mask))
        let direction = try sysRead(0x3004)
        try sysWrite(0x3004, direction & ~mask)
        let output = try sysRead(0x3003)
        try sysWrite(0x3003, output | mask)
    }

    func resetAndEnableBulkEndpoint(enabled: Bool) throws {
        try usbWriteU16(0x2148, 0x0210)
        if enabled {
            try usbWriteU16(0x2148, 0x0000)
        }
    }

    func softResetDemod() throws {
        try demodWrite(page: 1, reg: 1, value: 0x14, width: 1)
        try demodWrite(page: 1, reg: 1, value: 0x10, width: 1)
    }

    func writeFIR(_ bytes: [UInt8]) throws {
        precondition(bytes.count == 20)
        for i in 0..<20 {
            try demodWrite(page: 1, reg: UInt8(0x1c + i), value: UInt16(bytes[i]), width: 1)
        }
    }

    // MARK: - Math Helpers

    static func correctedCrystalHz(ppm: Int, base: UInt64 = nominalCrystalHz) -> UInt64 {
        UInt64((Int64(base) * (1_000_000 + Int64(ppm))) / 1_000_000)
    }

    static func ppmCorrectionWord(ppm: Int) -> UInt16 {
        let num = Int64(ppm) * (1 << 24)
        let div: Int64 = 1_000_000
        // Euclidean division
        var q = num / div
        let r = num % div
        if r < 0 { q -= 1 }
        return UInt16(bitPattern: Int16(truncatingIfNeeded: (-q) & 0x3fff))
    }

    /// Computes the 28-bit RTL2832U resampler register value (`0x0fff_fffc` mask) and actual achieved sample rate.
    /// For low sample rates (225–300 kS/s), bit 27 (`0x0800_0000`) is mirrored by hardware into bit 28
    /// (`realRatio = ratio | ((ratio & 0x0800_0000) << 1)`), so `0x9f` must receive `0x0900` (not `0x1900`) for 288 kS/s.
    static func sampleRateRatio(for rateHz: UInt32, crystal: UInt64 = nominalCrystalHz) -> (ratio: UInt32, actualHz: UInt32) {
        guard rateHz > 0 else { return (0, 0) }
        let raw = (crystal << 22) / UInt64(rateHz)
        let ratio = UInt32(truncatingIfNeeded: raw) & 0x0fff_fffc
        let realRatio = UInt64(ratio) | ((UInt64(ratio) & 0x0800_0000) << 1)
        // Reject ratios whose high bits cannot be reconstructed by the demodulator.
        guard realRatio > 0, realRatio == (raw & ~3),
              let actual = UInt32(exactly: (crystal << 22) / realRatio) else { return (ratio, 0) }
        return (ratio, actual)
    }

    static func ifFrequencyWord(ifHz: UInt64, crystalHz: UInt64) -> UInt32 {
        let q = Int64((ifHz << 22) / crystalHz)
        return UInt32(truncatingIfNeeded: (-q) & 0x3f_ffff)
    }
}
