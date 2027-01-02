import Foundation

/// Native Swift RTL-SDR receiver backed by macOS IOKit (no `libusb`, no `librtlsdr`).
public final class RTLSDRDevice: @unchecked Sendable {
    // Protect configuration and lifecycle state, never hold across client callbacks.
    private let lock = NSCondition()
    private var reader: Thread?
    private var cancelling = false
    private var closed = false
    private let transport: USBTransport
    private let com: RTL2832Protocol
    private var tuner: R82xxTuner!
    private var needsRecovery = false
    private var enabledBiasPins: Set<UInt8> = []
    private var isOpen = true
    private var requestedRF: UInt64?
    private var directRF: UInt64 = 0
    private var requestedRate: UInt32 = 2_048_000
    private var rtlBase: UInt64 = 28_800_000
    private var tunerBase: UInt64 = 28_800_000
    private var appliedFIRBytes: [UInt8] = RTL2832Protocol.stockFIRBytes
    private var rtlClock: UInt64 { RTL2832Protocol.correctedCrystalHz(ppm: config.ppmCorrection, base: rtlBase) }

    public let info: RTLSDRDeviceInfo
    private struct Configuration {
        var profile: IFProfile = .automatic
        var demodFIR: DemodFIR = .stock
        var tunerKind: TunerKind = .r820t
        var centerFrequencyHz: UInt64 = 0
        var sampleRateHz: UInt32 = 2_048_000
        var tunerBandwidthHz: UInt32 = 0 // 0 = automatic (tracks sample rate)
        var ppmCorrection: Int = 0
        var gainMode: GainMode = .automatic
        var ditheringEnabled: Bool = true
        var digitalAGCEnabled: Bool = false
        var directSampling: DirectSamplingMode = .off
        var biasTeeEnabled: Bool = false
        var testModeEnabled: Bool = false
    }
    private var config = Configuration()

    public var tunerKind: TunerKind { lock.withLock { config.tunerKind } }
    public var centerFrequencyHz: UInt64 { lock.withLock { config.centerFrequencyHz } }
    public var sampleRateHz: UInt32 { lock.withLock { config.sampleRateHz } }
    public var tunerBandwidthHz: UInt32 { lock.withLock { config.tunerBandwidthHz } }
    /// Nominal analog IF for the committed settings. Direct sampling bypasses the tuner.
    public var intermediateFrequencyHz: UInt64 {
        lock.withLock {
            guard config.directSampling == .off else { return 0 }
            let bw = config.tunerBandwidthHz == 0 ? config.sampleRateHz : config.tunerBandwidthHz
            return tuner.bandwidthConfig(for: bw, profile: config.profile).ifHz
        }
    }

    public var ppmCorrection: Int { lock.withLock { config.ppmCorrection } }
    public var gainMode: GainMode { lock.withLock { config.gainMode } }
    public var ditheringEnabled: Bool { lock.withLock { config.ditheringEnabled } }
    public var digitalAGCEnabled: Bool { lock.withLock { config.digitalAGCEnabled } }
    public var directSampling: DirectSamplingMode { lock.withLock { config.directSampling } }
    public var demodFIR: DemodFIR { lock.withLock { config.demodFIR } }
    public var biasTeeEnabled: Bool { lock.withLock { config.biasTeeEnabled } }
    public var testModeEnabled: Bool { lock.withLock { config.testModeEnabled } }

    /// Enumerates all attached RTL2832U-compatible USB devices via IOKit.
    public static func enumerateDevices() -> [RTLSDRDeviceInfo] {
        IOKitUSBTransport.enumerateDevices()
    }

    /// Opens an attached RTL-SDR device by 0-based enumeration index.
    public convenience init(index: Int = 0) throws {
        let list = Self.enumerateDevices()
        guard index >= 0 && index < list.count else {
            throw RTLSDRError.deviceNotFound
        }
        try self.init(info: list[index])
    }

    /// Opens a specific enumerated RTL-SDR device.
    public convenience init(info: RTLSDRDeviceInfo) throws {
        let transport = try IOKitUSBTransport(info: info)
        do {
            try self.init(info: info, transport: transport)
        } catch {
            transport.close()
            throw error
        }
    }

