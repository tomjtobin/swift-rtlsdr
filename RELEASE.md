# SwiftRTLSDR 1.0 release candidate

The Swift package targets macOS 13 or later. Use the SwiftRTLSDR product for a native receiver. C and C++ clients can use CRTLSDR through SwiftPM or link the SwiftRTLSDRCompat dynamic library built from the same sources. Link only one implementation into a process.

## Compatibility

The public header covers all 37 function names in the Osmocom librtlsdr 2.0.3 header, plus stage gain and dithering controls. Rebuild callers against the supplied header. The dynamic product has its own install name and requires normal macOS embedding and signing.

- Supported tuner families are R820T, R820T2, R860 and R828D. Enumeration by USB ID alone cannot confirm tuner support. E4000 and FC-series tuners are unsupported.
- Offset tuning and E4000 IF gain return -2 for supported devices. Use the R82xx stage gain extension for independent gain controls.
- The RTL clock defaults to 28.8 MHz. The tuner defaults to 16 MHz for conventional R828D boards and 28.8 MHz for Blog V4 and R820T-family boards. A zero RTL clock preserves the current base. A zero tuner clock selects the RTL base. Reported clocks include PPM correction.
- PPM changes retune immediately. Direct sampling stores a separate frequency below the RTL clock. Returning to tuner mode restores the previous RF target, bandwidth, gain and dithering. Direct sampling requires suitable board wiring.
- Only enable GPIO outputs on hardware whose wiring you have verified. EEPROM writes persist across reconnects and may change USB identification. Writes skip identical bytes and verify changed bytes. An interrupted write can be partial.

## Gain migration

Swift manual gain now uses estimated LNA and mixer steps. To retain the former maximum setting, call `setStageGains(lna: 15, mixer: 15, vga: 8)`. The C interface preserves the 29 conventional targets and full-scale readback at 496.

## Streaming contract

Call readAsync on a worker thread. It blocks while processing USB completions on that thread. Each buffer is borrowed until the callback returns. Copy samples before passing them to another queue. Keep callbacks short.

One reader may use the device at a time. Reset the buffer before streaming. The ring defaults to 16 buffers of 262,144 bytes, caps the count at 64, and rejects allocations over 256 MiB.

Cancellation signals the reader to drain outstanding transfers. Wait for the read call to return before starting another. Closing on a different thread waits for the reader. Closing inside the callback defers final release until the callback and queued transfers finish. Avoid waiting inside a callback for a separate thread that is closing the receiver. C handles become invalid on close. Device name pointers remain valid for the process lifetime.

## Reproducing verification

Use full Xcode for XCTest. The first four commands require no receiver.

```sh
swift test -Xswiftc -strict-concurrency=complete -Xswiftc -warnings-as-errors
swift build -Xswiftc -swift-version -Xswiftc 6
swift build -c release
Tests/Compatibility/check.sh
```

Connect one idle receiver and run these checks sequentially. They change volatile tuning and output modes. They do not write EEPROM or enable a bias tee.

```sh
.build/release/rtlsdr-probe
.build/release/rtlsdr-probe --qualify
Tests/Compatibility/check.sh --hardware
Tests/Compatibility/sandbox.sh
```

The sandbox script signs a temporary application bundle with App Sandbox and USB access. The ordinary probe reports signal statistics for local stations. Those readings depend on the antenna and location. The short qualification checks a hardware byte counter for three seconds per rate, with a 5% throughput tolerance. Counter wrap makes losses of exactly 256 bytes or multiples invisible.

## Evidence and remaining qualification

On an Apple Silicon Mac with a Nooelec NESDR SMArt v5, short runs showed zero observed counter discontinuities at 288 kS/s and 1.2, 2.048 and 2.4 MS/s. Each run included 100 stream/cancel cycles and 20 reopen/close cycles across callback and concurrent teardown. The signed sandbox probe and C and C++ hardware clients passed. EEPROM write coverage uses a mock only.

Before tagging 1.0, record the deferred 24-hour 2.048 MS/s soak, memory and CPU trends, extended cycling, physical unplug recovery, and comparative sensitivity and decoding against librtlsdr. Verify conventional R828D and Blog V4 hardware separately. The sandbox check does not establish App Store approval. See [PROVENANCE.md](PROVENANCE.md) and [NOTICE](NOTICE) for the register references and gain model. A commercial distribution review should independently verify source provenance and downstream licenses.
