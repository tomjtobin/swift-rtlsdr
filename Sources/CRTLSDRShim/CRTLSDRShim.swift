import Foundation
import SwiftRTLSDR

public typealias CRTLSDRReadAsyncCallback = @convention(c) (
    UnsafeMutablePointer<UInt8>?,
    UInt32,
    UnsafeMutableRawPointer?
) -> Void

private final class DeviceNameCache: @unchecked Sendable {
    static let shared = DeviceNameCache()
    private let lock = NSLock()
    private var names: [String: UnsafeMutablePointer<CChar>] = [:]
    private let empty: UnsafeMutablePointer<CChar> = strdup("")!

    func pointer(value: String) -> UnsafePointer<CChar> {
        lock.lock()
        defer { lock.unlock() }
        if let old = names[value] { return UnsafePointer(old) }
        let copy = strdup(value) ?? empty
        names[value] = copy
        return UnsafePointer(copy)
    }

    var emptyPointer: UnsafePointer<CChar> { UnsafePointer(empty) }
}

// Conventional R82xx targets for librtlsdr clients. See PROVENANCE.md.
private let compatibilityGains: [Int32] = [
        0, 9, 14, 27, 37, 77, 87, 125, 144, 157,
        166, 197, 207, 229, 254, 280, 297, 328, 338, 364,
        372, 386, 402, 421, 434, 439, 445, 480, 496
    ]

private final class ShimDeviceBox {
    let device: RTLSDRDevice
    let gainLock = NSLock()
    var manualGainMode = false
    var lastManualGainTenths = 0
    init(_ device: RTLSDRDevice) { self.device = device }

    /// Translates a legacy `librtlsdr` C gain target (`0...496` tenths-dB) onto the
    /// native LNA-first gain ladder (`0...540`) by matching its position in `compatibilityGains`
    /// onto `device.supportedGainsTenthsDB`. Equal labels can produce different ADC levels.
    static func mappedNativeGain(forCompatGain gain: Int, nativeSteps: [Int]) -> Int {
        guard !nativeSteps.isEmpty else { return max(0, gain) }
        if gain <= Int(compatibilityGains.first!) { return nativeSteps.first! }
        if gain >= Int(compatibilityGains.last!) { return nativeSteps.last! }

        var nearestIdx = 0
        var bestDiff = Int.max
        for (i, label) in compatibilityGains.enumerated() {
            let diff = abs(Int(label) - gain)
            if diff < bestDiff {
                bestDiff = diff
                nearestIdx = i
            }
        }
        let maxCompat = compatibilityGains.count - 1
        let maxNative = nativeSteps.count - 1
        let mappedIdx = (nearestIdx * maxNative + maxCompat / 2) / maxCompat
        return nativeSteps[min(maxNative, max(0, mappedIdx))]
    }

    // Called with gainLock held. Keep C readback in the caller's units while
    // mapping legacy C gain labels onto the native LNA-first ladder.
    func applyManualGain(_ gain: Int) throws {
        let target = Self.mappedNativeGain(forCompatGain: gain, nativeSteps: device.supportedGainsTenthsDB)
        try device.setGainMode(.manual(tenthsDB: target))
    }
}

// Opaque, non-dereferenceable tokens. Lookup acquires a strong reference
// before a concurrent close can remove the handle. Never hold across USB I/O.
private final class Handles: @unchecked Sendable {
    static let shared = Handles()
    private let lock = NSLock()
    private var boxes: [UInt: ShimDeviceBox] = [:]
    private var next: UInt = 1

    func insert(_ box: ShimDeviceBox) -> UnsafeMutableRawPointer {
        lock.withLock {
            boxes[next] = box
            defer { next += 1 }
            return UnsafeMutableRawPointer(bitPattern: next)!
        }
    }

    func lookup(_ ptr: UnsafeMutableRawPointer?, remove: Bool = false) -> ShimDeviceBox? {
        let key = UInt(bitPattern: ptr)
        return lock.withLock { remove ? boxes.removeValue(forKey: key) : boxes[key] }
    }
}

private func unwrap(_ ptr: UnsafeMutableRawPointer?) -> ShimDeviceBox? {
    Handles.shared.lookup(ptr)
}

