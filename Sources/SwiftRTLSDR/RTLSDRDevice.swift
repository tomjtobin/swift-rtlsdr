import Foundation

/// Native Swift RTL-SDR receiver backed by macOS IOKit (no `libusb`, no `librtlsdr`).
public final class RTLSDRDevice {
    private let lock = NSLock()
    private let transport: USBTransport
    private let com: RTL2832Protocol
    private var tuner: R82xxTuner!
    private var isOpen = true
    private var hasTunedFrequency = false

    public let info: RTLSDRDeviceInfo
    public private(set) var tunerKind: TunerKind = .r820t
    public private(set) var centerFrequencyHz: UInt64 = 100_000_000
    public private(set) var sampleRateHz: UInt32 = 2_048_000
    public private(set) var tunerBandwidthHz: UInt32 = 0 // 0 = automatic (tracks sample rate)
    public private(set) var ppmCorrection: Int = 0
    public private(set) var gainMode: GainMode = .automatic
    public private(set) var ditheringEnabled: Bool = true
    public private(set) var digitalAGCEnabled: Bool = false
    public private(set) var directSampling: DirectSamplingMode = .off
    public private(set) var biasTeeEnabled: Bool = false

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
        let transport = try IOKitUSBTransport(locationID: info.locationID)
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
        self.tunerKind = detected
        self.tuner = R82xxTuner(kind: detected, isBlogV4: info.isBlogV4)

