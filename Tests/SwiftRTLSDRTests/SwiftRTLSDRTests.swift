import XCTest
@testable import SwiftRTLSDR
// Exercise Swift shim entry points here. The C and C++ clients test the public header.
@testable import CRTLSDRShim

private final class MockUSBTransport: USBTransport {
    struct ControlOut {
        let wValue: UInt16
        let wIndex: UInt16
        let data: [UInt8]
    }
    struct ControlIn {
        let wValue: UInt16
        let wIndex: UInt16
        let length: UInt16
    }

    var controlOuts: [ControlOut] = []
    var controlIns: [ControlIn] = []
    var sysRegisters: [UInt16: UInt8] = [:]
    var tunerAddress: UInt8 = 0x34
    var pllLocked = true
    var lnaGainReadback: UInt8 = 11
    var failedReg: UInt16?
    var closed = false
    var syncPayload: [UInt8] = Array(repeating: 0x80, count: 1024)
    var asyncCancelled = false
    var eeprom = [UInt8](repeating: 0, count: 256)
    var address = 0
    var writes = 0
    var onCancel: (() -> Void)?
    var onPrepare: (() -> Void)?
    func stream(_ numBuffers: UInt32, _ bufferLength: UInt32, ready: () -> Void,
                callback: @escaping (UnsafePointer<UInt8>, Int) -> Void) throws {
        onPrepare?()
        asyncCancelled = false
        ready()
        if !asyncCancelled {
            try readBulkAsync(numBuffers: numBuffers, bufferLength: bufferLength, callback: callback)
        }
    }

    func controlOut(wValue: UInt16, wIndex: UInt16, data: [UInt8], timeoutMs: UInt32) throws {
        if wValue == failedReg { throw RTLSDRError.timeout }
        if wIndex == 0x610, wValue == 0xa0 {
            address = Int(data[0])
            if data.count == 2 {
                eeprom[address] = data[1]
                writes += 1
            }
        }
        controlOuts.append(ControlOut(wValue: wValue, wIndex: wIndex, data: data))
        if (wIndex & 0xff00) == 0x200, let byte = data.first {
            sysRegisters[wValue] = byte
        }
    }

    func controlIn(wValue: UInt16, wIndex: UInt16, length: UInt16, timeoutMs: UInt32) throws -> [UInt8] {
        controlIns.append(ControlIn(wValue: wValue, wIndex: wIndex, length: length))
        // Demod sync readback
        if wValue == 0x0120 && wIndex == 0x0a {
            return [0x00]
        }
        // SYS register read
        if wIndex == 0x200 {
            return [sysRegisters[wValue] ?? 0x00]
        }
        // I2C read
        if wIndex == 0x600 {
            if wValue == 0xa0 { return [eeprom[address]] }
            let addr = UInt8(wValue & 0xff)
            if addr != tunerAddress {
                throw RTLSDRError.pipeStalled
            }
            if length == 1 {
                return [0x69] // R82xx chip ID
            }
            if length == 3 {
                let lockByte: UInt8 = pllLocked ? R82xxTuner.reverseBits(0x40) : 0x00
                return [0x00, 0x00, lockByte]
            }
            if length == 4 {
                let lockByte: UInt8 = pllLocked ? R82xxTuner.reverseBits(0x40) : 0x00
                let lnaByte = R82xxTuner.reverseBits(0xf0 | (lnaGainReadback & 0x0f))
                return [0x69, 0x00, lockByte, lnaByte]
            }
            if length == 5 {
                // Fine power = 2, cal code = 7 (bit-reversed as R82xx reads MSB-first)
                let reg4 = R82xxTuner.reverseBits((2 << 4) | 7)
                return [0x69, 0x00, R82xxTuner.reverseBits(0x40), 0x00, reg4]
            }
            return Array(repeating: 0, count: Int(length))
        }
        return Array(repeating: 0, count: Int(length))
    }

    func clearBulkIn() throws {}

    func readBulkSync(into buffer: UnsafeMutablePointer<UInt8>, length: Int, timeoutMs: UInt32) throws -> Int {
        let n = min(length, syncPayload.count)
        for i in 0..<n { buffer[i] = syncPayload[i] }
        return n
    }

    func readBulkAsync(
        numBuffers: UInt32,
        bufferLength: UInt32,
        callback: @escaping (UnsafePointer<UInt8>, Int) -> Void
    ) throws {
        asyncCancelled = false
        syncPayload.withUnsafeBufferPointer { ptr in
            if let base = ptr.baseAddress {
                callback(base, syncPayload.count)
            }
        }
    }

    func cancelAsync() {
        asyncCancelled = true
        onCancel?()
    }

    func close() {
        closed = true
    }
}

final class SwiftRTLSDRTests: XCTestCase {
    func testSampleRateAndPPMMath() {
        for rate: UInt32 in [288_000, 1_024_000, 1_200_000, 2_000_000, 2_048_000, 2_400_000, 3_200_000] {
            let (ratio, actual) = RTL2832Protocol.sampleRateRatio(for: rate)
            XCTAssertEqual(ratio & 3, 0)
            XCTAssertGreaterThanOrEqual(actual, rate)
            XCTAssertLessThan(actual - rate, 2)
        }
        // Standard 28.8 MHz / 2.048 MS/s divider == 0x03840000
        XCTAssertEqual(RTL2832Protocol.sampleRateRatio(for: 2_048_000).ratio, 0x0384_0000)
        // Low-rate 288 kS/s (AIS / APRS): hardware mirrors bit 27 -> bit 28, so reg 0x9f gets 0x0900 (not 0x1900)
        let low = RTL2832Protocol.sampleRateRatio(for: 288_000)
        XCTAssertEqual(low.ratio, 0x0900_0000)
        XCTAssertEqual(low.actualHz, 288_000)

        for ppm in [-488, -50, -1, 0, 1, 50, 488] {
            let word = RTL2832Protocol.ppmCorrectionWord(ppm: ppm)
            let signed = Int16(bitPattern: word << 2) >> 2
            XCTAssertLessThan(abs(Int64(signed) * 1_000_000 + Int64(ppm) * (1 << 24)), 1_000_000)
        }
    }