    /// Designated initializer accepting any `USBTransport` (including mock transports for unit tests).
    public init(info: RTLSDRDeviceInfo, transport: USBTransport) throws {
        self.info = info
        self.transport = transport
        self.com = RTL2832Protocol(transport: transport)
        try initializeHardware()
    }

    deinit {
        close()
    }

    private func initializeHardware() throws {
        try com.usbWriteU8(0x2000, 0x09)
        try com.usbWriteU16(0x2158, 0x0200)
        try com.resetAndEnableBulkEndpoint(enabled: false)
        try com.sysWrite(0x300b, 0x22)
        try com.sysWrite(0x3000, 0xe8)
        for (page, reg, val, width) in RTL2832Protocol.demodInitSequence {
            try com.demodWrite(page: page, reg: reg, value: val, width: width)
        }

        let detected = try com.withI2CGate {
            try R82xxTuner.detect(using: com)
        }
        if info.isBlogV4 && detected != .r828d {
            throw RTLSDRError.unsupportedTuner
        }
        config.tunerKind = detected
        self.tuner = R82xxTuner(kind: detected, isBlogV4: info.isBlogV4)

        tunerBase = tuner.crystalHz
        try com.withI2CGate {
            try tuner.initialize(using: com)
            try applyDemodPathLocked()
            try tuner.setGain(using: com, mode: .automatic)
        }
        try applySampleRateLocked(config.sampleRateHz)
        try applyIFLocked(ifHz: tuner.ifHz)
        try com.softResetDemod()
    }

    private var outputMode: UInt16 {
        config.testModeEnabled ? 0x03 : (config.digitalAGCEnabled ? 0x25 : 0x05)
    }

    private func applyDemodPathLocked() throws {
        if config.directSampling != .off {
            try tuner.standby(using: com)
            try com.demodWrite(page: 1, reg: 0xb1, value: 0x1a, width: 1)
            try com.demodWrite(page: 0, reg: 0x08, value: 0xcd, width: 1)
            try com.demodWrite(page: 1, reg: 0x15, value: 0x00, width: 1)
            try com.demodWrite(page: 0, reg: 0x06, value: config.directSampling == .iBranch ? 0x80 : 0x90, width: 1)
            try com.demodWrite(page: 0, reg: 0x19, value: outputMode, width: 1)
        } else {
            try com.demodWrite(page: 1, reg: 0xb1, value: 0x1a, width: 1)
            try com.demodWrite(page: 0, reg: 0x08, value: 0x4d, width: 1)
            try com.demodWrite(page: 1, reg: 0x15, value: 0x01, width: 1)
            try com.demodWrite(page: 0, reg: 0x06, value: 0x80, width: 1)
            try com.demodWrite(page: 0, reg: 0x19, value: outputMode, width: 1)
        }
    }

    private func applySampleRateLocked(_ hz: UInt32) throws {
        guard (225_001...300_000).contains(hz) || (900_001...3_200_000).contains(hz) else {
            throw RTLSDRError.invalidConfiguration("sample rate \(hz) Hz out of RTL2832U range (225001...300000 or 900001...3200000)")
        }
        let (ratio, actual) = RTL2832Protocol.sampleRateRatio(for: hz, crystal: rtlBase)
        guard actual > 0, abs(Int(actual) - Int(hz)) < 10 else {
            throw RTLSDRError.invalidConfiguration("rate outside crystal range")
        }
        if config.tunerBandwidthHz == 0 && config.directSampling == .off {
            try validateBandwidthLocked(actual)
        }
        try com.demodWrite(page: 1, reg: 0x9f, value: UInt16((ratio >> 16) & 0xffff), width: 2)
        try com.demodWrite(page: 1, reg: 0xa1, value: UInt16(ratio & 0xffff), width: 2)
        try applyDemodFIRLocked(mode: config.demodFIR, sampleRateHz: actual)
        try com.softResetDemod()
        if config.tunerBandwidthHz == 0 && config.directSampling == .off {
            try applyTunerBandwidthLocked(actual)
        }
        requestedRate = hz
        config.sampleRateHz = actual
    }