private func copyCString(_ value: String, into dst: UnsafeMutablePointer<CChar>?, maxLen: Int = 256) {
    guard let dst, maxLen > 0 else { return }
    let bytes = Array(value.utf8.prefix(maxLen - 1))
    for i in 0..<bytes.count {
        dst[i] = CChar(bitPattern: bytes[i])
    }
    dst[bytes.count] = 0
}

@_cdecl("rtlsdr_get_device_count")
public func rtlsdr_get_device_count() -> UInt32 {
    UInt32(RTLSDRDevice.enumerateDevices().count)
}

@_cdecl("rtlsdr_get_device_name")
public func rtlsdr_get_device_name(_ index: UInt32) -> UnsafePointer<CChar> {
    let devices = RTLSDRDevice.enumerateDevices()
    let idx = Int(index)
    guard idx >= 0 && idx < devices.count else {
        return DeviceNameCache.shared.emptyPointer
    }
    return DeviceNameCache.shared.pointer(value: devices[idx].displayName)
}

@_cdecl("rtlsdr_get_device_usb_strings")
public func rtlsdr_get_device_usb_strings(
    _ index: UInt32,
    _ manufact: UnsafeMutablePointer<CChar>?,
    _ product: UnsafeMutablePointer<CChar>?,
    _ serial: UnsafeMutablePointer<CChar>?
) -> Int32 {
    let devices = RTLSDRDevice.enumerateDevices()
    let idx = Int(index)
    guard idx >= 0 && idx < devices.count else { return -1 }
    let info = devices[idx]
    copyCString(info.manufacturer, into: manufact)
    copyCString(info.product, into: product)
    copyCString(info.serial, into: serial)
    return 0
}

func registerDevice(_ device: RTLSDRDevice) -> UnsafeMutableRawPointer {
    Handles.shared.insert(ShimDeviceBox(device))
}

@_cdecl("rtlsdr_open")
public func rtlsdr_open(_ outDev: UnsafeMutablePointer<UnsafeMutableRawPointer?>?, _ index: UInt32) -> Int32 {
    guard let outDev else { return -1 }
    outDev.pointee = nil
    do {
        let dev = try RTLSDRDevice(index: Int(index))
        outDev.pointee = registerDevice(dev)
        return 0
    } catch {
        return -1
    }
}

@_cdecl("rtlsdr_close")
public func rtlsdr_close(_ devPtr: UnsafeMutableRawPointer?) -> Int32 {
    guard let box = Handles.shared.lookup(devPtr, remove: true) else { return -1 }
    box.device.close()
    return 0
}

@_cdecl("rtlsdr_get_usb_strings")
public func rtlsdr_get_usb_strings(
    _ devPtr: UnsafeMutableRawPointer?,
    _ manufact: UnsafeMutablePointer<CChar>?,
    _ product: UnsafeMutablePointer<CChar>?,
    _ serial: UnsafeMutablePointer<CChar>?
) -> Int32 {
    guard let box = unwrap(devPtr) else { return -1 }
    let info = box.device.info
    copyCString(info.manufacturer, into: manufact)
    copyCString(info.product, into: product)
    copyCString(info.serial, into: serial)
    return 0
}

@_cdecl("rtlsdr_set_center_freq")
public func rtlsdr_set_center_freq(_ devPtr: UnsafeMutableRawPointer?, _ freq: UInt32) -> Int32 {
    guard let box = unwrap(devPtr) else { return -1 }
    do {
        _ = try box.device.setCenterFrequency(UInt64(freq))
        return 0
    } catch {
        return -1
    }
}

@_cdecl("rtlsdr_get_center_freq")
public func rtlsdr_get_center_freq(_ devPtr: UnsafeMutableRawPointer?) -> UInt32 {
    guard let box = unwrap(devPtr) else { return 0 }
    return UInt32(truncatingIfNeeded: box.device.centerFrequencyHz)
}

@_cdecl("rtlsdr_set_freq_correction")
public func rtlsdr_set_freq_correction(_ devPtr: UnsafeMutableRawPointer?, _ ppm: Int32) -> Int32 {
    guard let box = unwrap(devPtr) else { return -1 }
    do {
        try box.device.setPPMCorrection(Int(ppm))
        return 0
    } catch {
        return -1
    }
}

