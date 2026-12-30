import Foundation
import SwiftRTLSDR

func check(_ condition: Bool, _ message: String) throws {
    if !condition { throw RTLSDRError.protocolViolation(message) }
}

// Test-mode increments one byte at a time. A gap of exactly 256 bytes
// (or a multiple) is invisible, so check measured throughput as well.
func qualify() throws {
    let sdr = try RTLSDRDevice()
    defer { sdr.close() }
    print("Short hardware checks on \(sdr.info.displayName)")
    try sdr.setCenterFrequency(100_000_000)
    try sdr.setPPMCorrection(5)
    try sdr.setPPMCorrection(0)
    try sdr.setDirectSampling(.qBranch)
    try sdr.setCenterFrequency(10_000_000)
    try sdr.setDirectSampling(.off)
    try check(abs(Int(sdr.centerFrequencyHz) - 100_000_000) < 1000, "RF restoration")
    try sdr.setTestMode(true)
    for rate: UInt32 in [288_000, 1_200_000, 2_048_000, 2_400_000] {
        try sdr.setSampleRate(rate)
        try sdr.resetBuffer()
        var next: UInt8?
        var gaps = 0
        var bytes = 0
        let start = ProcessInfo.processInfo.systemUptime
        let stop = DispatchWorkItem { sdr.cancelAsync() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 3, execute: stop)
        defer { stop.cancel() }
        try sdr.readAsync(bufferCount: 16, bufferLength: 16_384) { buffer, count in
            for i in 0..<count {
                let byte = buffer[i]
                if let next, byte != next {
                    if gaps < 5 { print("Gap at byte \(bytes + i), expected \(next), got \(byte)") }
                    gaps += 1
                }
                next = byte &+ 1
            }
            bytes += count
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        let measured = Double(bytes) / (2 * elapsed)
        print("Target \(rate) S/s, measured \(Int(measured)) S/s, \(gaps) counter discontinuities")
        try check(gaps == 0 && abs(measured / Double(rate) - 1) < 0.05, "stream continuity or throughput")
    }
    try sdr.setTestMode(false)
    for _ in 0..<100 {
        try sdr.resetBuffer()
        var calls = 0
        try sdr.readAsync(bufferCount: 4, bufferLength: 8192) { _, _ in
            calls += 1
            sdr.cancelAsync()
        }
        try check(calls == 1, "callback after cancellation")
    }
    sdr.close()
    print("100 stream/cancel cycles passed")
    for i in 0..<20 {
        let dev = try RTLSDRDevice()
        defer { dev.close() }
        try dev.setCenterFrequency(1090_000_000)
        try dev.resetBuffer()
        let done = DispatchSemaphore(value: 0)
        var started = false
        try dev.readAsync(bufferCount: 8, bufferLength: 8192) { _, _ in
            guard !started else { return }
            started = true
            if i.isMultiple(of: 2) {
                dev.close()
                done.signal()
            } else {
                DispatchQueue.global().async {
                    dev.close()
                    done.signal()
                }
            }
        }
        try check(done.wait(timeout: .now() + 2) == .success, "close did not return")
        do {
            _ = try dev.readSync(count: 512)
            throw RTLSDRError.protocolViolation("read accepted after close")
        } catch RTLSDRError.closed {}
    }
    print("20 reopen/stream/close cycles passed (callback and concurrent close)")
}

// Interactive, opt-in only. Never reuse a descriptor across a USB reattachment.
func qualifyHotplug() throws {
    guard let info = RTLSDRDevice.enumerateDevices().first else { throw RTLSDRError.deviceNotFound }
    let mismatch = RTLSDRDeviceInfo(index: info.index, locationID: info.locationID,
                                    vendorID: info.vendorID, productID: info.productID,
                                    serial: info.serial + "-mismatch")
    do {
        let unexpected = try RTLSDRDevice(info: mismatch)
        unexpected.close()
        throw RTLSDRError.protocolViolation("mismatched serial accepted")
    } catch RTLSDRError.deviceNotFound {}
    print("Mismatched serial rejected.")
    let original = try RTLSDRDevice(info: info)
    defer { original.close() }
    try original.setCenterFrequency(1090_000_000)
    try original.resetBuffer()
    var bytes = 0
    do {
        try original.readAsync { _, count in
            if bytes == 0 { print("Streaming at 2.048 MS/s. Unplug the receiver now.") }
            bytes += count
        }
        throw RTLSDRError.protocolViolation("unexpected clean stream termination")
    } catch let error as RTLSDRError {
        if case .protocolViolation = error { throw error }
        // IOKit can deliver the failed transfer before the registry entry disappears.
        let limit = ProcessInfo.processInfo.systemUptime + 2
        while RTLSDRDevice.enumerateDevices().contains(info) {
            guard ProcessInfo.processInfo.systemUptime < limit else { throw error }
            Thread.sleep(forTimeInterval: 0.05)
        }
        try check(bytes > 0, "no stream before disconnect")
        print("Read ended after \(bytes) bytes with \(error)")
    }
    original.close()
    print("Closed. Reconnect the same receiver to the same port.")
    let deadline = ProcessInfo.processInfo.systemUptime + 180
    while ProcessInfo.processInfo.systemUptime < deadline {
        if let fresh = RTLSDRDevice.enumerateDevices().first(where: {
            $0.locationID == info.locationID && $0.vendorID == info.vendorID &&
            $0.productID == info.productID && $0.serial == info.serial
        }) {
            do {
                let stale = try RTLSDRDevice(info: info)
                stale.close()
                throw RTLSDRError.protocolViolation("stale device descriptor accepted")
            } catch RTLSDRError.deviceNotFound {}
            let reopened = try RTLSDRDevice(info: fresh)
            defer { reopened.close() }
            try reopened.setCenterFrequency(1090_000_000)
            try reopened.resetBuffer()
            var received = 0
            try reopened.readAsync { _, count in
                received += count
                if received >= 4_096_000 { reopened.cancelAsync() }
            }
            try check(received >= 4_096_000, "short stream after reconnect")
            print("Stale descriptor rejected. Reopened and received \(received) bytes.")
            return
        }
        Thread.sleep(forTimeInterval: 0.25)
    }
    throw RTLSDRError.timeout
}