    private func firBytes(for mode: DemodFIR, sampleRateHz: UInt32) throws -> [UInt8] {
        switch mode {
        case .automatic:
            return sampleRateHz <= 300_000 ? RTL2832Protocol.narrowFIRBytes : RTL2832Protocol.stockFIRBytes
        case .stock:
            return RTL2832Protocol.stockFIRBytes
        case .narrow:
            return RTL2832Protocol.narrowFIRBytes
        case .custom(let coeffs):
            return try RTL2832Protocol.encodeFIR(coeffs)
        }
    }

    private func applyDemodFIRLocked(mode: DemodFIR, sampleRateHz: UInt32, force: Bool = false) throws {
        let bytes = try firBytes(for: mode, sampleRateHz: sampleRateHz)
        guard force || bytes != appliedFIRBytes else { return }
        try com.writeFIR(bytes)
        appliedFIRBytes = bytes
    }

    private func validateBandwidthLocked(_ hz: UInt32) throws {
        if let requestedRF {
            let next = tuner.bandwidthConfig(for: hz, profile: config.profile)
            try tuner.validateRF(requestedRF, intermediate: next.ifHz)
        }
    }

    private func applyTunerBandwidthLocked(_ bwHz: UInt32) throws {
        let previousIF = tuner.ifHz
        let effectiveIF = try com.withI2CGate {
            let nextIF = try tuner.setBandwidth(using: com, bandwidthHz: bwHz, profile: config.profile)
            // Keep LO aligned with rfHz + ifHz if IF shifted after setCenterFrequency was already called.
            if nextIF != previousIF, let requestedRF {
                let actual = try tuner.tune(using: com, rfHz: requestedRF)
                config.centerFrequencyHz = actual
            }
            return nextIF
        }
        try applyIFLocked(ifHz: effectiveIF)
    }

    private func applyIFLocked(ifHz: UInt64) throws {
        let word = RTL2832Protocol.ifFrequencyWord(ifHz: ifHz, crystalHz: rtlClock)
        try com.demodWrite(page: 1, reg: 0x19, value: UInt16((word >> 16) & 0x3f), width: 1)
        try com.demodWrite(page: 1, reg: 0x1a, value: UInt16((word >> 8) & 0xff), width: 1)
        try com.demodWrite(page: 1, reg: 0x1b, value: UInt16(word & 0xff), width: 1)
    }

    // MARK: - Public Tuning & Gain API

    /// Distinct estimated gain steps with LNA-first allocation and VGA code 8.
    /// Intermediate targets are rounded to the nearest available stage setting.
    public var supportedGainsTenthsDB: [Int] {
        R82xxTuner.manualGainsTenthsDB
    }

    @discardableResult
    public func setSampleRate(_ hz: UInt32) throws -> UInt32 {
        try configure {
            try applySampleRateLocked(hz)
            return config.sampleRateHz
        }
    }

    @discardableResult
    public func setCenterFrequency(_ hz: UInt64) throws -> UInt64 {
        try configure { try tuneLocked(hz) }
    }

    private func tuneLocked(_ hz: UInt64) throws -> UInt64 {
        if config.directSampling != .off {
            guard hz < rtlBase else { throw RTLSDRError.invalidConfiguration("direct sampling frequency") }
            try applyIFLocked(ifHz: hz)
            try com.softResetDemod()
            directRF = hz
            config.centerFrequencyHz = (((hz << 22) / rtlClock) * rtlClock) >> 22
        } else {
            try tuner.validateRF(hz, intermediate: tuner.ifHz)
            let actual = try com.withI2CGate { try tuner.tune(using: com, rfHz: hz) }
            try applyIFLocked(ifHz: tuner.ifHz)
            requestedRF = hz
            config.centerFrequencyHz = actual
        }
        return config.centerFrequencyHz
    }

    private func retuneLocked() throws {
        if config.directSampling != .off {
            _ = try tuneLocked(directRF)
        } else if let requestedRF {
            _ = try tuneLocked(requestedRF)
        } else {
            try applyIFLocked(ifHz: tuner.ifHz)
            config.centerFrequencyHz = 0
        }
    }