    func testPLLQuantizationAcrossFullRFRange() throws {
        for crystal: UInt64 in [28_785_946, 28_800_000, 28_814_054] {
            var hz: UInt64 = 32_370_000
            while hz <= 1_769_570_000 {
                let plan = try R82xxTuner.computePLL(loHz: hz, crystalHz: crystal, fine: 2, powerRef: 2)
                XCTAssertLessThanOrEqual(plan.actualHz, hz)
                XCTAssertLessThan(hz - plan.actualHz, 500)
                XCTAssertLessThanOrEqual(plan.divider, 6)
                hz += 2_000_000
            }
        }
        // Regression: 1090 MHz (div == 0) with fine == 3 (> powerRef == 2) must clamp to divider 0, not throw
        let adsbPlan = try R82xxTuner.computePLL(loHz: 1_093_570_000, crystalHz: 28_800_000, fine: 3, powerRef: 2)
        XCTAssertEqual(adsbPlan.divider, 0)
        XCTAssertLessThan(abs(Int64(adsbPlan.actualHz) - 1_093_570_000), 500)
    }

    func testDynamicIFBandwidthSelection() throws {
        for kind: TunerKind in [.r820t, .r828d] {
            let mock = MockUSBTransport()
            let tuner = R82xxTuner(kind: kind, isBlogV4: false)
            mock.tunerAddress = tuner.i2cAddress
            try tuner.initialize(using: RTL2832Protocol(transport: mock))
            XCTAssertEqual(tuner.filCalCode, 7)
            for rate: UInt32 in [288_000, 599_999] {
                XCTAssertEqual(tuner.bandwidthConfig(for: rate), .init(reg0a: 15, reg0b: 0x8f, ifHz: 2_300_000))
            }
            for rate: UInt32 in [600_000, 900_001, 1_200_000, 1_399_999, 1_500_001, 1_749_999] {
                XCTAssertEqual(tuner.bandwidthConfig(for: rate), .init(reg0a: 0x17, reg0b: 0x6b, ifHz: 3_570_000))
            }
            for rate: UInt32 in [1_750_000, 2_000_000, 2_048_000, 2_083_334, 2_199_999] {
                XCTAssertEqual(tuner.bandwidthConfig(for: rate), .init(reg0a: 0x14, reg0b: 15, ifHz: 3_570_000))
            }
            for rate: UInt32 in [2_200_000, 2_400_000, 3_200_000] {
                XCTAssertEqual(tuner.bandwidthConfig(for: rate), .init(reg0a: 0x10, reg0b: 15, ifHz: 3_570_000))
            }
        }
    }

    func testGainStepsLNAFirstAndMonotonic() {
        var prevLNA: UInt8 = 0
        var prevMix: UInt8 = 0
        for g in 0...540 {
            let (lna, mixer) = R82xxTuner.gainSteps(tenthsDB: g)
            XCTAssertLessThanOrEqual(lna, 15)
            XCTAssertLessThanOrEqual(mixer, 15)
            XCTAssertGreaterThanOrEqual(lna, prevLNA)
            XCTAssertGreaterThanOrEqual(mixer, prevMix)
            // Mixer must stay 0 until LNA reaches max (15) for lowest noise figure
            if mixer > 0 { XCTAssertEqual(lna, 15) }
            prevLNA = lna
            prevMix = mixer
        }
        // A manual gain target (~40.2 dB, e.g. AIS) maximizes LNA before raising mixer
        let aisGain = R82xxTuner.gainSteps(tenthsDB: 402)
        XCTAssertEqual(aisGain.lna, 15)
        XCTAssertLessThanOrEqual(aisGain.mixer, 4)
        XCTAssertEqual(R82xxTuner.gainSteps(tenthsDB: 0).lna, 0)
        XCTAssertEqual(R82xxTuner.gainSteps(tenthsDB: 0).mixer, 0)
        XCTAssertEqual(R82xxTuner.gainSteps(tenthsDB: 540).lna, 15)
        XCTAssertEqual(R82xxTuner.gainSteps(tenthsDB: 540).mixer, 15)
    }

    func testNativeGainEstimates() throws {
        let dev = try device(MockUSBTransport())
        defer { dev.close() }
        let steps = dev.supportedGainsTenthsDB
        XCTAssertEqual(steps, Set(steps).sorted())
        XCTAssertEqual(steps.first, 0)
        XCTAssertEqual(steps.last, 540)
        XCTAssertFalse(steps.contains(496))
        for gain in steps {
            let codes = R82xxTuner.gainSteps(tenthsDB: gain)
            XCTAssertEqual(R82xxTuner.approximateTenthsDB(lna: codes.lna, mixer: codes.mixer, vga: 8), gain)
        }
        XCTAssertEqual(R82xxTuner.gainSteps(tenthsDB: 496).mixer, 9)
    }

