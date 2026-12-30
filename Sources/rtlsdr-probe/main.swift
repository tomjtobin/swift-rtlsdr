import CRTLSDR
import Foundation
import SwiftRTLSDR

private func computeIQStats(_ bytes: [UInt8]) -> (meanI: Double, meanQ: Double, rms: Double) {
    let n = bytes.count / 2
    guard n > 0 else { return (0, 0, 0) }
    var sumI = 0.0
    var sumQ = 0.0
    var power = 0.0
    for k in 0..<n {
        let i = Double(bytes[2 * k]) - 127.5
        let q = Double(bytes[2 * k + 1]) - 127.5
        sumI += i
        sumQ += q
        power += i * i + q * q
    }
    return (sumI / Double(n), sumQ / Double(n), sqrt(power / Double(n)))
}

/// Computes averaged channel-band SNR (dB) using short Hann-windowed DFT frames (~3–6 kHz bin width)
/// so FM voice modulation stays inside the signal bin at both 1.2 MS/s and 288 kS/s.
private func channelSNRdB(_ bytes: [UInt8], sampleRate: Double, offsetHz: Double, noiseDeltaHz: Double) -> Double {
    let totalSamples = bytes.count / 2
    let frameLen = max(64, Int((sampleRate / 4500.0).rounded()))
    guard totalSamples >= frameLen else { return 0 }
    func bandPower(_ hz: Double) -> Double {
        let w = 2.0 * .pi * hz / sampleRate
        var acc = 0.0
        var frames = 0
        var base = 0
        while base + frameLen <= totalSamples {
            var re = 0.0, im = 0.0
            for k in 0..<frameLen {
                let win = 0.5 - 0.5 * cos(2.0 * .pi * Double(k) / Double(frameLen))
                let i = (Double(bytes[2 * (base + k)]) - 127.5) * win
                let q = (Double(bytes[2 * (base + k) + 1]) - 127.5) * win
                let c = cos(w * Double(k))
                let s = sin(w * Double(k))
                re += i * c + q * s
                im += q * c - i * s
            }
            acc += (re * re + im * im) / Double(frameLen * frameLen)
            frames += 1
            base += frameLen
        }
        return acc / Double(max(1, frames))
    }
    let sig = bandPower(offsetHz)
    let n1 = bandPower(offsetHz - noiseDeltaHz)
    let n2 = bandPower(offsetHz + noiseDeltaHz)
    let noise = max(1e-9, 0.5 * (n1 + n2))
    return 10.0 * log10(max(1e-9, sig) / noise)
}