    /// Sets the tuner IF filter bandwidth in Hz, or `0` for automatic tracking of `sampleRateHz`.
    public func setTunerBandwidth(_ hz: UInt32) throws {
        try configure {
            config.profile = .automatic
            if config.directSampling == .off {
                let bandwidth = hz == 0 ? config.sampleRateHz : hz
                try validateBandwidthLocked(bandwidth)
                try applyTunerBandwidthLocked(bandwidth)
            }
            config.tunerBandwidthHz = hz
        }
    }

    public var ifProfile: IFProfile { lock.withLock { config.profile } }

    /// A profile replaces any explicit bandwidth. Returning to automatic
    /// resumes sample-rate tracking. Changes use the same rollback as retunes.
    public func setIFProfile(_ profile: IFProfile) throws {
        try configure {
            guard profile == .automatic || config.tunerKind == .r820t else {
                throw RTLSDRError.invalidConfiguration("Explicit IF requires R820T")
            }
            config.profile = profile
            config.tunerBandwidthHz = 0
            if config.directSampling == .off {
                try validateBandwidthLocked(config.sampleRateHz)
                try applyTunerBandwidthLocked(config.sampleRateHz)
            }
        }
    }

    /// Programmed manual codes. AGC and direct sampling have no fixed codes.
    public var stageGains: (lna: UInt8, mixer: UInt8, vga: UInt8)? {
        lock.withLock {
            guard config.directSampling == .off else { return nil }
            switch config.gainMode {
            case .automatic: return nil
            case .manual(let target):
                let (lna, mixer) = R82xxTuner.gainSteps(tenthsDB: target)
                return (lna, mixer, 8)
            case .stages(let lna, let mixer, let vga): return (lna, mixer, vga)
            case .hybrid(let lna, let mixer, let vga, _, _):
                guard let lna, let mixer else { return nil }
                return (lna, mixer, vga)
            }
        }
    }

    public func setGainMode(_ mode: GainMode) throws {
        switch mode {
        case .stages(let lna, let mixer, let vga):
            guard lna <= 15 && mixer <= 15 && vga <= 15 else {
                throw RTLSDRError.invalidConfiguration("stage gain codes must be in 0...15 (got lna=\(lna), mixer=\(mixer), vga=\(vga))")
            }
        case .hybrid(let lna, let mixer, let vga, _, _):
            guard (lna == nil || lna! <= 15) && (mixer == nil || mixer! <= 15) && vga <= 15 else {
                throw RTLSDRError.invalidConfiguration("hybrid gain codes must be nil or in 0...15 (got lna=\(String(describing: lna)), mixer=\(String(describing: mixer)), vga=\(vga))")
            }
        case .automatic, .manual:
            break
        }
        try configure {
            if config.directSampling == .off {
                try com.withI2CGate { try tuner.setGain(using: com, mode: mode) }
            }
            config.gainMode = mode
        }
    }

    /// Sets individual R82xx manual gain stages (each `0...15`):
    /// - `lna`: RF low-noise amplifier (`R5[3:0]`, ~0–36 dB)
    /// - `mixer`: RF-to-IF mixer (`R7[3:0]`, ~0–18 dB)
    /// - `vga`: post-IF-filter variable-gain amplifier (`R12[3:0]`, default `8`, ~3.5 dB/step)
    public func setStageGains(lna: UInt8, mixer: UInt8, vga: UInt8) throws {
        try setGainMode(.stages(lna: lna, mixer: mixer, vga: vga))
    }

    /// Sets hybrid per-stage AGC/manual control (`nil` = hardware AGC, `0...15` = manual code)
    /// with R82xx takeover thresholds (`R13` LNA, `R14` Mixer).
    public func setHybridGain(
        lna: UInt8? = nil,
        mixer: UInt8? = nil,
        vga: UInt8 = 8,
        lnaThreshold: UInt8 = 0x53,
        mixerThreshold: UInt8 = 0x75
    ) throws {
        try setGainMode(.hybrid(
            lna: lna,
            mixer: mixer,
            vga: vga,
            lnaThreshold: lnaThreshold,
            mixerThreshold: mixerThreshold
        ))
    }