    func testCompatibilityGainAPI() throws {
        let dev = try device(MockUSBTransport())
        let handle = registerDevice(dev)
        defer { XCTAssertEqual(rtlsdr_close(handle), 0) }
        XCTAssertEqual(rtlsdr_get_tuner_gains(handle, nil), 29)
        var gains = [Int32](repeating: -1, count: 30)
        XCTAssertEqual(rtlsdr_get_tuner_gains(handle, &gains), 29)
        XCTAssertEqual(gains.removeLast(), -1)
        XCTAssertEqual(gains, [0, 9, 14, 27, 37, 77, 87, 125, 144, 157, 166, 197, 207, 229,
                               254, 280, 297, 328, 338, 364, 372, 386, 402, 421, 434, 439, 445, 480, 496])
        XCTAssertEqual(rtlsdr_set_tuner_gain(handle, 496), 0)
        XCTAssertEqual(rtlsdr_get_tuner_gain(handle), 0)
        XCTAssertEqual(rtlsdr_set_tuner_gain_mode(handle, 1), 0)
        XCTAssertEqual(dev.gainMode, .manual(tenthsDB: 540))
        XCTAssertEqual(rtlsdr_get_tuner_gain(handle), 496)
        for gain in gains {
            XCTAssertEqual(rtlsdr_set_tuner_gain(handle, gain), 0)
            XCTAssertEqual(rtlsdr_get_tuner_gain(handle), gain)
        }
        XCTAssertEqual(rtlsdr_set_tuner_stage_gains(handle, 15, 15, 8), 0)
        XCTAssertEqual(rtlsdr_get_tuner_gain(handle), 540)
        XCTAssertEqual(rtlsdr_set_tuner_gain_mode(handle, 0), 0)
        XCTAssertEqual(rtlsdr_get_tuner_gain(handle), 0)
    }

    func testFullInitTuneGainAndCloseSequence() throws {
        let mock = MockUSBTransport()
        let info = RTLSDRDeviceInfo(
            index: 0,
            locationID: 0x0014_4200,
            vendorID: 0x0bda,
            productID: 0x2838,
            manufacturer: "Nooelec",
            product: "NESDR SMArt v5",
            serial: "00000001"
        )
        let dev = try RTLSDRDevice(info: info, transport: mock)
        XCTAssertEqual(dev.tunerKind, .r820t)

        // Verify clock power-up preceded demod init and I2C gate closed after init
        let clockIdx = mock.controlOuts.firstIndex { $0.wValue == 0x3000 && $0.data == [0xe8] }
        let demodIdx = mock.controlOuts.firstIndex { $0.wIndex < 0x20 }
        XCTAssertNotNil(clockIdx)
        XCTAssertNotNil(demodIdx)
        XCTAssertLessThan(clockIdx!, demodIdx!)

        let tuned = try dev.setCenterFrequency(1_090_000_000)
        XCTAssertLessThan(abs(Int64(tuned) - 1_090_000_000), 1000)

        let rate = try dev.setSampleRate(2_000_000)
        XCTAssertEqual(rate, 2_000_000)

        try dev.setGainMode(.manual(tenthsDB: 496))
        try dev.setDigitalAGC(true)
        try dev.setPPMCorrection(-2)
        try dev.resetBuffer()

        let samples = try dev.readSync(count: 512)
        XCTAssertEqual(samples.count, 512)

        var asyncBytes = 0
        try dev.readAsync(bufferCount: 4, bufferLength: 512) { _, len in
            asyncBytes += len
            dev.cancelAsync()
        }
        XCTAssertEqual(asyncBytes, 1024)
        XCTAssertTrue(mock.asyncCancelled)

        dev.close()
        XCTAssertTrue(mock.closed)
        XCTAssertThrowsError(try dev.setCenterFrequency(100_000_000))
    }

    func testBlogV4R828DUpconverterAndNotchPaths() throws {
        let mock = MockUSBTransport()
        mock.tunerAddress = 0x74
        let info = RTLSDRDeviceInfo(
            index: 0,
            locationID: 1,
            vendorID: 0x0bda,
            productID: 0x2838,
            manufacturer: "RTLSDRBlog",
            product: "Blog V4"
        )
        let dev = try RTLSDRDevice(info: info, transport: mock)
        XCTAssertEqual(dev.tunerKind, .r828d)
        XCTAssertThrowsError(try dev.setIFProfile(.medium))

        // HF frequency uses 28.8 MHz upconverter on Blog V4
        let hf = try dev.setCenterFrequency(14_074_000)
        XCTAssertLessThan(abs(Int64(hf) - 14_074_000), 1000)

        // VHF FM band
        let fm = try dev.setCenterFrequency(88_500_000)
        XCTAssertLessThan(abs(Int64(fm) - 88_500_000), 1000)
        dev.close()
    }

    func testPLLUnlockPropagatesError() throws {
        let mock = MockUSBTransport()
        let info = RTLSDRDeviceInfo(index: 0, locationID: 1, vendorID: 0x0bda, productID: 0x2838)
        let dev = try RTLSDRDevice(info: info, transport: mock)
        mock.pllLocked = false
        XCTAssertThrowsError(try dev.setCenterFrequency(100_000_000)) { error in
            XCTAssertEqual(error as? RTLSDRError, .pllUnlocked)
        }
        dev.close()
    }

    func testShimRejectsNullHandles() {
        // Ensure C ABI handles null handles safely
        XCTAssertEqual(rtlsdr_close(nil), -1)
        XCTAssertEqual(rtlsdr_get_usb_strings(nil, nil, nil, nil), -1)
        XCTAssertEqual(rtlsdr_set_center_freq(nil, 100_000_000), -1)
        XCTAssertEqual(rtlsdr_get_center_freq(nil), 0)
        XCTAssertEqual(rtlsdr_get_sample_rate(nil), 0)
        XCTAssertEqual(rtlsdr_get_tuner_gains(nil, nil), -1)
        XCTAssertEqual(rtlsdr_get_tuner_gain(nil), 0)
        XCTAssertEqual(rtlsdr_set_offset_tuning(nil, 1), -1)
        XCTAssertEqual(rtlsdr_get_offset_tuning(nil), -1)
        XCTAssertEqual(rtlsdr_set_tuner_bandwidth(nil, 2_000_000), -1)
        XCTAssertEqual(rtlsdr_set_tuner_stage_gains(nil, 10, 8, 10), -1)
        XCTAssertEqual(rtlsdr_set_dithering(nil, 1), -1)
    }