func run() throws {
    let devices = RTLSDRDevice.enumerateDevices()
    print("SwiftRTLSDR (IOKit) enumerated \(devices.count) device(s):")
    for d in devices {
        print(String(format: "  [%d] %@ (VID=0x%04X PID=0x%04X Serial=%@ Loc=0x%08X)",
                     d.index, d.displayName, d.vendorID, d.productID, d.serial, d.locationID))
    }
    guard !devices.isEmpty else {
        print("No RTL-SDR hardware attached.")
        return
    }

    // 1. Native Swift API test: open, probe tuner, tune 88.5 MHz (offset 300 kHz), sync read
    print("\n--- Phase 1: Native Swift API (Sync Read & FM Carrier Check) ---")
    let sdr = try RTLSDRDevice(index: 0)
    defer { sdr.close() }
    print("Opened: \(sdr.info.displayName), tuner=\(sdr.tunerKind.rawValue)")

    let rate = try sdr.setSampleRate(1_200_000)
    let freq = try sdr.setCenterFrequency(88_200_000) // 88.5 MHz sits at +300 kHz
    try sdr.setGainMode(.automatic)
    try sdr.resetBuffer()
    print("Tuned center=\(freq) Hz, sampleRate=\(rate) Hz")

    // Discard first 2 settle blocks, measure third
    _ = try sdr.readSync(count: 32_768)
    _ = try sdr.readSync(count: 32_768)
    let fmBlock = try sdr.readSync(count: 65_536)
    try check(fmBlock.count == 65_536, "FM read")
    let fmStats = computeIQStats(fmBlock)
    let fmSNR = channelSNRdB(fmBlock, sampleRate: Double(rate), offsetHz: 300_000, noiseDeltaHz: 200_000)
    print(String(format: "FM 88.5 MHz block: %d bytes, mean=(%.2f, %.2f), rms=%.2f, +300kHz SNR=%.1f dB",
                 fmBlock.count, fmStats.meanI, fmStats.meanQ, fmStats.rms, fmSNR))

    // 2. Async ring streaming throughput test at 2.0 MS/s (1090 MHz ADS-B)
    print("\n--- Phase 2: Async Bulk Ring (1090 MHz @ 2.0 MS/s, 1.0s) ---")
    let adsbRate = try sdr.setSampleRate(2_000_000)
    let adsbFreq = try sdr.setCenterFrequency(1_090_000_000)
    try sdr.setStageGains(lna: 15, mixer: 15, vga: 8)
    try sdr.resetBuffer()
    print("Tuned center=\(adsbFreq) Hz, sampleRate=\(adsbRate) Hz, LNA/Mixer/VGA codes=15/15/8")

    var totalBytes = 0
    var callbackCount = 0
    let t0 = CFAbsoluteTimeGetCurrent()
    DispatchQueue.global().asyncAfter(deadline: .now() + 1.0) {
        sdr.cancelAsync()
    }
    try sdr.readAsync(bufferCount: 16, bufferLength: 32_768) { _, len in
        totalBytes += len
        callbackCount += 1
    }
    let dt = CFAbsoluteTimeGetCurrent() - t0
    let msps = (Double(totalBytes) / 2.0) / dt / 1_000_000.0
    print(String(format: "Async ring: %d callbacks, %d bytes in %.3fs -> %.3f MS/s (target 2.000 MS/s)",
                 callbackCount, totalBytes, dt, msps))

    try check((1.8...2.2).contains(msps), "async throughput")
    sdr.close()

    // 3. C ABI drop-in compatibility test (rtlsdr_* symbols)
    print("\n--- Phase 3: C ABI Drop-In Shim (rtlsdr_*) ---")
    let cCount = rtlsdr_get_device_count()
    let cName = String(cString: rtlsdr_get_device_name(0))
    print("rtlsdr_get_device_count() = \(cCount), name = \(cName)")

    var cDev: OpaquePointer?
    guard rtlsdr_open(&cDev, 0) == 0, let cDev else {
        throw RTLSDRError.deviceNotFound
    }
    defer { _ = rtlsdr_close(cDev) }

    try check(devices[0].serial.withCString { rtlsdr_get_index_by_serial($0) } == 0, "serial lookup")
    var rtl: UInt32 = 0
    var tuner: UInt32 = 0
    try check(rtlsdr_get_xtal_freq(cDev, &rtl, &tuner) == 0 && rtl > 0 && tuner > 0, "crystals")
    try check(rtlsdr_get_direct_sampling(cDev) == 0, "direct sampling")
    let gainCount = Int(rtlsdr_get_tuner_gains(cDev, nil))
    try check(gainCount > 0, "gain count")
    var gains = [Int32](repeating: 0, count: max(0, gainCount))
    try check(rtlsdr_get_tuner_gains(cDev, &gains) == gainCount, "gain table")
    print("rtlsdr_get_tuner_type() = \(rtlsdr_get_tuner_type(cDev).rawValue), gains = \(gainCount) steps (\(gains.first ?? 0)..\(gains.last ?? 0))")

    try check(rtlsdr_set_sample_rate(cDev, 1_200_000) == 0, "set_sample_rate")
    try check(rtlsdr_set_center_freq(cDev, 462_350_000) == 0, "set_center_freq")
    try check(rtlsdr_set_tuner_gain_mode(cDev, 0) == 0, "set_tuner_gain_mode")
    try check(rtlsdr_reset_buffer(cDev) == 0, "reset_buffer")

    var cBuf = [UInt8](repeating: 0, count: 32_768)
    var cRead: Int32 = 0
    let rc = rtlsdr_read_sync(cDev, &cBuf, Int32(cBuf.count), &cRead)
    try check(rc == 0 && Int(cRead) == cBuf.count, "C read")
    let cStats = computeIQStats(cBuf)
    print(String(format: "C ABI rtlsdr_read_sync(462.35 MHz): rc=%d read=%d rms=%.2f", rc, cRead, cStats.rms))

    // 4. Live 162.400 MHz NOAA Weather comparison: 1.2 MS/s vs 288 kS/s (AIS/APRS rate)
    print("\n--- Phase 4: 162.400 MHz NOAA Weather (1.2 MS/s vs 288 kS/s SNR) ---")
    for (label, sr, off): (String, UInt32, Double) in [
        ("1.2 MS/s", 1_200_000, 100_000),
        ("288 kS/s",   288_000,  50_000)
    ] {
        try check(rtlsdr_set_sample_rate(cDev, sr) == 0, "set_sample_rate")
        try check(rtlsdr_set_center_freq(cDev, UInt32(162_400_000 - Int(off))) == 0, "set_center_freq")
        try check(rtlsdr_set_tuner_gain_mode(cDev, 0) == 0, "set_tuner_gain_mode")
        try check(rtlsdr_reset_buffer(cDev) == 0, "reset_buffer")
        var tmp = [UInt8](repeating: 0, count: 65_536)
        var nr: Int32 = 0
        try check(rtlsdr_read_sync(cDev, &tmp, Int32(tmp.count), &nr) == 0 && Int(nr) == tmp.count, "NOAA read")
        try check(rtlsdr_read_sync(cDev, &tmp, Int32(tmp.count), &nr) == 0 && Int(nr) == tmp.count, "NOAA read")
        let st = computeIQStats(tmp)
        let snr = channelSNRdB(tmp, sampleRate: Double(sr), offsetHz: off, noiseDeltaHz: 12_500)
        print(String(format: "  %@: actualRate=%u Hz, rms=%.2f, 162.400 MHz SNR=%.1f dB",
                     label, rtlsdr_get_sample_rate(cDev), st.rms, snr))
    }

    print("\nALL LIVE HARDWARE PHASES COMPLETED!")
}

do {
    if CommandLine.arguments.contains("--survey") {
        try survey()
    } else if CommandLine.arguments.contains("--hotplug") {
        try qualifyHotplug()
    } else if CommandLine.arguments.contains("--qualify") {
        try qualify()
    } else {
        try run()
    }
} catch {
    FileHandle.standardError.write(Data("ERROR: \(error.localizedDescription)\n".utf8))
    exit(1)
}