    /// Reads the tuner's live hardware LNA gain code (`R3[3:0]`, `0...15`) over I2C.
    /// Useful for observing wideband pre-IF RF overload while LNA AGC is enabled.
    public func readLiveLNAGain() throws -> UInt8 {
        try withOpenLock {
            guard config.directSampling == .off else {
                throw RTLSDRError.invalidConfiguration("direct sampling bypasses tuner")
            }
            return try com.withI2CGate {
                try tuner.readLiveLNAGain(using: com)
            }
        }
    }

    /// Requested manual target, estimated per-stage gain, or zero in automatic mode (tenths of dB).
    public var currentGainTenthsDB: Int {
        switch gainMode {
        case .automatic:
            return 0
        case .manual(let tenthsDB):
            return tenthsDB
        case .stages(let lna, let mixer, let vga):
            return R82xxTuner.approximateTenthsDB(lna: lna, mixer: mixer, vga: vga)
        case .hybrid(let lna, let mixer, let vga, _, _):
            guard let lna, let mixer else { return 0 }
            return R82xxTuner.approximateTenthsDB(lna: lna, mixer: mixer, vga: vga)
        }
    }

    /// Enables or disables R82xx fractional-N PLL dithering (helps suppress spurs on narrowband signals).
    public func setDithering(_ enabled: Bool) throws {
        try configure {
            if config.directSampling == .off {
                try com.withI2CGate { try tuner.setDithering(using: com, enabled: enabled) }
            }
            config.ditheringEnabled = enabled
        }
    }

    public func setDigitalAGC(_ enabled: Bool) throws {
        try configure {
            try com.demodWrite(page: 0, reg: 0x19, value: config.testModeEnabled ? 3 : (enabled ? 0x25 : 0x05), width: 1)
            config.digitalAGCEnabled = enabled
        }
    }

    /// Configures the RTL2832U 16-tap half-symmetric anti-alias FIR (`page 1, reg 0x1c..0x2f`).
    /// Defaults to `.stock` for drop-in `librtlsdr` parity. Pass `.automatic` to engage the
    /// narrow FIR at `<= 300 kS/s` and restore stock above `300 kS/s`, or `.narrow` / `.custom`.
    public func setDemodFIR(_ fir: DemodFIR) throws {
        if case .custom(let coeffs) = fir {
            _ = try RTL2832Protocol.encodeFIR(coeffs)
        }
        try configure {
            let bytes = try firBytes(for: fir, sampleRateHz: config.sampleRateHz)
            if bytes != appliedFIRBytes {
                try com.writeFIR(bytes)
                try com.softResetDemod()
                appliedFIRBytes = bytes
            }
            config.demodFIR = fir
        }
    }

    private func applyPPMLocked(_ ppm: Int) throws {
        let word = RTL2832Protocol.ppmCorrectionWord(ppm: ppm)
        try com.demodWrite(page: 1, reg: 0x3e, value: (word >> 8) & 0x3f, width: 1)
        try com.demodWrite(page: 1, reg: 0x3f, value: word & 0xff, width: 1)
    }

    public func setPPMCorrection(_ ppm: Int) throws {
        guard (-488...488).contains(ppm) else {
            throw RTLSDRError.invalidConfiguration("PPM \(ppm) out of range (-488...488)")
        }
        try configure {
            try applyPPMLocked(ppm)
            tuner.crystalHz = RTL2832Protocol.correctedCrystalHz(ppm: ppm, base: tunerBase)
            config.ppmCorrection = ppm
            try retuneLocked()
        }
    }

    public func setBiasTee(_ enabled: Bool, gpio: UInt8 = 0) throws {
        guard gpio < 8 else { throw RTLSDRError.invalidConfiguration("GPIO index") }
        try withOpenLock {
            // A failure can occur after the latch write. Keep the pin owned until cleared.
            if enabled { enabledBiasPins.insert(gpio) }
            try com.setGPIO(pin: gpio, high: enabled)
            if !enabled { enabledBiasPins.remove(gpio) }
            if gpio == 0 { config.biasTeeEnabled = enabled }
        }
    }

    public func setTestMode(_ enabled: Bool) throws {
        try configure {
            let value: UInt16 = enabled ? 3 : (config.digitalAGCEnabled ? 0x25 : 5)
            try com.demodWrite(page: 0, reg: 0x19, value: value, width: 1)
            config.testModeEnabled = enabled
        }
    }

