import Foundation

/// Rafael Micro R820T / R820T2 / R860 / R828D silicon tuner driver.
final class R82xxTuner {
    private static let initialRegisters: [UInt8] = [
        0x83, 0x32, 0x75, 0xc0, 0x40, 0xd6, 0x6c, 0xf5, 0x63, 0x75, 0x68, 0x6c,
        0x83, 0x80, 0x00, 0x0f, 0x00, 0xc0, 0x30, 0x48, 0xcc, 0x60, 0x00, 0x54,
        0xae, 0x4a, 0xc0
    ]

    private static let standardMux: [(UInt64, UInt8, UInt8, UInt8)] = [
        (0,           0b1000, 0b0000_0010, 0b1101_1111),
        (50_000_000,  0b1000, 0b0000_0010, 0b1011_1110),
        (55_000_000,  0b1000, 0b0000_0010, 0b1000_1011),
        (60_000_000,  0b1000, 0b0000_0010, 0b0111_1011),
        (65_000_000,  0b1000, 0b0000_0010, 0b0110_1001),
        (70_000_000,  0b1000, 0b0000_0010, 0b0101_1000),
        (75_000_000,  0b0000, 0b0000_0010, 0b0100_0100),
        (90_000_000,  0b0000, 0b0000_0010, 0b0011_0100),
        (110_000_000, 0b0000, 0b0000_0010, 0b0010_0100),
        (140_000_000, 0b0000, 0b0000_0010, 0b0001_0100),
        (180_000_000, 0b0000, 0b0000_0010, 0b0001_0011),
        (250_000_000, 0b0000, 0b0000_0010, 0b0001_0001),
        (280_000_000, 0b0000, 0b0000_0010, 0b0000_0000),
        (310_000_000, 0b0000, 0b0100_0001, 0b0000_0000),
        (588_000_000, 0b0000, 0b0100_0000, 0b0000_0000)
    ]

    private static let initBeforeCal: [(UInt8, UInt8, UInt8)] = [
        (12, 0, 15),
        (19, 49, 63),
        (29, 0, 56)
    ]

    private static let initAfterCal: [(UInt8, UInt8, UInt8)] = [
        (11, 107, 239), (7, 0, 128), (6, 16, 48), (30, 64, 96),
        (5, 0, 128), (31, 0, 128), (15, 0, 128), (25, 96, 96),
        (29, 229, 199), (28, 36, 248), (13, 83, 255), (14, 117, 255),
        (5, 0, 96), (6, 0, 8), (17, 56, 8), (23, 48, 48),
        (10, 64, 96), (29, 0, 56), (28, 0, 4), (6, 0, 64),
        (26, 48, 48), (29, 24, 56), (28, 36, 4), (30, 13, 31),
        (26, 32, 48)
    ]

    private static let standbySequence: [(UInt8, UInt8, UInt8)] = [
        (6, 177, 255), (5, 179, 255), (7, 58, 255), (8, 64, 255),
        (9, 192, 255), (10, 58, 255), (12, 53, 255), (15, 104, 255),
        (17, 3, 255), (23, 244, 255), (25, 12, 255)
    ]

    let kind: TunerKind
    let isBlogV4: Bool
    var crystalHz: UInt64 = RTL2832Protocol.nominalCrystalHz
    private(set) var ifHz: UInt64 = RTL2832Protocol.defaultIFHz
    private(set) var filCalCode: UInt8 = 0
    private(set) var ditheringEnabled: Bool = true
    private(set) var shadow: [UInt8] = R82xxTuner.initialRegisters
    private var selectedInput: UInt8?

    var i2cAddress: UInt8 {
        kind == .r820t ? 0x34 : 0x74
    }

    init(kind: TunerKind, isBlogV4: Bool) {
        self.kind = kind
        self.isBlogV4 = isBlogV4
        if kind == .r828d && !isBlogV4 { crystalHz = 16_000_000 }
    }

    /// Probes I2C addresses `0x34` (R820T/R820T2/R860) and `0x74` (R828D) for chip ID `0x69`.
    static func detect(using com: RTL2832Protocol) throws -> TunerKind {
        for (addr, kind): (UInt8, TunerKind) in [(0x34, .r820t), (0x74, .r828d)] {
            do {
                let data = try com.i2cRead(address: addr, reg: 0, length: 1)
                if data.first == 0x69 { return kind }
            } catch RTLSDRError.pipeStalled {
                continue
            }
        }
        throw RTLSDRError.unsupportedTuner
    }

