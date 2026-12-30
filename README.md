# SwiftRTLSDR

A permissive (**Apache-2.0**), native macOS **Swift + IOKit** driver for RTL2832U-based SDRs (R820T, R820T2, R860, and R828D / RTL-SDR Blog V4) — with **zero `libusb` and zero GPL `librtlsdr` dependencies**.

Includes both an idiomatic Swift API (`SwiftRTLSDR`) and a drop-in C ABI compatibility layer (`CRTLSDR` / `rtl-sdr.h`) so existing C/C++/Swift DSP code can swap out `librtlsdr` without rewriting receiver logic.

## Why?
- **No GPL:** Licensed under Apache-2.0, compatible with MIT, BSD, commercial software, and the Mac App Store.
- **No `libusb`:** Talks directly to macOS IOKit (`IOUSBLib`) for vendor control transfers, synchronous bulk reads, and queued multi-buffer asynchronous bulk streaming (`ReadPipeAsync` on a dedicated `CFRunLoop`).
- **Mac App Sandbox friendly:** Works inside the App Sandbox with `com.apple.security.device.usb = true` (no DriverKit `dext` required).

## Supported Hardware
- **Demodulator:** Realtek RTL2832U / RTL2838UHIDIR (`0x0BDA:0x2832`, `0x0BDA:0x2838`, plus common OEM VID/PIDs)
- **Tuners:**
  - Rafael Micro **R820T / R820T2 / R860** (Nooelec NESDR SMArt v4/v5, RTL-SDR Blog v3, generic dongles)
  - Rafael Micro **R828D** (including RTL-SDR Blog V4 HF upconverter & notch filter switching)
- **Features:** Frequency tuning, sample rate control (`225–300 kS/s` and `900–3200 kS/s`), dynamic IF bandwidth (`setTunerBandwidth`), auto & LNA-first manual 29-step gain, per-stage LNA/Mixer/VGA gain (`setStageGains`), PLL fractional-N dithering (`setDithering`), digital AGC, PPM correction, direct sampling (I/Q branch), bias-tee GPIO, sync bulk reads, and queued async bulk streaming with thread-safe cancellation.

## Swift Usage
```swift
import SwiftRTLSDR

let devices = RTLSDRDevice.enumerateDevices()
let sdr = try RTLSDRDevice(index: 0)
defer { sdr.close() }

try sdr.setSampleRate(2_000_000)
try sdr.setCenterFrequency(1_090_000_000)
try sdr.setGainMode(.manual(tenthsDB: 496))
try sdr.resetBuffer()

try sdr.readAsync(bufferCount: 16, bufferLength: 32_768) { bytes, length in
    // Process raw interleaved uint8 I/Q pairs
}
```

## Drop-In C ABI (`CRTLSDR`)
Add `.product(name: "CRTLSDR", package: "swift-rtlsdr")` to a C/C++ or Swift target and `#include <rtl-sdr.h>`. All common `rtlsdr_*` functions (`rtlsdr_open`, `rtlsdr_set_center_freq`, `rtlsdr_set_sample_rate`, `rtlsdr_read_sync`, `rtlsdr_read_async`, `rtlsdr_cancel_async`, etc.) are exported with standard C linkage.

## Building & Testing
```bash
swift test
swift run rtlsdr-probe
```

## License
Apache License, Version 2.0 — see [LICENSE](LICENSE) and [NOTICE](NOTICE).
