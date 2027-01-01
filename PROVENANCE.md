# SwiftRTLSDR provenance and compatibility

This record distinguishes sources named in the project history from references checked during review. The links below help verify behavior. A review link alone does not establish which version, if any, was used when a particular line was written.

## Hardware and USB

| Component | Reference and scope |
| --- | --- |
| RTL2832U demodulator | [Realtek product overview](https://www.realtek.com/Product/Index?id=615&menu_id=357) identifies the USB demodulator. [RTL2832Protocol.swift](Sources/SwiftRTLSDR/RTL2832Protocol.swift) implements USB control requests, register access, the I²C gate and resampling. The overview does not specify the entire initialization sequence. |
| Rafael Micro tuner | [R820T2 register description, v1.3](https://www.rtl-sdr.com/wp-content/uploads/2016/12/R820T2_Register_Description.pdf#page=5) documents LNA, mixer and IF VGA controls in registers 0x05, 0x07 and 0x0C. [R82xxTuner.swift](Sources/SwiftRTLSDR/R82xxTuner.swift) includes the register image, tracking filter choices, calibration and PLL programming. The R820T2 document alone cannot establish behavior on every R860 or R828D board. |
| RTL-SDR Blog V4 | [Board design notes](https://www.rtl-sdr.com/rtl-sdr-blog-v4-dongle-initial-release/) describe the R828D, HF upconverter and switched filters. The driver selects board-specific behavior using the USB manufacturer and product strings. |
| macOS USB | [CIOKitUSB](Sources/CIOKitUSB/ciokit_usb.c) uses the macOS SDK's IOKit/usb/IOUSBLib.h interfaces for discovery, control and bulk transfers. The Swift package has no libusb or librtlsdr dependency. |

[NOTICE](NOTICE) records cross-checks against public vendor documentation and [rtlsdr-nusb](https://github.com/bastibl/rtlsdr-nusb), an Apache-2.0 Rust driver. Its [acknowledgment](https://github.com/bastibl/rtlsdr-nusb/blob/0ae3d6ef3e0d5178f0d8740d8b3714a39ac80ed6/README.md#acknowledgment-and-license) credits [webrtlsdr](https://github.com/jtarrio/webrtlsdr). That revision is a review snapshot. The original revision consulted and the source of every initialization byte, filter coefficient and calibration threshold are unrecorded.

## Gain controls

### Native Swift

The native driver supports automatic gain, a manual target in tenths of a dB, and explicit LNA, mixer and VGA codes from 0 through 15. Manual allocation increases the LNA first, then the mixer, with VGA fixed at code 8. This allocation policy is a driver choice.

The stage estimates in [R82xxTuner.swift](Sources/SwiftRTLSDR/R82xxTuner.swift) appear in the history of [LNA-first allocation](https://github.com/tomjtobin/swift-rtlsdr/commit/f381e6b) and [stage controls](https://github.com/tomjtobin/swift-rtlsdr/commit/40f32fe). The repository has no calibration dataset for these arrays or the estimated 3.5 dB VGA increment. Actual gain varies with hardware and frequency.

`supportedGainsTenthsDB` enumerates distinct estimates from this model. Manual requests round to available settings and saturate at the endpoints. `currentGainTenthsDB` reports the requested manual target, an estimate for explicit codes, or zero for automatic gain. It does not measure RF gain.

### C compatibility

The 29 nominal R82xx targets first appeared in [the initial SwiftRTLSDR revision](https://github.com/tomjtobin/swift-rtlsdr/commit/290fc25). They match [Osmocom's advertised gain list](https://github.com/osmocom/rtl-sdr/blob/797f8143266d983c56d8f35d2d442527529dd8a5/src/librtlsdr.c#L903-L916). The list now lives in [CRTLSDRShim](Sources/CRTLSDRShim/CRTLSDRShim.swift) so existing clients can populate gain menus and reuse saved settings.

Steve Markgraf's [2012 R820T measurements](https://steve-m.de/projects/rtl-sdr/gain_measurement/r820t/) cover individual stages. [Osmocom's tuner implementation](https://github.com/osmocom/rtl-sdr/blob/797f8143266d983c56d8f35d2d442527529dd8a5/src/tuner_r82xx.c#L921-L976) describes the measurement setup and alternates LNA and mixer increments. These measurements provide historical context for the C values. They do not validate SwiftRTLSDR's stage estimates or prescribe exactly 29 settings.

The C shim maps the 29 legacy targets proportionally by step index onto the native LNA-first ladder (`0..540` tenths-dB, VGA 8) and reports the requested C target on manual readback. This preserves the range of the control. ADC amplitude and sensitivity can differ substantially at the same advertised setting. See [receiver measurements](RELEASE.md#evidence-and-remaining-qualification).

## Interface boundary

The optional [C header](Sources/CRTLSDR/include/rtl-sdr.h) follows the [Osmocom public API](https://github.com/osmocom/rtl-sdr/blob/797f8143266d983c56d8f35d2d442527529dd8a5/include/rtl-sdr.h) for interoperability, including names, units, opaque handles and callback signatures. Stage gain and dithering controls are extensions. Applications should rebuild against this package and check return codes for unsupported operations.

SwiftRTLSDR is distributed under [Apache-2.0](LICENSE). Osmocom's linked sources carry GPL-2.0-or-later notices. When adding or adapting material, record the exact revision, relevant files, terms, required notices and changes. For new measurements, record board, tuner, frequency, input level, equipment, procedure and raw results.

## IF selection experiments

The bandwidth selector uses the existing SwiftRTLSDR register pairs from revision `c2d0f61` and ranges chosen from hardware trials on a Nooelec NESDR SMArt v5. The 1.525 MHz comparison point came from a prior review of librtlsdr behavior. The Swift implementation uses no imported filter table, code or calculation from that driver. The selection logic and the survey use SwiftRTLSDR and the macOS SDK. The standalone spectral measurements used Accelerate and the Swift driver. The HD trials used a separate NRSC-5 receiver and decoder test client; any downstream client's dependency licenses remain a separate distribution consideration.

See [methods and measurements](RELEASE.md#if-selection-experiments). Input power was unknown and varied over time. Results are receiver observations, not a calibrated characterization of every R82xx board.