    public var crystalFrequencies: (rtl: UInt32, tuner: UInt32) {
        lock.withLock { (UInt32(rtlClock), UInt32(tuner.crystalHz)) }
    }

    public func setCrystalFrequencies(rtl: UInt32, tunerHz: UInt32) throws {
        guard rtl == 0 || (28_799_000...28_801_000).contains(rtl),
              tunerHz == 0 || (16_000_000...32_000_000).contains(tunerHz) else {
            throw RTLSDRError.invalidConfiguration("crystal frequency")
        }
        try configure {
            let base = rtl == 0 ? rtlBase : UInt64(rtl)
            guard directRF < base else { throw RTLSDRError.invalidConfiguration("direct sampling frequency") }
            let ratio = RTL2832Protocol.sampleRateRatio(for: requestedRate, crystal: base)
            guard abs(Int(ratio.actualHz) - Int(requestedRate)) < 10 else {
                throw RTLSDRError.invalidConfiguration("rate outside crystal range")
            }
            let changed = base != rtlBase
            rtlBase = base
            tunerBase = tunerHz == 0 ? base : UInt64(tunerHz)
            tuner.crystalHz = RTL2832Protocol.correctedCrystalHz(ppm: config.ppmCorrection, base: tunerBase)
            if changed { try applySampleRateLocked(requestedRate) }
            try retuneLocked()
        }
    }

    public func readEEPROM(offset: UInt8, count: Int) throws -> [UInt8] {
        guard (0...(256 - Int(offset))).contains(count) else {
            throw RTLSDRError.invalidConfiguration("EEPROM range")
        }
        return try withOpenLock {
            try (0..<count).map { try com.i2cRead(address: 0xa0, reg: offset + UInt8($0), length: 1)[0] }
        }
    }

    /// Persistent writes can change USB identification. A failed write may be partial.
    public func writeEEPROM(offset: UInt8, bytes: [UInt8]) throws {
        guard bytes.count <= 256 - Int(offset) else { throw RTLSDRError.invalidConfiguration("EEPROM range") }
        try withOpenLock {
            guard reader == nil else { throw RTLSDRError.accessDenied }
            for (index, value) in bytes.enumerated() {
                let reg = offset + UInt8(index)
                if try com.i2cRead(address: 0xa0, reg: reg, length: 1)[0] == value { continue }
                try com.i2cWrite(address: 0xa0, reg: reg, value: value)
                Thread.sleep(forTimeInterval: 0.01)
                guard try com.i2cRead(address: 0xa0, reg: reg, length: 1)[0] == value else {
                    throw RTLSDRError.protocolViolation("EEPROM verification failed")
                }
            }
        }
    }

    public func setDirectSampling(_ mode: DirectSamplingMode) throws {
        try configure {
            guard mode != config.directSampling else { return }
            if mode == .off {
                try validateBandwidthLocked(config.tunerBandwidthHz == 0 ? config.sampleRateHz : config.tunerBandwidthHz)
            }
            config.directSampling = mode
            try restorePathLocked()
            try retuneLocked()
        }
    }

    private func restorePathLocked() throws {
        try com.withI2CGate {
            if config.directSampling == .off {
                try tuner.initialize(using: com)
                try tuner.setGain(using: com, mode: config.gainMode)
                try tuner.setDithering(using: com, enabled: config.ditheringEnabled)
                let bw = config.tunerBandwidthHz
                try tuner.setBandwidth(using: com, bandwidthHz: bw == 0 ? config.sampleRateHz : bw, profile: config.profile)
            }
            try applyDemodPathLocked()
        }
    }

    // The lock hides tentative settings. After a partial transfer, software rollback
    // alone cannot restore the PLL, IF or register shadow. Replay before any more I/O.
    private func configure<T>(_ change: () throws -> T) throws -> T {
        try withOpenLock {
            let writes = com.writeAttempts
            let previous = config
            let clocks = (rtlBase, tunerBase, tuner.crystalHz)
            let targets = (requestedRate, requestedRF, directRF)
            do {
                return try change()
            } catch {
                config = previous
                (rtlBase, tunerBase, tuner.crystalHz) = clocks
                (requestedRate, requestedRF, directRF) = targets
                guard writes != com.writeAttempts else { throw error }
                needsRecovery = true
                if reader != nil {
                    cancelling = true
                    transport.cancelAsync()
                }
                throw error
            }
        }
    }