@_cdecl("rtlsdr_get_freq_correction")
public func rtlsdr_get_freq_correction(_ devPtr: UnsafeMutableRawPointer?) -> Int32 {
    guard let box = unwrap(devPtr) else { return 0 }
    return Int32(box.device.ppmCorrection)
}

@_cdecl("rtlsdr_get_tuner_type")
public func rtlsdr_get_tuner_type(_ devPtr: UnsafeMutableRawPointer?) -> Int32 {
    guard let box = unwrap(devPtr) else { return 0 }
    switch box.device.tunerKind {
    case .r820t: return 5 // RTLSDR_TUNER_R820T
    case .r828d: return 6 // RTLSDR_TUNER_R828D
    }
}

@_cdecl("rtlsdr_get_tuner_gains")
public func rtlsdr_get_tuner_gains(_ devPtr: UnsafeMutableRawPointer?, _ gains: UnsafeMutablePointer<Int32>?) -> Int32 {
    guard unwrap(devPtr) != nil else { return -1 }
    if let gains {
        for (i, gain) in compatibilityGains.enumerated() { gains[i] = gain }
    }
    return Int32(compatibilityGains.count)
}

@_cdecl("rtlsdr_set_tuner_gain")
public func rtlsdr_set_tuner_gain(_ devPtr: UnsafeMutableRawPointer?, _ gain: Int32) -> Int32 {
    guard let box = unwrap(devPtr) else { return -1 }
    box.gainLock.lock()
    defer { box.gainLock.unlock() }
    do {
        if box.manualGainMode { try box.applyManualGain(Int(gain)) }
        box.lastManualGainTenths = Int(gain)
        return 0
    } catch {
        return -1
    }
}

@_cdecl("rtlsdr_get_tuner_gain")
public func rtlsdr_get_tuner_gain(_ devPtr: UnsafeMutableRawPointer?) -> Int32 {
    guard let box = unwrap(devPtr) else { return 0 }
    return box.gainLock.withLock {
        if case .manual = box.device.gainMode { return Int32(box.lastManualGainTenths) }
        return Int32(box.device.currentGainTenthsDB)
    }
}

@_cdecl("rtlsdr_set_tuner_gain_mode")
public func rtlsdr_set_tuner_gain_mode(_ devPtr: UnsafeMutableRawPointer?, _ manual: Int32) -> Int32 {
    guard let box = unwrap(devPtr) else { return -1 }
    box.gainLock.lock()
    defer { box.gainLock.unlock() }
    do {
        if manual != 0 {
            try box.applyManualGain(box.lastManualGainTenths)
        } else {
            try box.device.setGainMode(.automatic)
        }
        box.manualGainMode = manual != 0
        return 0
    } catch {
        return -1
    }
}

@_cdecl("rtlsdr_set_tuner_stage_gains")
public func rtlsdr_set_tuner_stage_gains(
    _ devPtr: UnsafeMutableRawPointer?,
    _ lna: Int32,
    _ mixer: Int32,
    _ vga: Int32
) -> Int32 {
    guard let box = unwrap(devPtr),
          (0...15).contains(lna), (0...15).contains(mixer), (0...15).contains(vga) else { return -1 }
    box.gainLock.lock()
    defer { box.gainLock.unlock() }
    do {
        try box.device.setStageGains(lna: UInt8(lna), mixer: UInt8(mixer), vga: UInt8(vga))
        box.manualGainMode = true
        return 0
    } catch {
        return -1
    }
}

@_cdecl("rtlsdr_set_tuner_bandwidth")
public func rtlsdr_set_tuner_bandwidth(_ devPtr: UnsafeMutableRawPointer?, _ bw: UInt32) -> Int32 {
    guard let box = unwrap(devPtr) else { return -1 }
    do {
        try box.device.setTunerBandwidth(bw)
        return 0
    } catch {
        return -1
    }
}

@_cdecl("rtlsdr_set_dithering")
public func rtlsdr_set_dithering(_ devPtr: UnsafeMutableRawPointer?, _ dither: Int32) -> Int32 {
    guard let box = unwrap(devPtr) else { return -1 }
    do {
        try box.device.setDithering(dither != 0)
        return 0
    } catch {
        return -1
    }
}

