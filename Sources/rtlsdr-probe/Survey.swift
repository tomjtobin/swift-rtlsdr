import Foundation
import SwiftRTLSDR

/// Exercise the application tuning plan without a decoder or a known transmitter.
/// Each row opens a fresh handle so a failed PLL lock cannot contaminate later rows.
func survey() throws {
    guard let info = RTLSDRDevice.enumerateDevices().first else { throw RTLSDRError.deviceNotFound }
    let targets: [(String, UInt64, UInt32)] = [
        ("HD96.5", 96_500_000, 1_488_375),
        ("HD90.3", 90_300_000, 1_488_375),
        ("FMScan", 96_200_000, 1_200_000),
        ("APRS", 144_318_000, 288_000),
        ("Marine", 156_875_000, 2_400_000),
        ("AIS", 162_000_000, 288_000),
        ("NOAA", 162_175_000, 1_200_000),
        ("DAB11C", 220_352_000, 2_048_000),
        ("GMRS1", 462_350_000, 1_200_000),
        ("GMRS2", 467_350_000, 1_200_000),
        ("UAT", 978_000_000, 2_083_334),
        ("ADSB", 1_090_000_000, 2_400_000),
        ("L-band", 1_575_420_000, 2_048_000),
        ("L-band", 1_691_000_000, 2_048_000),
        ("Upper", 1_750_000_000, 2_400_000)
    ]
    var failures = 0
    print("mode center_Hz actual_Hz IF_Hz samples_per_s bytes rms_per_byte rail_bytes")
    for (mode, center, rate) in targets {
        do {
            let device = try RTLSDRDevice(info: info)
            defer { device.close() }
            let actualRate = try device.setSampleRate(rate)
            let actualCenter = try device.setCenterFrequency(center)
            try device.setGainMode(.automatic)
            try device.resetBuffer()
            let block = 32_768
            for _ in 0..<2 { _ = try device.readSync(count: block) }
            var energy = 0.0
            var rails = 0
            let blocks = 16
            for _ in 0..<blocks {
                let bytes = try device.readSync(count: block)
                try check(bytes.count == block, "short USB read")
                for byte in bytes {
                    let x = Double(byte) - 127.5
                    energy += x * x
                    if byte == 0 || byte == 255 { rails += 1 }
                }
            }
            let rms = sqrt(energy / Double(block * blocks))
            print(mode, center, actualCenter, device.intermediateFrequencyHz, actualRate, block * blocks, String(format: "%.2f", rms), rails)
        } catch {
            print(mode, center, error.localizedDescription)
            failures += 1
        }
    }
    try check(failures == 0, "\(failures) survey tunes or reads failed")
}