    func testThreeStageGainsAndDithering() throws {
        let mock = MockUSBTransport()
        let info = RTLSDRDeviceInfo(index: 0, locationID: 1, vendorID: 0x0bda, productID: 0x2838)
        let dev = try RTLSDRDevice(info: info, transport: mock)
        defer { dev.close() }

        // Out-of-range stage codes must throw
        XCTAssertThrowsError(try dev.setStageGains(lna: 16, mixer: 8, vga: 8))
        XCTAssertThrowsError(try dev.setStageGains(lna: 8, mixer: 16, vga: 8))
        XCTAssertThrowsError(try dev.setStageGains(lna: 8, mixer: 8, vga: 16))

        mock.controlOuts.removeAll()
        try dev.setStageGains(lna: 12, mixer: 5, vga: 11)
        XCTAssertEqual(dev.gainMode, .stages(lna: 12, mixer: 5, vga: 11))
        XCTAssertGreaterThan(dev.currentGainTenthsDB, 400)

        let i2cWrites = mock.controlOuts.filter { $0.wIndex == 0x610 && $0.data.count == 2 }
        let lastReg: (UInt8) -> UInt8? = { reg in
            i2cWrites.last(where: { $0.data[0] == reg })?.data[1]
        }
        // R5: bit 4 = 1 (manual LNA) | code 12
        XCTAssertEqual(lastReg(0x05)! & 0x1f, 0x10 | 12)
        // R7: bit 4 = 0 (manual mixer) | code 5
        XCTAssertEqual(lastReg(0x07)! & 0x1f, 5)
        // R12: bits 7 & 4 = 0 (manual VGA) | code 11
        XCTAssertEqual(lastReg(0x0c)! & 0x9f, 11)

        // Disable dithering -> R18 (0x12) bit 4 = 1 (active-low)
        mock.controlOuts.removeAll()
        try dev.setDithering(false)
        XCTAssertFalse(dev.ditheringEnabled)
        let r12Disabled = mock.controlOuts.last(where: { $0.wIndex == 0x610 && $0.data.first == 0x12 })?.data[1]
        XCTAssertNotNil(r12Disabled)
        XCTAssertEqual(r12Disabled! & 0x10, 0x10)

        // Retuning must preserve bit 4 = 1 (dithering disabled)
        _ = try dev.setCenterFrequency(144_390_000)
        let r12AfterTune = mock.controlOuts.last(where: { $0.wIndex == 0x610 && $0.data.first == 0x12 })?.data[1]
        XCTAssertEqual(r12AfterTune! & 0x10, 0x10)

        // Re-enable dithering -> R18 (0x12) bit 4 = 0
        mock.controlOuts.removeAll()
        try dev.setDithering(true)
        XCTAssertTrue(dev.ditheringEnabled)
        let r12Enabled = mock.controlOuts.last(where: { $0.wIndex == 0x610 && $0.data.first == 0x12 })?.data[1]
        XCTAssertEqual(r12Enabled! & 0x10, 0x00)
    }
}

extension SwiftRTLSDRTests {
    private func device(_ mock: MockUSBTransport) throws -> RTLSDRDevice {
        let info = RTLSDRDeviceInfo(index: 0, locationID: 1, vendorID: 0x0bda, productID: 0x2838)
        return try RTLSDRDevice(info: info, transport: mock)
    }

    func testCallbackCloseDefersReleaseAndRejectsNestedReads() throws {
        let mock = MockUSBTransport()
        let dev = try device(mock)
        try dev.readAsync { _, _ in
            do {
                _ = try dev.readSync(count: 512)
                XCTFail("concurrent sync read accepted")
            } catch { XCTAssertEqual(error as? RTLSDRError, .accessDenied) }
            dev.close()
            XCTAssertTrue(mock.asyncCancelled)
            XCTAssertFalse(mock.closed)
        }
        XCTAssertTrue(mock.closed)
        dev.close()
        XCTAssertThrowsError(try dev.readSync(count: 512))
    }

    func testCancelDuringSetup() throws {
        let mock = MockUSBTransport()
        let dev = try device(mock)
        mock.onPrepare = { [weak dev] in dev?.cancelAsync() }
        try dev.readAsync { _, _ in XCTFail("lost cancellation") }
        XCTAssertTrue(mock.asyncCancelled)
        mock.onPrepare = nil
        var calls = 0
        try dev.readAsync { _, _ in calls += 1 }
        XCTAssertEqual(calls, 1)
    }

    func testExternalCloseWaitsForCallback() throws {
        let mock = MockUSBTransport()
        let dev = try device(mock)
        let cancelled = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        mock.onCancel = { cancelled.signal() }
        try dev.readAsync { _, _ in
            DispatchQueue.global().async {
                dev.close()
                done.signal()
            }
            XCTAssertEqual(cancelled.wait(timeout: .now() + 2), .success)
            XCTAssertEqual(done.wait(timeout: .now()), .timedOut)
            XCTAssertFalse(mock.closed)
        }
        XCTAssertEqual(done.wait(timeout: .now() + 2), .success)
        XCTAssertTrue(mock.closed)
    }

    func testR828DClocksAndImmediateRetune() throws {
        let mock = MockUSBTransport()
        mock.tunerAddress = 0x74
        let dev = try device(mock)
        XCTAssertEqual(dev.crystalFrequencies.rtl, 28_800_000)
        XCTAssertEqual(dev.crystalFrequencies.tuner, 16_000_000)
        let tuned = try dev.setCenterFrequency(1_090_000_000)
        mock.controlIns.removeAll()
        try dev.setPPMCorrection(10)
        XCTAssertTrue(mock.controlIns.contains { $0.wValue == 0x74 && $0.length == 3 })
        XCTAssertEqual(dev.crystalFrequencies.tuner, 16_000_160)
        XCTAssertEqual(dev.crystalFrequencies.rtl, 28_800_288)
        try dev.setPPMCorrection(0)
        XCTAssertEqual(dev.centerFrequencyHz, tuned)
        try dev.setCrystalFrequencies(rtl: 0, tunerHz: 0)
        XCTAssertEqual(dev.crystalFrequencies.tuner, 28_800_000)
        XCTAssertThrowsError(try dev.setCrystalFrequencies(rtl: 1, tunerHz: 0))
    }

