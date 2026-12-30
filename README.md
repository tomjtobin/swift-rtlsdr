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

### IF and tuner bandwidth

Leave tuner bandwidth on automatic to follow the sample rate. An explicit bandwidth overrides the rate until you call `setTunerBandwidth(0)`. For R820T-family tuners the driver chooses a filter and intermediate frequency (IF) together, based on the window you request.

| Requested bandwidth | IF | Examples at automatic bandwidth |
| --- | ---: | --- |
| Below 600 kHz | 2.30 MHz | AIS and APRS at 288 kS/s |
| 600 kHz to below 1.40 MHz | 3.57 MHz | FM scan, weather and GMRS at 1.2 MS/s |
| 1.40 through 1.50 MHz | 2.00 MHz | HD Radio and FM playback at 1,488,375 S/s |
| Above 1.50 MHz | 3.57 MHz | DAB at 2.048 MS/s, UAT at 2,083,334 S/s, marine and ADS-B at 2.4 MS/s |

These are hardware presets, not measured bandwidth guarantees. The R828D retains its previous settings. Direct sampling bypasses the tuner. See [live IF comparisons](RELEASE.md#if-selection-experiments) for limitations. Run `.build/release/rtlsdr-probe --survey` with an idle receiver to check tuning and raw I/Q reads across the application modes.

### Explicit receiver profiles

Use `setIFProfile` when a client needs a particular IF while keeping the
sample rate fixed. On R820T-family tuners the supported profiles are
`.low` (1.525 MHz), `.medium` (2 MHz), `.narrow` (2.3 MHz) and `.wide`
(3.57 MHz). Low and medium share filter coefficients. Narrow uses the
288 kS/s filter and wide uses the 2.4 MS/s filter. The actual output sample
rate is unchanged. The driver updates the filter, tuner LO and digital
downconverter together. Explicit profiles persist across retunes and sample
rate changes. An explicit bandwidth clears the profile and vice versa.
`.automatic` restores sample-rate tracking. Direct sampling temporarily
bypasses the tuner. R828D accepts automatic selection only.

```swift
try device.setIFProfile(.medium)
try device.setStageGains(lna: 10, mixer: 2, vga: 8)
let frequency = device.intermediateFrequencyHz
let codes = device.stageGains
let iq = try device.readSync(count: 32768)
let levels = iq.withUnsafeBufferPointer { SignalMeasurement($0) }
try device.setGainMode(.automatic)
try device.setIFProfile(.automatic)
```

Readback describes committed settings. Hardware AGC and direct sampling
return no fixed stage codes. Signal measurements use interleaved unsigned
I/Q, report span and RMS around 127.5 in ADC counts, and count bytes at
0 or 255. Empty and incomplete pairs are rejected. These measurements
cannot establish antenna power or exclude overload upstream of the ADC.

The C header defines `SWIFT_RTLSDR_PROFILES`. Use
`swift_rtlsdr_set_if_profile` with the IF in Hz or zero for automatic,
`swift_rtlsdr_get_if`, `swift_rtlsdr_get_stages`, and
`swift_rtlsdr_measure` with buffers already owned by the caller.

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
