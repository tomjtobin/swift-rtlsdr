/// Matched analog filter / LO / demodulator settings. Explicit profiles
/// target R820T-family hardware only. Automatic tracks the bandwidth request.
public enum IFProfile: UInt32, Sendable {
    case automatic = 0
    case low = 1_525_000
    case medium = 2_000_000
    case narrow = 2_300_000
    case wide = 3_570_000
}

/// Digital levels in unsigned ADC counts, not calibrated antenna power.
public struct SignalMeasurement: Sendable {
    public let span: Int
    public let rms: Double
    public let railBytes: Int
    public let byteCount: Int
    public var clippingFraction: Double { Double(railBytes) / Double(byteCount) }

    public init?(_ iq: UnsafeBufferPointer<UInt8>) {
        guard !iq.isEmpty, iq.count.isMultiple(of: 2) else { return nil }
        var low: UInt8 = 255, high: UInt8 = 0
        var power = 0.0, rails = 0
        for byte in iq {
            low = min(low, byte)
            high = max(high, byte)
            if byte == 0 || byte == 255 { rails += 1 }
            let value = Double(byte) - 127.5
            power += value * value
        }
        span = Int(high) - Int(low)
        byteCount = iq.count
        railBytes = rails
        rms = (power / Double(iq.count)).squareRoot()
    }
}