    func initialize(using com: RTL2832Protocol) throws {
        selectedInput = nil
        for (idx, val) in Self.initialRegisters.enumerated() {
            try com.i2cWrite(address: i2cAddress, reg: UInt8(idx + 5), value: val)
            shadow[idx] = val
        }
        try writeMany(com, Self.initBeforeCal)
        let capCode = try calibrate(using: com)
        self.filCalCode = capCode
        try write(com, reg: 0x0a, value: 0x10 | capCode, mask: 0x1f)
        try writeMany(com, Self.initAfterCal)
    }

    func standby(using com: RTL2832Protocol) throws {
        for (reg, val, mask) in Self.standbySequence {
            try write(com, reg: reg, value: val, mask: mask)
        }
    }

    static let defaultLNAThreshold: UInt8 = 0x53
    static let defaultMixerThreshold: UInt8 = 0x75

    func setGain(using com: RTL2832Protocol, mode: GainMode) throws {
        switch mode {
        case .automatic:
            if shadow[0x0d - 5] != Self.defaultLNAThreshold {
                try write(com, reg: 0x0d, value: Self.defaultLNAThreshold, mask: 0xff)
            }
            if shadow[0x0e - 5] != Self.defaultMixerThreshold {
                try write(com, reg: 0x0e, value: Self.defaultMixerThreshold, mask: 0xff)
            }
            try writeMany(com, [
                (0x05, 0x00, 0x10),
                (0x07, 0x10, 0x10),
                (0x0c, 0x0b, 0x9f)
            ])
        case .manual(let tenthsDB):
            let (lna, mixer) = Self.gainSteps(tenthsDB: tenthsDB)
            try writeMany(com, [
                (0x05, 0x10, 0x10),
                (0x07, 0x00, 0x10),
                (0x0c, 0x08, 0x9f),
                (0x05, lna, 0x0f),
                (0x07, mixer, 0x0f)
            ])
        case .stages(let lna, let mixer, let vga):
            let cLNA = min(15, lna)
            let cMix = min(15, mixer)
            let cVGA = min(15, vga)
            try writeMany(com, [
                (0x05, 0x10 | cLNA, 0x1f),
                (0x07, cMix, 0x1f),
                (0x0c, cVGA, 0x9f)
            ])
        case .hybrid(let lna, let mixer, let vga, let lnaThreshold, let mixerThreshold):
            var ops: [(UInt8, UInt8, UInt8)] = [
                (0x0d, lnaThreshold, 0xff),
                (0x0e, mixerThreshold, 0xff)
            ]
            if let lna {
                ops.append((0x05, 0x10 | min(15, lna), 0x1f))
            } else {
                ops.append((0x05, 0x00, 0x10))
            }
            if let mixer {
                ops.append((0x07, min(15, mixer), 0x1f))
            } else {
                ops.append((0x07, 0x10, 0x10))
            }
            ops.append((0x0c, min(15, vga), 0x9f))
            try writeMany(com, ops)
        }
    }

    /// Reads the live hardware LNA AGC gain code (`R3[3:0]`, `0...15`) over I2C.
    func readLiveLNAGain(using com: RTL2832Protocol) throws -> UInt8 {
        let status = try readReversed(com, count: 4)
        return status[3] & 0x0f
    }

    /// Enables or disables R82xx fractional-N PLL sigma-delta dithering (`R18` / `0x12` bit 4, active-low).
    func setDithering(using com: RTL2832Protocol, enabled: Bool) throws {
        try write(com, reg: 0x12, value: enabled ? 0x00 : 0x10, mask: 0x10)
        self.ditheringEnabled = enabled
    }

    static func approximateTenthsDB(lna: UInt8, mixer: UInt8, vga: UInt8) -> Int {
        let l = lnaGainTenthsDB[Int(min(15, lna))]
        let m = mixerGainTenthsDB[Int(min(15, mixer))]
        let vgaDelta = (Int(min(15, vga)) - 8) * 35
        return max(0, l + m + vgaDelta)
    }