    func testDirectSamplingRestoresConfiguration() throws {
        let mock = MockUSBTransport()
        let dev = try device(mock)
        try dev.setTunerBandwidth(288_000)
        let previous = try dev.setCenterFrequency(144_390_000)
        try dev.setDirectSampling(.iBranch)
        try dev.setCenterFrequency(7_100_000)
        XCTAssertThrowsError(try dev.setCenterFrequency(100_000_000))
        try dev.setStageGains(lna: 7, mixer: 4, vga: 9)
        try dev.setDithering(false)
        mock.controlOuts.removeAll()
        try dev.setDirectSampling(.off)
        XCTAssertEqual(dev.centerFrequencyHz, previous)
        XCTAssertEqual(dev.tunerBandwidthHz, 288_000)
        let writes = mock.controlOuts.filter { $0.wValue == 0x34 && $0.data.count == 2 }
        func register(_ reg: UInt8) -> UInt8 { writes.last { $0.data[0] == reg }?.data[1] ?? 0 }
        XCTAssertEqual(register(5) & 15, 7)
        XCTAssertEqual(register(7) & 15, 4)
        XCTAssertEqual(register(12) & 15, 9)
        XCTAssertEqual(register(0x12) & 16, 16)
        XCTAssertThrowsError(try dev.setCenterFrequency(.max))
        XCTAssertThrowsError(try dev.readSync(count: -1))
    }

    func testEEPROMBoundsVerificationAndWear() throws {
        let mock = MockUSBTransport()
        let dev = try device(mock)
        XCTAssertThrowsError(try dev.writeEEPROM(offset: 255, bytes: [1, 2]))
        XCTAssertThrowsError(try dev.readEEPROM(offset: 255, count: 2))
        try dev.writeEEPROM(offset: 254, bytes: [0, 42])
        try dev.writeEEPROM(offset: 254, bytes: [0, 42])
        XCTAssertEqual(try dev.readEEPROM(offset: 254, count: 2), [0, 42])
        XCTAssertEqual(mock.writes, 1)
    }

    func testCounterOverridesAGC() throws {
        let mock = MockUSBTransport()
        let dev = try device(mock)
        try dev.setTestMode(true)
        try dev.setDigitalAGC(true)
        XCTAssertEqual(mock.controlOuts.last?.data, [3])
        try dev.setTestMode(false)
        XCTAssertEqual(mock.controlOuts.last?.data, [0x25])
        XCTAssertThrowsError(try dev.setBiasTee(true, gpio: 8))
    }
}

extension SwiftRTLSDRTests {
    func testFailedBandwidthRetuneRequiresPLLLockOnRetry() throws {
        let mock = MockUSBTransport()
        let dev = try device(mock)
        let rf = try dev.setCenterFrequency(144_390_000)
        mock.pllLocked = false
        XCTAssertThrowsError(try dev.setSampleRate(288_000))
        XCTAssertEqual(dev.sampleRateHz, 2_048_000)
        XCTAssertEqual(dev.centerFrequencyHz, rf)
        XCTAssertThrowsError(try dev.readSync(count: 512))
        mock.controlIns.removeAll()
        mock.pllLocked = true
        XCTAssertEqual(try dev.setSampleRate(288_000), 288_000)
        XCTAssertTrue(mock.controlIns.contains { $0.wValue == 0x34 && $0.length == 3 })
        XCTAssertLessThan(abs(Int(dev.centerFrequencyHz) - 144_390_000), 1000)
    }

    func testFailedDirectModeRestoresTunerEvenForSameMode() throws {
        let mock = MockUSBTransport()
        let dev = try device(mock)
        let rf = try dev.setCenterFrequency(100_000_000)
        mock.failedReg = 0x1920
        XCTAssertThrowsError(try dev.setDirectSampling(.iBranch))
        XCTAssertEqual(dev.directSampling, .off)
        mock.failedReg = nil
        mock.controlOuts.removeAll()
        try dev.setDirectSampling(.off)
        XCTAssertTrue(mock.controlOuts.contains { $0.wValue == 0x0820 && $0.data == [0x4d] })
        XCTAssertEqual(dev.centerFrequencyHz, rf)
    }

    func testRejectUnrepresentableRatioBeforeWriting() throws {
        let mock = MockUSBTransport()
        let dev = try device(mock)
        try dev.setCrystalFrequencies(rtl: 28_801_000, tunerHz: 28_800_000)
        mock.controlOuts.removeAll()
        XCTAssertThrowsError(try dev.setSampleRate(225_001))
        XCTAssertEqual(dev.sampleRateHz, 2_048_000, accuracy: 9)
        XCTAssertTrue(mock.controlOuts.isEmpty)
        try dev.setCrystalFrequencies(rtl: 28_800_000, tunerHz: 0)
        XCTAssertEqual(try dev.setSampleRate(225_001), 225_001)
        XCTAssertThrowsError(try dev.setCrystalFrequencies(rtl: 28_801_000, tunerHz: 0))
        XCTAssertEqual(dev.crystalFrequencies.rtl, 28_800_000)
    }

    func testRejectOutOfRangeLOWithoutChangingHardware() throws {
        let mock = MockUSBTransport()
        let dev = try device(mock)
        try dev.setSampleRate(288_000)
        let rf = try dev.setCenterFrequency(1_767_000_000)
        mock.controlOuts.removeAll()
        XCTAssertThrowsError(try dev.setCenterFrequency(1_770_000_000))
        XCTAssertThrowsError(try dev.setCenterFrequency(.max))
        XCTAssertThrowsError(try dev.setSampleRate(2_048_000))
        XCTAssertEqual(dev.centerFrequencyHz, rf)
        XCTAssertTrue(mock.controlOuts.isEmpty)
    }