        try com.withI2CGate {
            try tuner.initialize(using: com)
            try applyDemodPathLocked()
            try tuner.setGain(using: com, mode: .automatic)
        }
        try applySampleRateLocked(sampleRateHz)
        try applyIFLocked(ifHz: tuner.ifHz)
        try com.softResetDemod()
    }

    private func applyDemodPathLocked() throws {
        if directSampling != .off {
            tuner.standby(using: com)
            try com.demodWrite(page: 1, reg: 0xb1, value: 0x1a, width: 1)
            try com.demodWrite(page: 0, reg: 0x08, value: 0xcd, width: 1)
            try com.demodWrite(page: 1, reg: 0x15, value: 0x00, width: 1)
            try com.demodWrite(page: 0, reg: 0x06, value: directSampling == .iBranch ? 0x80 : 0x90, width: 1)
            try com.demodWrite(page: 0, reg: 0x19, value: digitalAGCEnabled ? 0x25 : 0x05, width: 1)
        } else {
            try com.demodWrite(page: 1, reg: 0xb1, value: 0x1a, width: 1)
            try com.demodWrite(page: 0, reg: 0x08, value: 0x4d, width: 1)
            try com.demodWrite(page: 1, reg: 0x15, value: 0x01, width: 1)
            try com.demodWrite(page: 0, reg: 0x06, value: 0x80, width: 1)
            try com.demodWrite(page: 0, reg: 0x19, value: digitalAGCEnabled ? 0x25 : 0x05, width: 1)
        }
    }

    private func applySampleRateLocked(_ hz: UInt32) throws {
        guard (225_001...300_000).contains(hz) || (900_001...3_200_000).contains(hz) else {
            throw RTLSDRError.invalidConfiguration("sample rate \(hz) Hz out of RTL2832U range (225001...300000 or 900001...3200000)")
        }
        let (ratio, actual) = RTL2832Protocol.sampleRateRatio(for: hz)
        try com.demodWrite(page: 1, reg: 0x9f, value: UInt16((ratio >> 16) & 0xffff), width: 2)
        try com.demodWrite(page: 1, reg: 0xa1, value: UInt16(ratio & 0xffff), width: 2)
        try com.softResetDemod()
        self.sampleRateHz = actual
        if tunerBandwidthHz == 0 && directSampling == .off {
            try applyTunerBandwidthLocked(actual)
        }
    }

    private func applyTunerBandwidthLocked(_ bwHz: UInt32) throws {
        let previousIF = tuner.ifHz
        let effectiveIF = try com.withI2CGate {
            let nextIF = try tuner.setBandwidth(using: com, bandwidthHz: bwHz)
            // Keep LO aligned with rfHz + ifHz if IF shifted after setCenterFrequency was already called.
            if nextIF != previousIF && hasTunedFrequency {
                let actual = try tuner.tune(using: com, rfHz: centerFrequencyHz)
                self.centerFrequencyHz = actual
            }
            return nextIF
        }
        try applyIFLocked(ifHz: effectiveIF)
    }

    private func applyIFLocked(ifHz: UInt64) throws {
        let word = RTL2832Protocol.ifFrequencyWord(ifHz: ifHz, crystalHz: tuner.crystalHz)
        try com.demodWrite(page: 1, reg: 0x19, value: UInt16((word >> 16) & 0x3f), width: 1)
        try com.demodWrite(page: 1, reg: 0x1a, value: UInt16((word >> 8) & 0xff), width: 1)
        try com.demodWrite(page: 1, reg: 0x1b, value: UInt16(word & 0xff), width: 1)
    }

    // MARK: - Public Tuning & Gain API

    public var supportedGainsTenthsDB: [Int] {
        R82xxTuner.standardGainsTenthsDB
    }

    @discardableResult
    public func setSampleRate(_ hz: UInt32) throws -> UInt32 {
        try withOpenLock {
            try applySampleRateLocked(hz)
            return sampleRateHz
        }
    }

    @discardableResult
    public func setCenterFrequency(_ hz: UInt64) throws -> UInt64 {
        try withOpenLock {
            if directSampling != .off && hz < RTL2832Protocol.nominalCrystalHz {
                try applyIFLocked(ifHz: hz)
                try com.softResetDemod()
                let quantized = (((hz << 22) / tuner.crystalHz) * tuner.crystalHz) >> 22
                self.centerFrequencyHz = quantized
                return quantized
            }
            let actual = try com.withI2CGate {
                try tuner.tune(using: com, rfHz: hz)
            }
            try applyIFLocked(ifHz: tuner.ifHz)
            self.centerFrequencyHz = actual
            self.hasTunedFrequency = true
            return actual
        }
    }

    /// Sets the tuner IF filter bandwidth in Hz, or `0` for automatic tracking of `sampleRateHz`.
    public func setTunerBandwidth(_ hz: UInt32) throws {
        try withOpenLock {
            self.tunerBandwidthHz = hz
            guard directSampling == .off else { return }
            let target = hz == 0 ? sampleRateHz : hz
            try applyTunerBandwidthLocked(target)
        }
    }

    public func setGainMode(_ mode: GainMode) throws {
        if case .stages(let lna, let mixer, let vga) = mode {
            guard lna <= 15 && mixer <= 15 && vga <= 15 else {
                throw RTLSDRError.invalidConfiguration("stage gain codes must be in 0...15 (got lna=\(lna), mixer=\(mixer), vga=\(vga))")
            }
        }
        try withOpenLock {
            try com.withI2CGate {
                try tuner.setGain(using: com, mode: mode)
            }
            self.gainMode = mode
        }
    }

    /// Sets individual R82xx manual gain stages (each `0...15`):
    /// - `lna`: RF low-noise amplifier (`R5[3:0]`, ~0–36 dB)
    /// - `mixer`: RF-to-IF mixer (`R7[3:0]`, ~0–18 dB)
    /// - `vga`: post-IF-filter variable-gain amplifier (`R12[3:0]`, default `8`, ~3.5 dB/step)
    public func setStageGains(lna: UInt8, mixer: UInt8, vga: UInt8) throws {
        try setGainMode(.stages(lna: lna, mixer: mixer, vga: vga))
    }

    /// Approximate total gain in tenths of dB for the active manual or per-stage setting (`0` in auto mode).
    public var currentGainTenthsDB: Int {
        switch gainMode {
        case .automatic:
            return 0
        case .manual(let tenthsDB):
            return tenthsDB
        case .stages(let lna, let mixer, let vga):
            return R82xxTuner.approximateTenthsDB(lna: lna, mixer: mixer, vga: vga)
        }
    }

    /// Enables or disables R82xx fractional-N PLL dithering (helps suppress spurs on narrowband signals).
    public func setDithering(_ enabled: Bool) throws {
        try withOpenLock {
            try com.withI2CGate {
                try tuner.setDithering(using: com, enabled: enabled)
            }
            self.ditheringEnabled = enabled
        }
    }

    public func setDigitalAGC(_ enabled: Bool) throws {
        try withOpenLock {
            try com.demodWrite(page: 0, reg: 0x19, value: enabled ? 0x25 : 0x05, width: 1)
            self.digitalAGCEnabled = enabled
        }
    }

    public func setPPMCorrection(_ ppm: Int) throws {
        guard (-488...488).contains(ppm) else {
            throw RTLSDRError.invalidConfiguration("PPM \(ppm) out of range (-488...488)")
        }
        try withOpenLock {
            let word = RTL2832Protocol.ppmCorrectionWord(ppm: ppm)
            try com.demodWrite(page: 1, reg: 0x3e, value: (word >> 8) & 0x3f, width: 1)
            try com.demodWrite(page: 1, reg: 0x3f, value: word & 0xff, width: 1)
            tuner.crystalHz = RTL2832Protocol.correctedCrystalHz(ppm: ppm)
            self.ppmCorrection = ppm
        }
    }

    public func setBiasTee(_ enabled: Bool) throws {
        try withOpenLock {
            try com.setGPIO(pin: 0, high: enabled)
            self.biasTeeEnabled = enabled
        }
    }

    public func setDirectSampling(_ mode: DirectSamplingMode) throws {
        try withOpenLock {
            let wasDirect = self.directSampling != .off
            self.directSampling = mode
            try com.withI2CGate {
                if wasDirect && mode == .off {
                    try tuner.initialize(using: com)
                }
                try applyDemodPathLocked()
            }
        }
    }

    public func resetBuffer() throws {
        try withOpenLock {
            try com.resetAndEnableBulkEndpoint(enabled: true)
            try? transport.clearBulkIn()
        }
    }

    // MARK: - Streaming I/O

    public func readSync(into buffer: UnsafeMutablePointer<UInt8>, length: Int, timeoutMs: UInt32 = 1000) throws -> Int {
        guard isOpen else { throw RTLSDRError.closed }
        return try transport.readBulkSync(into: buffer, length: length, timeoutMs: timeoutMs)
    }

    public func readSync(count: Int, timeoutMs: UInt32 = 1000) throws -> [UInt8] {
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
        guard isOpen else { throw RTLSDRError.closed }
        try transport.readBulkAsync(numBuffers: bufferCount, bufferLength: bufferLength, callback: handler)
    }

    /// Thread-safe cancellation of an active `readAsync` loop.
    public func cancelAsync() {
        transport.cancelAsync()
    }

    public func close() {
        lock.lock()
        guard isOpen else {
            lock.unlock()
            return
        }
        isOpen = false
        lock.unlock()

        transport.cancelAsync()
        try? com.resetAndEnableBulkEndpoint(enabled: false)
        try? com.setGPIO(pin: 0, high: false)
        if let tuner {
            try? com.withI2CGate {
                tuner.standby(using: com)
            }
        }
        try? com.sysWrite(0x3000, 0x20)
        transport.close()
    }

    private func withOpenLock<T>(_ body: () throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        guard isOpen else { throw RTLSDRError.closed }
        return try body()
    }
}