    /// Configures the R82xx internal IF bandpass filter (`R10` / `R11`) for `bandwidthHz`.
    /// Returns the IF center in Hz for the demodulator and local oscillator.
    @discardableResult
    func setBandwidth(using com: RTL2832Protocol, bandwidthHz: UInt32, profile: IFProfile = .automatic) throws -> UInt64 {
        let cfg = bandwidthConfig(for: bandwidthHz, profile: profile)
        // R10[4] = FILT_Q, R10[3:0] = FILT_CODE (0 = widest .. 15 = narrowest)
        try write(com, reg: 0x0a, value: cfg.reg0a & 0x1f, mask: 0x1f)
        // R11[7:5] = FILT_BW / narrow-mode control, R11[3:0] = HP_COR (0x0f = lowest HPF corner)
        try write(com, reg: 0x0b, value: cfg.reg0b, mask: 0xef)
        self.ifHz = cfg.ifHz
        return cfg.ifHz
    }

    struct BandwidthConfig: Equatable {
        let reg0a: UInt8
        let reg0b: UInt8
        let ifHz: UInt64
    }

    /// Select the IF and filter together. Use the requested tuner bandwidth,
    /// which follows the actual sample rate only in automatic bandwidth mode.
    /// The R820T medium profile was measured on a SMArt v5 (see RELEASE.md).
    /// Keep the calibrated response for the unmeasured R828D and wider windows.
    func bandwidthConfig(for bandwidthHz: UInt32, profile: IFProfile = .automatic) -> BandwidthConfig {
        let cal = filCalCode & 0x0f
        switch profile {
        case .automatic: break
        case .low, .medium:
            return BandwidthConfig(reg0a: 0x0b, reg0b: 0x8a, ifHz: UInt64(profile.rawValue))
        case .narrow:
            return bandwidthConfig(for: 288_000)
        case .wide:
            return bandwidthConfig(for: 2_400_000)
        }
        switch bandwidthHz {
        case ..<600_000:
            return BandwidthConfig(reg0a: 0x0f, reg0b: 0x8f, ifHz: 2_300_000)
        case 1_400_000...1_500_000 where kind == .r820t:
            // Keep this near the measured HD window. Extending it down to
            // 1.2 MS/s caused clipping with the scanner's hardware AGC.
            return BandwidthConfig(reg0a: 0x0b, reg0b: 0x8a, ifHz: 2_000_000)
        case ..<1_750_000:
            return BandwidthConfig(reg0a: 0x10 | cal, reg0b: 0x6b, ifHz: RTL2832Protocol.defaultIFHz)
        case ..<2_200_000:
            return BandwidthConfig(reg0a: 0x10 | min(cal, 0x04), reg0b: 0x0f, ifHz: RTL2832Protocol.defaultIFHz)
        default:
            return BandwidthConfig(reg0a: 0x10, reg0b: 0x0f, ifHz: RTL2832Protocol.defaultIFHz)
        }
    }

    // Fine adjustment only affects the divider register, not PLL feasibility.
    func validateRF(_ hz: UInt64, intermediate: UInt64) throws {
        let offset = isBlogV4 && hz < RTL2832Protocol.nominalCrystalHz ? RTL2832Protocol.nominalCrystalHz : 0
        guard hz <= 1_770_000_000,
              (try? Self.computePLL(loHz: hz + offset + intermediate, crystalHz: crystalHz,
                                    fine: 0, powerRef: 0)) != nil else {
            throw RTLSDRError.invalidConfiguration("RF frequency outside PLL range")
        }
    }