    func testCloseOnlyDisablesOwnedBiasPins() throws {
        let mock = MockUSBTransport()
        let dev = try device(mock)
        dev.close()
        XCTAssertNil(mock.sysRegisters[0x3003])
        let second = MockUSBTransport()
        second.sysRegisters[0x3001] = 1
        let other = try device(second)
        try other.setBiasTee(true, gpio: 3)
        XCTAssertEqual(second.sysRegisters[0x3001], 9)
        other.close()
        XCTAssertEqual(second.sysRegisters[0x3001], 1)
        XCTAssertEqual(second.sysRegisters[0x3003], 8)
    }
}

extension SwiftRTLSDRTests {
    func testCShimRejectsRateOverflowAndRecoversAfterClockFailure() throws {
        let mock = MockUSBTransport()
        let dev = try device(mock)
        let handle = registerDevice(dev)
        defer { XCTAssertEqual(rtlsdr_close(handle), 0) }
        XCTAssertEqual(setClocks(handle, 28_801_000, 28_800_000), 0)
        let before = rtlsdr_get_sample_rate(handle)
        XCTAssertNotEqual(rtlsdr_set_sample_rate(handle, 225_001), 0)
        XCTAssertEqual(rtlsdr_get_sample_rate(handle), before)
        XCTAssertEqual(rtlsdr_set_center_freq(handle, 100_000_000), 0)
        mock.pllLocked = false
        XCTAssertNotEqual(setClocks(handle, 28_800_000, 28_799_000), 0)
        XCTAssertEqual(dev.crystalFrequencies.rtl, 28_801_000)
        XCTAssertEqual(dev.crystalFrequencies.tuner, 28_800_000)
        mock.pllLocked = true
        XCTAssertEqual(setClocks(handle, 28_800_000, 28_799_000), 0)
        XCTAssertEqual(rtlsdr_set_sample_rate(handle, 225_001), 0)
    }

    func testPartialReconfigurationCancelsReaderButInvalidArgumentDoesNot() throws {
        let mock = MockUSBTransport()
        let dev = try device(mock)
        try dev.readAsync { _, _ in
            do {
                _ = try dev.setCenterFrequency(.max)
                XCTFail("invalid frequency accepted")
            } catch { XCTAssertFalse(mock.asyncCancelled) }
            mock.failedReg = 0x1920
            do {
                try dev.setDirectSampling(.iBranch)
                XCTFail("injected failure ignored")
            } catch { XCTAssertTrue(mock.asyncCancelled) }
        }
        mock.failedReg = nil
        try dev.resetBuffer()
        XCTAssertEqual(dev.directSampling, .off)
    }
}

extension SwiftRTLSDRTests {
    func testMediumBandwidthProfileScope() {
        let tuner = R82xxTuner(kind: .r820t, isBlogV4: false)
        let hd = tuner.bandwidthConfig(for: 1_488_375)
        XCTAssertEqual(hd, .init(reg0a: 0x0b, reg0b: 0x8a, ifHz: 2_000_000))
        for rate: UInt32 in [1_400_000, 1_488_374, 1_488_376, 1_500_000] {
            XCTAssertEqual(tuner.bandwidthConfig(for: rate), hd)
        }
        for blog in [true, false] {
            let other = R82xxTuner(kind: .r828d, isBlogV4: blog)
            XCTAssertEqual(other.bandwidthConfig(for: 1_488_375).ifHz, RTL2832Protocol.defaultIFHz)
        }
    }

    func testHardwareProfilesAndStageReadback() throws {
        let dev = try device(MockUSBTransport())
        let handle = registerDevice(dev)
        defer { _ = rtlsdr_close(handle) }
        try dev.setSampleRate(1_488_375)
        try dev.setCenterFrequency(90_300_000)
        XCTAssertEqual(dev.ifProfile, .automatic)
        XCTAssertNil(dev.stageGains)
        for profile: IFProfile in [.low,.medium,.narrow,.wide] {
            XCTAssertEqual(setIFProfile(handle,profile.rawValue),0)
            XCTAssertEqual(getIF(handle),profile.rawValue)
            XCTAssertLessThan(abs(Int(dev.centerFrequencyHz) - 90_300_000),500)
        }
        XCTAssertEqual(setIFProfile(handle,777),-1)
        XCTAssertEqual(dev.ifProfile,.wide)
        try dev.setDirectSampling(.iBranch)
        XCTAssertEqual(getIF(handle),0)
        try dev.setDirectSampling(.off)
        XCTAssertEqual(getIF(handle),3_570_000)
        try dev.setTunerBandwidth(0)
        XCTAssertEqual(dev.ifProfile,.automatic)
        XCTAssertEqual(getIF(handle),2_000_000)
        var l: Int32 = 0, m: Int32 = 0, v: Int32 = 0
        XCTAssertEqual(rtlsdr_set_tuner_stage_gains(handle,11,4,9),0)
        XCTAssertEqual(getStages(handle,&l,&m,&v),0)
        XCTAssertEqual([l,m,v],[11,4,9])
        try dev.setGainMode(.automatic)
        XCTAssertEqual(getStages(handle,&l,&m,&v),-1)
    }

    func testSignalMeasurement() {
        let bytes: [UInt8] = [0,255,127,128]
        var rms = 0.0
        var rails: UInt32 = 0
        XCTAssertEqual(measureIQ(bytes,4,&rms,&rails),255)
        XCTAssertEqual(rails,2)
        XCTAssertEqual(rms,sqrt(8128.25),accuracy:0.0001)
        XCTAssertEqual(measureIQ(bytes,3,nil,nil),-1)
        XCTAssertEqual(measureIQ(nil,0,nil,nil),-1)
    }

