import Foundation
import SwiftRTLSDR

public typealias CRTLSDRReadAsyncCallback = @convention(c) (
    UnsafeMutablePointer<UInt8>?,
    UInt32,
    UnsafeMutableRawPointer?
) -> Void

private final class DeviceNameCache {
    static let shared = DeviceNameCache()
    private let lock = NSLock()
    private var names: [Int: UnsafeMutablePointer<CChar>] = [:]
    private let empty: UnsafeMutablePointer<CChar> = strdup("")!

    func pointer(for index: Int, value: String) -> UnsafePointer<CChar> {
        lock.lock()
        defer { lock.unlock() }
        if let old = names[index] {
            free(old)
        }
        let copy = strdup(value) ?? empty
        names[index] = copy
        return UnsafePointer(copy)
    }

    var emptyPointer: UnsafePointer<CChar> { UnsafePointer(empty) }
}

private final class ShimDeviceBox {
    let device: RTLSDRDevice
    var manualGainMode = false
    var lastManualGainTenths = 0
    init(_ device: RTLSDRDevice) { self.device = device }
}

private func unwrap(_ ptr: UnsafeMutableRawPointer?) -> ShimDeviceBox? {
    guard let ptr else { return nil }
    return Unmanaged<ShimDeviceBox>.fromOpaque(ptr).takeUnretainedValue()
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
    return DeviceNameCache.shared.pointer(for: idx, value: devices[idx].displayName)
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

@_cdecl("rtlsdr_open")
public func rtlsdr_open(_ outDev: UnsafeMutablePointer<UnsafeMutableRawPointer?>?, _ index: UInt32) -> Int32 {
    guard let outDev else { return -1 }
    outDev.pointee = nil
    do {
        let dev = try RTLSDRDevice(index: Int(index))
        let box = ShimDeviceBox(dev)
        outDev.pointee = Unmanaged.passRetained(box).toOpaque()
        return 0
    } catch {
        return -1
    }
}

@_cdecl("rtlsdr_close")
public func rtlsdr_close(_ devPtr: UnsafeMutableRawPointer?) -> Int32 {
    guard let devPtr else { return -1 }
    let box = Unmanaged<ShimDeviceBox>.fromOpaque(devPtr).takeRetainedValue()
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
    guard let box = unwrap(devPtr) else { return -1 }
    let table = box.device.supportedGainsTenthsDB
    if let gains {
        for (i, g) in table.enumerated() {
            gains[i] = Int32(g)
        }
    }
    return Int32(table.count)
}

@_cdecl("rtlsdr_set_tuner_gain")
public func rtlsdr_set_tuner_gain(_ devPtr: UnsafeMutableRawPointer?, _ gain: Int32) -> Int32 {
    guard let box = unwrap(devPtr) else { return -1 }
    box.lastManualGainTenths = Int(gain)
    guard box.manualGainMode else { return 0 }
    do {
        try box.device.setGainMode(.manual(tenthsDB: Int(gain)))
        return 0
    } catch {
        return -1
    }
}

@_cdecl("rtlsdr_get_tuner_gain")
public func rtlsdr_get_tuner_gain(_ devPtr: UnsafeMutableRawPointer?) -> Int32 {
    guard let box = unwrap(devPtr) else { return 0 }
    return Int32(box.device.currentGainTenthsDB)
}

@_cdecl("rtlsdr_set_tuner_gain_mode")
public func rtlsdr_set_tuner_gain_mode(_ devPtr: UnsafeMutableRawPointer?, _ manual: Int32) -> Int32 {
    guard let box = unwrap(devPtr) else { return -1 }
    box.manualGainMode = (manual != 0)
    do {
        if box.manualGainMode {
            try box.device.setGainMode(.manual(tenthsDB: box.lastManualGainTenths))
        } else {
            try box.device.setGainMode(.automatic)
        }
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
    box.manualGainMode = true
    do {
        try box.device.setStageGains(lna: UInt8(lna), mixer: UInt8(mixer), vga: UInt8(vga))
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
