import Foundation

/// Errors thrown by `SwiftRTLSDR`.
public enum RTLSDRError: Error, LocalizedError, Equatable, Sendable {
    case deviceNotFound
    case accessDenied
    case disconnected
    case timeout
    case pipeStalled
    case usbIO(code: Int32)
    case protocolViolation(String)
    case unsupportedTuner
    case pllUnlocked
    case invalidConfiguration(String)
    case closed

    public var errorDescription: String? {
        switch self {
        case .deviceNotFound: return "No compatible RTL-SDR USB device found."
        case .accessDenied: return "USB access denied (device may be in use by another app or blocked by sandbox)."
        case .disconnected: return "RTL-SDR device was disconnected."
        case .timeout: return "USB transfer timed out."
        case .pipeStalled: return "USB pipe stalled."
        case .usbIO(let code): return "USB I/O error (\(code))."
        case .protocolViolation(let msg): return "RTL2832U protocol error: \(msg)"
        case .unsupportedTuner: return "Unsupported or undetected RTL-SDR tuner chip."
        case .pllUnlocked: return "Tuner PLL failed to lock on requested frequency."
        case .invalidConfiguration(let msg): return "Invalid SDR configuration: \(msg)"
        case .closed: return "RTL-SDR device is closed."
        }
    }
}

/// Attached RTL-SDR USB device descriptor.
public struct RTLSDRDeviceInfo: Equatable, Hashable, Sendable, Identifiable {
    public let index: Int
    internal var registryEntryID: UInt64 = 0
    public let locationID: UInt32
    public let vendorID: UInt16
    public let productID: UInt16
    public let manufacturer: String
    public let product: String
    public let serial: String

    public var id: UInt32 { locationID }

    public var displayName: String {
        let parts = [manufacturer, product].filter { !$0.isEmpty }
        if !parts.isEmpty { return parts.joined(separator: " ") }
        return String(format: "RTL-SDR (%04X:%04X)", vendorID, productID)
    }

    public var isBlogV4: Bool {
        manufacturer == "RTLSDRBlog" && product == "Blog V4"
    }

    public init(
        index: Int,
        locationID: UInt32,
        vendorID: UInt16,
        productID: UInt16,
        manufacturer: String = "",
        product: String = "",
        serial: String = ""
    ) {
        self.index = index
        self.locationID = locationID
        self.vendorID = vendorID
        self.productID = productID
        self.manufacturer = manufacturer
        self.product = product
        self.serial = serial
    }
}

/// Supported Rafael Micro silicon tuner families.
public enum TunerKind: String, Equatable, Sendable {
    /// R820T / R820T2 / R860-compatible tuner at I2C address `0x34`.
    case r820t = "R820T/R820T2"
    /// R828D tuner at I2C address `0x74` (including RTL-SDR Blog V4).
    case r828d = "R828D"
}

/// Tuner gain control mode.
public enum GainMode: Equatable, Sendable {
    /// Hardware LNA + mixer AGC enabled.
    case automatic
    /// Target in tenths of dB. Hardware settings saturate at the LNA-first range with VGA at code 8.
    case manual(tenthsDB: Int)
    /// Explicit per-stage manual gain codes (each `0...15`): LNA (`R5[3:0]`), Mixer (`R7[3:0]`), VGA (`R12[3:0]`).
    case stages(lna: UInt8, mixer: UInt8, vga: UInt8)
    /// Per-stage hybrid AGC/manual control (`nil` = hardware AGC, `0...15` = manual code)
    /// with R82xx takeover thresholds (`R13` LNA VTHH/VTHL, default `0x53`; `R14` Mixer VTHH/VTHL, default `0x75`).
    case hybrid(
        lna: UInt8? = nil,
        mixer: UInt8? = nil,
        vga: UInt8 = 8,
        lnaThreshold: UInt8 = 0x53,
        mixerThreshold: UInt8 = 0x75
    )
}

/// Direct ADC sampling mode (for HF reception below 28.8 MHz on non-upconverter dongles).
public enum DirectSamplingMode: Int, Equatable, Sendable {
    case off = 0
    case iBranch = 1
    case qBranch = 2
}

/// RTL2832U 16-tap half-symmetric demodulator anti-alias FIR (`page 1, reg 0x1c..0x2f`).
public enum DemodFIR: Equatable, Sendable {
    /// Selects the narrow anti-alias FIR at low sample rates (`<= 300 kS/s`, where the
    /// 4:1 hardware prescaler engages) and the stock DVB-T FIR above `300 kS/s`.
    case automatic
    /// Conventional Osmocom/Realtek DVB-T 16-tap FIR at all sample rates.
    case stock
    /// Narrowband Kaiser low-pass FIR (`K(0.015, 2.5)`) for strong alias rejection at `225–300 kS/s`.
    case narrow
    /// Explicit 16 half-symmetric taps (`c[0..7]` in `-128...127`, `c[8..15]` in `-2048...2047`).
    case custom([Int16])
}