    func testExplicitBandwidthAndDirectModeOverrideAutomaticIF() throws {
        let mock = MockUSBTransport()
        let dev = try device(mock)
        try dev.setCenterFrequency(162_175_000)
        try dev.setSampleRate(1_450_000)
        XCTAssertEqual(dev.intermediateFrequencyHz, 2_000_000)
        mock.controlIns.removeAll()
        try dev.setSampleRate(1_488_375)
        XCTAssertFalse(mock.controlIns.contains { $0.wValue == 0x34 && $0.length == 3 })
        try dev.setTunerBandwidth(1_450_000)
        try dev.setSampleRate(2_400_000)
        XCTAssertEqual(dev.intermediateFrequencyHz, 2_000_000)
        try dev.setDirectSampling(.qBranch)
        XCTAssertEqual(dev.intermediateFrequencyHz, 0)
        try dev.setDirectSampling(.off)
        XCTAssertEqual(dev.intermediateFrequencyHz, 2_000_000)
        try dev.setTunerBandwidth(0)
        XCTAssertEqual(dev.intermediateFrequencyHz, 3_570_000)
        XCTAssertLessThan(abs(Int(dev.centerFrequencyHz) - 162_175_000), 500)
    }

    func testNRSC5RetunesLOAndDemodulatorTogether() throws {
        let mock = MockUSBTransport()
        let dev = try device(mock)
        let handle = registerDevice(dev)
        defer { XCTAssertEqual(rtlsdr_close(handle), 0) }
        XCTAssertEqual(rtlsdr_set_center_freq(handle, 96_500_000), 0)
        func checkIF(_ hz: UInt64) {
            let word = RTL2832Protocol.ifFrequencyWord(ifHz: hz, crystalHz: 28_800_000)
            let writes = mock.controlOuts.filter { $0.wIndex == 0x11 && [0x1920, 0x1a20, 0x1b20].contains($0.wValue) }
            XCTAssertEqual(writes.suffix(3).flatMap { $0.data }, [UInt8(word >> 16), UInt8(truncatingIfNeeded: word >> 8), UInt8(truncatingIfNeeded: word)])
            XCTAssertTrue(mock.controlIns.contains { $0.wValue == 0x34 && $0.length == 3 })
            XCTAssertLessThan(abs(Int(dev.centerFrequencyHz) - 96_500_000), 500)
            mock.controlIns.removeAll()
            mock.controlOuts.removeAll()
        }
        mock.controlIns.removeAll()
        mock.controlOuts.removeAll()
        XCTAssertEqual(rtlsdr_set_sample_rate(handle, 1_488_375), 0)
        let regs = mock.controlOuts.filter { $0.wValue == 0x34 && $0.data.count == 2 }
        XCTAssertEqual(regs.last { $0.data[0] == 10 }.map { $0.data[1] & 0x1f }, 0x0b)
        XCTAssertEqual(regs.last { $0.data[0] == 11 }.map { $0.data[1] & 0xef }, 0x8a)
        checkIF(2_000_000)
        XCTAssertEqual(rtlsdr_set_tuner_bandwidth(handle, 2_400_000), 0)
        checkIF(3_570_000)
        XCTAssertEqual(rtlsdr_set_tuner_bandwidth(handle, 0), 0)
        checkIF(2_000_000)
        XCTAssertEqual(rtlsdr_set_sample_rate(handle, 288_000), 0)
        checkIF(2_300_000)
    }

    func testHybridAGCAndLiveLNAReadback() throws {
        let mock = MockUSBTransport()
        mock.lnaGainReadback = 9
        let dev = try device(mock)
        let handle = registerDevice(dev)
        defer { XCTAssertEqual(rtlsdr_close(handle), 0) }

        mock.controlOuts.removeAll()
        XCTAssertEqual(setHybridGain(handle, -1, 8, 8, 0x31, 0x53), 0)
        XCTAssertEqual(dev.gainMode, .hybrid(lna: nil, mixer: 8, vga: 8, lnaThreshold: 0x31, mixerThreshold: 0x53))
        XCTAssertNil(dev.stageGains)
        XCTAssertEqual(rtlsdr_get_tuner_gain(handle), 0)
        let regs = mock.controlOuts.filter { $0.wValue == 0x34 && $0.data.count == 2 }
        XCTAssertEqual(regs.last { $0.data[0] == 0x0d }?.data[1], 0x31)
        XCTAssertEqual(regs.last { $0.data[0] == 0x0e }?.data[1], 0x53)
        XCTAssertEqual(regs.last { $0.data[0] == 0x05 }.map { $0.data[1] & 0x10 }, 0x00)
        XCTAssertEqual(regs.last { $0.data[0] == 0x07 }.map { $0.data[1] & 0x1f }, 0x08)
        XCTAssertEqual(regs.last { $0.data[0] == 0x0c }.map { $0.data[1] & 0x9f }, 0x08)

        // Live LNA readback decodes R3[3:0] after bit reversal
        XCTAssertEqual(try dev.readLiveLNAGain(), 9)
        XCTAssertEqual(readLNAGain(handle), 9)
        mock.lnaGainReadback = 14
        XCTAssertEqual(readLNAGain(handle), 14)

        // Direct sampling rejects live LNA readback and restores hybrid settings on return
        try dev.setDirectSampling(.iBranch)
        XCTAssertEqual(readLNAGain(handle), -1)
        mock.controlOuts.removeAll()
        try dev.setDirectSampling(.off)
        let restored = mock.controlOuts.filter { $0.wValue == 0x34 && $0.data.count == 2 }
        XCTAssertEqual(restored.last { $0.data[0] == 0x0d }?.data[1], 0x31)
        XCTAssertEqual(restored.last { $0.data[0] == 0x0e }?.data[1], 0x53)
        XCTAssertEqual(readLNAGain(handle), 14)

        // Returning to .automatic restores default hardware AGC thresholds (R13=0x53, R14=0x75)
        mock.controlOuts.removeAll()
        XCTAssertEqual(rtlsdr_set_tuner_gain_mode(handle, 0), 0)
        let autoRegs = mock.controlOuts.filter { $0.wValue == 0x34 && $0.data.count == 2 }
        XCTAssertEqual(autoRegs.last { $0.data[0] == 0x0d }?.data[1], 0x53)
        XCTAssertEqual(autoRegs.last { $0.data[0] == 0x0e }?.data[1], 0x75)

        // Negative thresholds keep hardware defaults; invalid arguments fail cleanly
        XCTAssertEqual(setHybridGain(handle, 10, 6, 9, -1, -1), 0)
        var l: Int32 = 0, m: Int32 = 0, v: Int32 = 0
        XCTAssertEqual(getStages(handle, &l, &m, &v), 0)
        XCTAssertEqual([l, m, v], [10, 6, 9])
        XCTAssertEqual(setHybridGain(handle, 16, 8, 8, -1, -1), -1)
        XCTAssertEqual(setHybridGain(handle, -1, 8, 16, -1, -1), -1)
        XCTAssertEqual(setHybridGain(handle, -1, 8, 8, 256, -1), -1)
        XCTAssertEqual(setHybridGain(nil, -1, 8, 8, -1, -1), -1)
        XCTAssertEqual(readLNAGain(nil), -1)
    }