    private func recoverLocked() throws {
        guard reader == nil else { throw RTLSDRError.accessDenied }
        try restorePathLocked()
        try applyPPMLocked(config.ppmCorrection)
        try applySampleRateLocked(requestedRate)
        try applyDemodFIRLocked(mode: config.demodFIR, sampleRateHz: config.sampleRateHz, force: true)
        try com.softResetDemod()
        try retuneLocked()
        needsRecovery = false
    }

    public func resetBuffer() throws {
        try withOpenLock {
            guard reader == nil else { throw RTLSDRError.accessDenied }
            // Clear host-side stalls while the FIFO is held in reset. Doing this
            // after enabling the endpoint can overrun the first transfer.
            try com.resetAndEnableBulkEndpoint(enabled: false)
            try transport.clearBulkIn()
            try com.usbWriteU16(0x2148, 0)
        }
    }

    // MARK: - Streaming I/O

    public func readSync(into buffer: UnsafeMutablePointer<UInt8>, length: Int, timeoutMs: UInt32 = 1000) throws -> Int {
        try withOpenLock {
            guard reader == nil else { throw RTLSDRError.accessDenied }
            guard length > 0, UInt32(exactly: length) != nil else { throw RTLSDRError.invalidConfiguration("read length") }
            return try transport.readBulkSync(into: buffer, length: length, timeoutMs: timeoutMs)
        }
    }

    public func readSync(count: Int, timeoutMs: UInt32 = 1000) throws -> [UInt8] {
        guard count > 0, UInt32(exactly: count) != nil else { throw RTLSDRError.invalidConfiguration("read count") }
        var out = [UInt8](repeating: 0, count: count)
        let n = try out.withUnsafeMutableBufferPointer { ptr in
            try readSync(into: ptr.baseAddress!, length: count, timeoutMs: timeoutMs)
        }
        if n < out.count { out.removeSubrange(n..<out.count) }
        return out
    }

    /// Streams queued asynchronous bulk transfers on the calling thread's RunLoop
    /// until `cancelAsync()` is called or the device disconnects.
    public func readAsync(
        bufferCount: UInt32 = 16,
        bufferLength: UInt32 = 262_144,
        handler: @escaping (_ bytes: UnsafePointer<UInt8>, _ length: Int) -> Void
    ) throws {
        try withOpenLock {
            guard reader == nil else { throw RTLSDRError.accessDenied }
            reader = Thread.current
            cancelling = false
        }
        defer {
            lock.lock()
            reader = nil
            if !isOpen { finishCloseLocked() }
            lock.broadcast()
            lock.unlock()
        }
        try transport.stream(bufferCount, bufferLength, ready: {
            // Replay cancellation requested between reserving and arming the ring.
            lock.withLock { if cancelling { transport.cancelAsync() } }
        }, callback: handler)
    }

    public func cancelAsync() {
        lock.withLock {
            guard reader != nil else { return }
            cancelling = true
            transport.cancelAsync()
        }
    }

    /// A callback may request close. Its reader finishes teardown after it returns.
    public func close() {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        isOpen = false
        if let reader {
            cancelling = true
            transport.cancelAsync()
            if reader === Thread.current { return }
            while !closed { lock.wait() }
        } else {
            finishCloseLocked()
        }
    }

    private func finishCloseLocked() {
        closed = true
        try? com.resetAndEnableBulkEndpoint(enabled: false)
        for pin in enabledBiasPins { try? com.setGPIO(pin: pin, high: false) }
        if let tuner {
            try? com.withI2CGate {
                try? tuner.standby(using: com)
            }
        }
        try? com.sysWrite(0x3000, 0x20)
        transport.close()
    }

    private func withOpenLock<T>(_ body: () throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        guard isOpen else { throw RTLSDRError.closed }
        if needsRecovery { try recoverLocked() }
        return try body()
    }
}