    @discardableResult
    func tune(using com: RTL2832Protocol, rfHz: UInt64) throws -> UInt64 {
        let upconvert: UInt64 = (isBlogV4 && rfHz < RTL2832Protocol.nominalCrystalHz)
            ? RTL2832Protocol.nominalCrystalHz : 0
        let loHz = rfHz + upconvert + ifHz

        let mux = Self.standardMux.last(where: { $0.0 <= loHz }) ?? Self.standardMux[0]
        let drain: UInt8
        if isBlogV4 {
            switch rfHz {
            case 0...2_200_000, 85_000_000...112_000_000, 172_000_000...242_000_000:
                drain = 0
            default:
                drain = 8
            }
        } else {
            drain = mux.1
        }

        try writeMany(com, [
            (0x17, drain, 0x08),
            (0x1a, mux.2, 0xc3),
            (0x1b, mux.3, 0xff),
            (0x10, 0x00, 0x0b),
            (0x08, 0x00, 0x3f),
            (0x09, 0x00, 0x3f)
        ])

        let actualLO = try setPLL(using: com, loHz: loHz)

        if kind == .r828d {
            let input: UInt8 = isBlogV4 ? Self.v4Input(rfHz) : (rfHz <= 345_000_000 ? 1 : 0)
            if isBlogV4 && input == 2 {
                try writeMany(com, [(0x1a, 0x40, 0xc3), (0x1b, 0x00, 0xff)])
            }
            if selectedInput != input {
                if isBlogV4 {
                    try write(com, reg: 0x06, value: input == 2 ? 8 : 0, mask: 8)
                    let reg05: UInt8 = input == 0 ? 0x00 : (input == 1 ? 0x60 : 0x20)
                    try write(com, reg: 0x05, value: reg05, mask: 0x60)
                    try com.setGPIO(pin: 5, high: input != 2)
                } else {
                    try write(com, reg: 0x05, value: input == 0 ? 0x00 : 0x60, mask: 0x60)
                }
                selectedInput = input
            }
        }

        let offset = ifHz + upconvert
        return actualLO > offset ? (actualLO - offset) : 0
    }

    // MARK: - Calibration & PLL

    private func calibrate(using com: RTL2832Protocol) throws -> UInt8 {
        for attempt in 0..<2 {
            try writeMany(com, [(0x0b, 0x60, 0x60), (0x0f, 0x04, 0x04), (0x10, 0x00, 0x03)])
            _ = try setPLL(using: com, loHz: 56_000_000)
            try writeMany(com, [(0x0b, 0x10, 0x10), (0x0b, 0x00, 0x10), (0x0f, 0x00, 0x04)])
            let status = try readReversed(com, count: 5)
            let raw = status[4] & 0x0f
            let code: UInt8 = raw == 15 ? 0 : raw
            if code != 0 || attempt == 1 {
                return code
            }
        }
        return 0
    }

    private func setPLL(using com: RTL2832Protocol, loHz: UInt64) throws -> UInt64 {
        try writeMany(com, [(0x10, 0x00, 0x10), (0x1a, 0x00, 0x0c), (0x12, 0x80, 0xe0)])
        let status = try readReversed(com, count: 5)
        let fine = (status[4] >> 4) & 0x03
        let powerRef: UInt8 = kind == .r820t ? 2 : 1
        let plan = try Self.computePLL(loHz: loHz, crystalHz: crystalHz, fine: fine, powerRef: powerRef)

        try writeMany(com, [
            (0x10, plan.divider << 5, 0xe0),
            (0x14, plan.integerReg, 0xff),
            (0x12, plan.sdm == 0 ? 0x08 : 0x00, 0x08),
            (0x16, UInt8((plan.sdm >> 8) & 0xff), 0xff),
            (0x15, UInt8(plan.sdm & 0xff), 0xff)
        ])

        for attempt in 0..<2 {
            let lockReg = try readReversed(com, count: 3)
            if (lockReg[2] & 0x40) != 0 {
                try write(com, reg: 0x1a, value: 0x08, mask: 0x08)
                return plan.actualHz
            }
            if attempt == 0 {
                try write(com, reg: 0x12, value: 0x60, mask: 0xe0)
                usleep(5_000)
            }
        }
        throw RTLSDRError.pllUnlocked
    }

    struct PLLPlan: Equatable {
        let divider: UInt8
        let integerReg: UInt8
        let sdm: UInt16
        let actualHz: UInt64
    }

    static func computePLL(loHz: UInt64, crystalHz: UInt64, fine: UInt8, powerRef: UInt8) throws -> PLLPlan {
        guard loHz > 0, loHz <= 1_770_000_000, crystalHz > 0 else {
            throw RTLSDRError.pllUnlocked
        }
        let ratio = 1_770_000_000 / loHz
        let rawLog2 = ratio > 0 ? (63 - ratio.leadingZeroBitCount) : 0
        let div = min(6, rawLog2)
        let mix: UInt64 = 1 << (div + 1)

        let fineAdjust = fine < powerRef ? 1 : (fine > powerRef ? -1 : 0)
        // Clamp to 0...7 (at 1090 MHz div == 0, so fine == 3 must clamp to 0 rather than underflow).
        let divider = min(7, max(0, div + fineAdjust))

        let vco = loHz * mix
        let twoXtal = 2 * crystalHz
        let integer = vco / twoXtal
        // Six NI bits and two SI bits encode N - 13. A 16 MHz R828D needs N > 63.
        guard (13...268).contains(integer) else {
            throw RTLSDRError.pllUnlocked
        }

        let rem = vco % twoXtal
        let sdm = UInt16(min(65535, (rem * 32768) / crystalHz))
        let intMinus13 = integer - 13
        let intReg = UInt8((intMinus13 / 4) + ((intMinus13 % 4) << 6))
        let actual = (twoXtal * (integer * 65536 + UInt64(sdm))) / (65536 * mix)

        return PLLPlan(divider: UInt8(divider), integerReg: intReg, sdm: sdm, actualHz: actual)
    }