    func testAutomaticAndCustomDemodFIR() throws {
        // Stock encoding must match RTL2832Protocol.demodInitSequence bytes 0x1c..0x2f verbatim
        let initFIR = RTL2832Protocol.demodInitSequence
            .filter { $0.0 == 1 && (0x1c...0x2f).contains($0.1) }
            .map { UInt8($0.2) }
        XCTAssertEqual(RTL2832Protocol.stockFIRBytes, initFIR)

        let mock = MockUSBTransport()
        let dev = try device(mock)
        let handle = registerDevice(dev)
        defer { XCTAssertEqual(rtlsdr_close(handle), 0) }
        XCTAssertEqual(dev.demodFIR, .stock)

        func lastFIRBytes() -> [UInt8] {
            (0..<20).compactMap { i in
                let wVal = (UInt16(0x1c + i) << 8) | 0x20
                return mock.controlOuts.last { $0.wIndex == 0x11 && $0.wValue == wVal }?.data.first
            }
        }

        // Default .stock holds the stock FIR even at 288 kS/s (no extra FIR writes)
        mock.controlOuts.removeAll()
        XCTAssertEqual(rtlsdr_set_sample_rate(handle, 288_000), 0)
        XCTAssertTrue(lastFIRBytes().isEmpty)

        // Opting into .automatic at 288 kS/s must immediately program the narrow FIR bytes into 0x1c..0x2f
        mock.controlOuts.removeAll()
        XCTAssertEqual(setDemodFIRPreset(handle, 0), 0)
        XCTAssertEqual(dev.demodFIR, .automatic)
        XCTAssertEqual(lastFIRBytes(), RTL2832Protocol.narrowFIRBytes)

        // Switching back above 300 kS/s in .automatic must restore the stock DVB-T FIR automatically
        mock.controlOuts.removeAll()
        XCTAssertEqual(rtlsdr_set_sample_rate(handle, 1_200_000), 0)
        XCTAssertEqual(lastFIRBytes(), RTL2832Protocol.stockFIRBytes)

        // Staying above 300 kS/s should not rewrite identical FIR bytes
        mock.controlOuts.removeAll()
        XCTAssertEqual(rtlsdr_set_sample_rate(handle, 2_400_000), 0)
        XCTAssertTrue(lastFIRBytes().isEmpty)

        // Returning to 288 kS/s in .automatic re-engages the narrow FIR
        mock.controlOuts.removeAll()
        XCTAssertEqual(rtlsdr_set_sample_rate(handle, 288_000), 0)
        XCTAssertEqual(lastFIRBytes(), RTL2832Protocol.narrowFIRBytes)

        // Explicit .stock preset restores stock FIR even while at 288 kS/s
        mock.controlOuts.removeAll()
        XCTAssertEqual(setDemodFIRPreset(handle, 1), 0)
        XCTAssertEqual(dev.demodFIR, .stock)
        XCTAssertEqual(lastFIRBytes(), RTL2832Protocol.stockFIRBytes)

        // Explicit .narrow and .custom taps write expected packed bytes and reject out-of-range taps
        mock.controlOuts.removeAll()
        XCTAssertEqual(setDemodFIRPreset(handle, 2), 0)
        XCTAssertEqual(dev.demodFIR, .narrow)
        XCTAssertEqual(lastFIRBytes(), RTL2832Protocol.narrowFIRBytes)

        let custom: [Int16] = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2047]
        mock.controlOuts.removeAll()
        XCTAssertEqual(custom.withUnsafeBufferPointer { setDemodFIR(handle, $0.baseAddress, 16) }, 0)
        XCTAssertEqual(dev.demodFIR, .custom(custom))
        XCTAssertEqual(lastFIRBytes(), try RTL2832Protocol.encodeFIR(custom))

        let bad8: [Int16] = [128, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 100]
        XCTAssertEqual(bad8.withUnsafeBufferPointer { setDemodFIR(handle, $0.baseAddress, 16) }, -1)
        let bad12: [Int16] = [0, 0, 0, 0, 0, 0, 0, 0, 2048, 0, 0, 0, 0, 0, 0, 100]
        XCTAssertEqual(bad12.withUnsafeBufferPointer { setDemodFIR(handle, $0.baseAddress, 16) }, -1)
        XCTAssertEqual(setDemodFIRPreset(handle, 9), -1)
        XCTAssertEqual(setDemodFIRPreset(nil, 0), -1)
        XCTAssertEqual(setDemodFIR(handle, nil, 16), -1)
    }
}