@_cdecl("rtlsdr_set_sample_rate")
public func rtlsdr_set_sample_rate(_ devPtr: UnsafeMutableRawPointer?, _ rate: UInt32) -> Int32 {
    guard let box = unwrap(devPtr) else { return -1 }
    do {
        _ = try box.device.setSampleRate(rate)
        return 0
    } catch {
        return -1
    }
}

@_cdecl("rtlsdr_get_sample_rate")
public func rtlsdr_get_sample_rate(_ devPtr: UnsafeMutableRawPointer?) -> UInt32 {
    guard let box = unwrap(devPtr) else { return 0 }
    return box.device.sampleRateHz
}

@_cdecl("rtlsdr_set_agc_mode")
public func rtlsdr_set_agc_mode(_ devPtr: UnsafeMutableRawPointer?, _ on: Int32) -> Int32 {
    guard let box = unwrap(devPtr) else { return -1 }
    do {
        try box.device.setDigitalAGC(on != 0)
        return 0
    } catch {
        return -1
    }
}

@_cdecl("rtlsdr_set_direct_sampling")
public func rtlsdr_set_direct_sampling(_ devPtr: UnsafeMutableRawPointer?, _ on: Int32) -> Int32 {
    guard let box = unwrap(devPtr),
          let mode = DirectSamplingMode(rawValue: Int(on)) else { return -1 }
    do {
        try box.device.setDirectSampling(mode)
        return 0
    } catch {
        return -1
    }
}

@_cdecl("rtlsdr_set_offset_tuning")
public func rtlsdr_set_offset_tuning(_ devPtr: UnsafeMutableRawPointer?, _ on: Int32) -> Int32 {
    guard unwrap(devPtr) != nil else { return -1 }
    // Rafael Micro R820T/R820T2/R860/R828D are low-IF tuners; offset tuning is unsupported (-2).
    return -2
}

@_cdecl("rtlsdr_get_offset_tuning")
public func rtlsdr_get_offset_tuning(_ devPtr: UnsafeMutableRawPointer?) -> Int32 {
    guard unwrap(devPtr) != nil else { return -1 }
    return 0
}

@_cdecl("rtlsdr_set_bias_tee")
public func rtlsdr_set_bias_tee(_ devPtr: UnsafeMutableRawPointer?, _ on: Int32) -> Int32 {
    guard let box = unwrap(devPtr) else { return -1 }
    do {
        try box.device.setBiasTee(on != 0)
        return 0
    } catch {
        return -1
    }
}

@_cdecl("rtlsdr_reset_buffer")
public func rtlsdr_reset_buffer(_ devPtr: UnsafeMutableRawPointer?) -> Int32 {
    guard let box = unwrap(devPtr) else { return -1 }
    do {
        try box.device.resetBuffer()
        return 0
    } catch {
        return -1
    }
}

@_cdecl("rtlsdr_read_sync")
public func rtlsdr_read_sync(
    _ devPtr: UnsafeMutableRawPointer?,
    _ buf: UnsafeMutableRawPointer?,
    _ len: Int32,
    _ nRead: UnsafeMutablePointer<Int32>?
) -> Int32 {
    guard let box = unwrap(devPtr), let buf, len > 0 else { return -1 }
    do {
        let count = try box.device.readSync(
            into: buf.assumingMemoryBound(to: UInt8.self),
            length: Int(len)
        )
        nRead?.pointee = Int32(count)
        return 0
    } catch {
        nRead?.pointee = 0
        return -1
    }
}

@_cdecl("rtlsdr_read_async")
public func rtlsdr_read_async(
    _ devPtr: UnsafeMutableRawPointer?,
    _ cb: CRTLSDRReadAsyncCallback?,
    _ ctx: UnsafeMutableRawPointer?,
    _ bufNum: UInt32,
    _ bufLen: UInt32
) -> Int32 {
    guard let box = unwrap(devPtr), let cb else { return -1 }
    do {
        try box.device.readAsync(
            bufferCount: bufNum == 0 ? 16 : bufNum,
            bufferLength: bufLen == 0 ? 262_144 : bufLen
        ) { bytes, length in
            cb(UnsafeMutablePointer(mutating: bytes), UInt32(length), ctx)
        }
        return 0
    } catch {
        return -1
    }
}

@_cdecl("rtlsdr_cancel_async")
public func rtlsdr_cancel_async(_ devPtr: UnsafeMutableRawPointer?) -> Int32 {
    guard let box = unwrap(devPtr) else { return -1 }
    box.device.cancelAsync()
    return 0
}