    /// Estimated relative gain (tenths of dB) per LNA code (`0...15`).
    private static let lnaGainTenthsDB: [Int] = [
        0, 30, 70, 100, 130, 150, 180, 210, 230, 270, 280, 300, 310, 340, 350, 360
    ]

    /// Estimated relative gain (tenths of dB) per mixer code (`0...15`).
    private static let mixerGainTenthsDB: [Int] = [
        0, 20, 40, 50, 70, 80, 100, 110, 120, 140, 150, 170, 170, 180, 180, 180
    ]

    /// Distinct estimates reachable by filling the LNA first, at VGA code 8.
    static let manualGainsTenthsDB: [Int] = {
        let maxLNA = lnaGainTenthsDB[15]
        return Set(lnaGainTenthsDB + mixerGainTenthsDB.map { maxLNA + $0 }).sorted()
    }()

    /// LNA-first gain staging for weak signals
    /// raises LNA (`0 -> 15`, up to ~36 dB) before raising mixer (`0 -> 15`, up to ~18 dB).
    static func gainSteps(tenthsDB: Int) -> (lna: UInt8, mixer: UInt8) {
        let target = max(0, tenthsDB)
        if target >= lnaGainTenthsDB[15] + mixerGainTenthsDB[15] {
            return (15, 15)
        }
        // Fill LNA stage first (0..15)
        let maxLNA = lnaGainTenthsDB[15]
        if target <= maxLNA {
            var bestLNA = 0
            var bestDiff = Int.max
            for code in 0..<lnaGainTenthsDB.count {
                let diff = abs(lnaGainTenthsDB[code] - target)
                if diff < bestDiff {
                    bestDiff = diff
                    bestLNA = code
                }
            }
            return (UInt8(bestLNA), 0)
        }
        // LNA saturated at 15 -> fill mixer stage (1..15) for remaining gain
        let remaining = target - maxLNA
        var bestMix = 0
        var bestDiff = Int.max
        for code in 0..<mixerGainTenthsDB.count {
            let diff = abs(mixerGainTenthsDB[code] - remaining)
            if diff < bestDiff {
                bestDiff = diff
                bestMix = code
            }
        }
        return (15, UInt8(bestMix))
    }

    static func v4Input(_ hz: UInt64) -> UInt8 {
        if hz < RTL2832Protocol.nominalCrystalHz { return 2 }
        if hz < 250_000_000 { return 1 }
        return 0
    }

    // MARK: - Low-level I2C Helpers

    private func readReversed(_ com: RTL2832Protocol, count: UInt16) throws -> [UInt8] {
        try com.i2cRead(address: i2cAddress, reg: 0, length: count).map(Self.reverseBits)
    }

    private func write(_ com: RTL2832Protocol, reg: UInt8, value: UInt8, mask: UInt8) throws {
        let idx = Int(reg) - 5
        let next = (shadow[idx] & ~mask) | (value & mask)
        try com.i2cWrite(address: i2cAddress, reg: reg, value: next)
        shadow[idx] = next
    }

    private func writeMany(_ com: RTL2832Protocol, _ rows: [(UInt8, UInt8, UInt8)]) throws {
        for (reg, val, mask) in rows {
            try write(com, reg: reg, value: val, mask: mask)
        }
    }

    static func reverseBits(_ b: UInt8) -> UInt8 {
        var x = b
        x = ((x & 0xf0) >> 4) | ((x & 0x0f) << 4)
        x = ((x & 0xcc) >> 2) | ((x & 0x33) << 2)
        x = ((x & 0xaa) >> 1) | ((x & 0x55) << 1)
        return x
    }
}
