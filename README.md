# SwiftRTLSDR

SwiftRTLSDR is a native macOS driver for RTL2832U-based software-defined radios, written in Swift and IOKit, with an optional librtlsdr-compatible C interface.

For a native app targeting macOS 13 or later, add the `SwiftRTLSDR` Swift Package Manager product to your target. Use `RTLSDRDevice` to discover receivers, tune a frequency, adjust gain, and stream I/Q samples. The driver communicates directly with USB devices through IOKit and requires neither `libusb` nor `librtlsdr`.

If your receiver code already calls `rtlsdr_*` functions, the optional [C interface](#optional-c-interface-crtlsdr) exposes the same driver through `rtl-sdr.h`.

## Supported Hardware
- **Demodulator:** Realtek RTL2832U / RTL2838UHIDIR (`0x0BDA:0x2832`, `0x0BDA:0x2838`, plus common OEM VID/PIDs)
- **Tuners:**
  - Rafael Micro **R820T / R820T2 / R860** (Nooelec NESDR SMArt v4/v5, RTL-SDR Blog v3, generic dongles)
  - Rafael Micro **R828D** (including RTL-SDR Blog V4 HF upconverter & notch filter switching)
- **Features:** Frequency tuning, sample rate control (`225,001–300,000 S/s` and `900,001–3,200,000 S/s`), dynamic IF bandwidth (`setTunerBandwidth`), automatic and LNA-first manual gain, per-stage LNA/Mixer/VGA gain (`setStageGains`), PLL fractional-N dithering (`setDithering`), digital AGC, PPM correction, direct sampling (I/Q branch), bias-tee GPIO, sync bulk reads, and queued async bulk streaming with thread-safe cancellation.

### HD Radio reception

With an R820T-family tuner, set the sample rate to 1,488,375 S/s and leave tuner bandwidth on automatic for NRSC-5 CU8 input. This selects a 2 MHz intermediate frequency and filter settings tested on the Nooelec SMArt v5. An explicit bandwidth of 1,488,375 Hz selects the same profile. Other bandwidths and R828D boards retain their existing filters. See [HD reception results](RELEASE.md#hd-radio-reception).

## Swift Usage
```swift
import SwiftRTLSDR

let devices = RTLSDRDevice.enumerateDevices()
let sdr = try RTLSDRDevice(index: 0)
defer { sdr.close() }

try sdr.setSampleRate(2_000_000)
try sdr.setCenterFrequency(1_090_000_000)
try sdr.setStageGains(lna: 15, mixer: 15, vga: 8)
try sdr.resetBuffer()

try sdr.readAsync(bufferCount: 16, bufferLength: 32_768) { bytes, length in
    // Process raw interleaved uint8 I/Q pairs
}
```

Run this blocking read on a worker thread. The buffer is valid only during each callback. To stop, call `cancelAsync()` from the callback or another thread. Sandboxed apps need the `com.apple.security.device.usb` entitlement.

## Gain controls

- **Swift** supports `.automatic`, `.manual(tenthsDB:)` and explicit stage codes via `setStageGains(lna:mixer:vga:)`. The `supportedGainsTenthsDB` property lists estimates from the native LNA-first model. A target of 496 now rounds to the nearest modeled setting. To preserve the former maximum setting, use the stage codes in the example above.
- **C** retains the conventional 29 targets through `rtlsdr_get_tuner_gains`. A manual request of 496 still selects maximum LNA and mixer with VGA at code 8.

See [hardware references and gain provenance](PROVENANCE.md) for the model, measurement limits and compatibility decisions.

## Optional C interface (`CRTLSDR`)

Add `.product(name: "CRTLSDR", package: "swift-rtlsdr")` to your target, include `<rtl-sdr.h>` in your C or C++ source, and rebuild against the package.

The interface exports all 37 librtlsdr 2.0.3 entry points and two extensions. Hardware-specific limitations are listed in the [release notes](RELEASE.md). The SwiftRTLSDRCompat product builds a separate dynamic library. Check the [public header](Sources/CRTLSDR/include/rtl-sdr.h) for the available functions. The package does not replace `librtlsdr.dylib` in prebuilt applications.

## Building & Testing

See the [1.0 release notes](RELEASE.md) for compatibility limits, callback ownership and hardware test instructions.

```bash
swift test
swift run rtlsdr-probe
```

## License
Apache License, Version 2.0 — see [LICENSE](LICENSE) and [NOTICE](NOTICE).