@_cdecl("rtlsdr_get_index_by_serial")
public func indexBySerial(_ serial: UnsafePointer<CChar>?) -> Int32 {
    guard let serial else { return -1 }
    let devices = RTLSDRDevice.enumerateDevices()
    if devices.isEmpty { return -2 }
    let name = String(cString: serial)
    return Int32(devices.first { $0.serial == name }?.index ?? -3)
}

@_cdecl("rtlsdr_get_direct_sampling")
public func directSampling(_ ptr: UnsafeMutableRawPointer?) -> Int32 {
    Int32(unwrap(ptr)?.device.directSampling.rawValue ?? -1)
}

@_cdecl("rtlsdr_set_testmode")
public func testMode(_ ptr: UnsafeMutableRawPointer?, _ on: Int32) -> Int32 {
    guard let box = unwrap(ptr) else { return -1 }
    do {
        try box.device.setTestMode(on != 0)
        return 0
    } catch { return -1 }
}

@_cdecl("rtlsdr_set_bias_tee_gpio")
public func biasGPIO(_ ptr: UnsafeMutableRawPointer?, _ gpio: Int32, _ on: Int32) -> Int32 {
    guard let box = unwrap(ptr), (0...7).contains(gpio) else { return -1 }
    do {
        try box.device.setBiasTee(on != 0, gpio: UInt8(gpio))
        return 0
    } catch { return -1 }
}

@_cdecl("rtlsdr_get_xtal_freq")
public func getClocks(_ ptr: UnsafeMutableRawPointer?, _ rtl: UnsafeMutablePointer<UInt32>?,
                      _ tuner: UnsafeMutablePointer<UInt32>?) -> Int32 {
    guard let box = unwrap(ptr) else { return -1 }
    let clocks = box.device.crystalFrequencies
    rtl?.pointee = clocks.rtl
    tuner?.pointee = clocks.tuner
    return 0
}

@_cdecl("rtlsdr_set_xtal_freq")
public func setClocks(_ ptr: UnsafeMutableRawPointer?, _ rtl: UInt32, _ tuner: UInt32) -> Int32 {
    guard let box = unwrap(ptr) else { return -1 }
    do {
        try box.device.setCrystalFrequencies(rtl: rtl, tunerHz: tuner)
        return 0
    } catch RTLSDRError.invalidConfiguration { return -2 }
    catch { return -1 }
}

@_cdecl("rtlsdr_set_tuner_if_gain")
public func ifGain(_ ptr: UnsafeMutableRawPointer?, _ stage: Int32, _ gain: Int32) -> Int32 {
    // E4000-specific IF stages have no R82xx equivalent.
    unwrap(ptr) == nil ? -1 : -2
}

@_cdecl("rtlsdr_read_eeprom")
public func readEEPROM(_ ptr: UnsafeMutableRawPointer?, _ data: UnsafeMutablePointer<UInt8>?,
                       _ offset: UInt8, _ length: UInt16) -> Int32 {
    guard let box = unwrap(ptr), let data else { return -1 }
    guard Int(offset) + Int(length) <= 256 else { return -2 }
    do {
        let bytes = try box.device.readEEPROM(offset: offset, count: Int(length))
        for (index, byte) in bytes.enumerated() { data[index] = byte }
        return 0
    } catch { return -3 }
}

@_cdecl("rtlsdr_write_eeprom")
public func writeEEPROM(_ ptr: UnsafeMutableRawPointer?, _ data: UnsafeMutablePointer<UInt8>?,
                        _ offset: UInt8, _ length: UInt16) -> Int32 {
    guard let box = unwrap(ptr), let data else { return -1 }
    guard Int(offset) + Int(length) <= 256 else { return -2 }
    do {
        let bytes = Array(UnsafeBufferPointer(start: data, count: Int(length)))
        try box.device.writeEEPROM(offset: offset, bytes: bytes)
        return 0
    } catch { return -3 }
}

@_cdecl("rtlsdr_wait_async")
public func waitAsync(_ ptr: UnsafeMutableRawPointer?, _ callback: CRTLSDRReadAsyncCallback?,
                      _ context: UnsafeMutableRawPointer?) -> Int32 {
    rtlsdr_read_async(ptr, callback, context, 0, 0)
}

@_cdecl("swift_rtlsdr_set_if_profile")
public func setIFProfile(_ ptr: UnsafeMutableRawPointer?, _ hz: UInt32) -> Int32 {
    guard let device = unwrap(ptr)?.device, let profile = IFProfile(rawValue: hz) else { return -1 }
    do { try device.setIFProfile(profile); return 0 } catch { return -1 }
}

@_cdecl("swift_rtlsdr_get_if")
public func getIF(_ ptr: UnsafeMutableRawPointer?) -> UInt32 {
    UInt32(unwrap(ptr)?.device.intermediateFrequencyHz ?? 0)
}

@_cdecl("swift_rtlsdr_get_stages")
public func getStages(_ ptr: UnsafeMutableRawPointer?, _ l: UnsafeMutablePointer<Int32>?,
                      _ m: UnsafeMutablePointer<Int32>?, _ v: UnsafeMutablePointer<Int32>?) -> Int32 {
    guard let stages = unwrap(ptr)?.device.stageGains, let l, let m, let v else { return -1 }
    l.pointee = Int32(stages.lna)
    m.pointee = Int32(stages.mixer)
    v.pointee = Int32(stages.vga)
    return 0
}

@_cdecl("swift_rtlsdr_set_hybrid_gain")
public func setHybridGain(
    _ ptr: UnsafeMutableRawPointer?,
    _ lna: Int32,
    _ mixer: Int32,
    _ vga: Int32,
    _ lnaVth: Int32,
    _ mixVth: Int32
) -> Int32 {
    guard let box = unwrap(ptr),
          lna <= 15, mixer <= 15, (0...15).contains(vga),
          lnaVth <= 255, mixVth <= 255 else { return -1 }
    box.gainLock.lock()
    defer { box.gainLock.unlock() }
    do {
        try box.device.setHybridGain(
            lna: lna < 0 ? nil : UInt8(lna),
            mixer: mixer < 0 ? nil : UInt8(mixer),
            vga: UInt8(vga),
            lnaThreshold: lnaVth < 0 ? 0x53 : UInt8(lnaVth),
            mixerThreshold: mixVth < 0 ? 0x75 : UInt8(mixVth)
        )
        box.manualGainMode = lna >= 0 && mixer >= 0
        return 0
    } catch {
        return -1
    }
}

@_cdecl("swift_rtlsdr_read_lna_gain")
public func readLNAGain(_ ptr: UnsafeMutableRawPointer?) -> Int32 {
    guard let device = unwrap(ptr)?.device else { return -1 }
    do {
        return Int32(try device.readLiveLNAGain())
    } catch {
        return -1
    }
}

@_cdecl("swift_rtlsdr_set_demod_fir_preset")
public func setDemodFIRPreset(_ ptr: UnsafeMutableRawPointer?, _ preset: Int32) -> Int32 {
    guard let device = unwrap(ptr)?.device else { return -1 }
    let mode: DemodFIR
    switch preset {
    case 0: mode = .automatic
    case 1: mode = .stock
    case 2: mode = .narrow
    default: return -1
    }
    do {
        try device.setDemodFIR(mode)
        return 0
    } catch {
        return -1
    }
}

@_cdecl("swift_rtlsdr_set_demod_fir")
public func setDemodFIR(_ ptr: UnsafeMutableRawPointer?, _ coeffs: UnsafePointer<Int16>?, _ count: Int32) -> Int32 {
    guard let device = unwrap(ptr)?.device, let coeffs, count == 16 else { return -1 }
    let taps = Array(UnsafeBufferPointer(start: coeffs, count: 16))
    do {
        try device.setDemodFIR(.custom(taps))
        return 0
    } catch {
        return -1
    }
}

@_cdecl("swift_rtlsdr_measure")
public func measureIQ(_ data: UnsafePointer<UInt8>?, _ count: UInt32,
                      _ rms: UnsafeMutablePointer<Double>?, _ rails: UnsafeMutablePointer<UInt32>?) -> Int32 {
    guard let data, let result = SignalMeasurement(.init(start: data, count: Int(count))) else { return -1 }
    rms?.pointee = result.rms
    rails?.pointee = UInt32(result.railBytes)
    return Int32(result.span)
}
