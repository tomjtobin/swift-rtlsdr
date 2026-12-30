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

## Configuration and reconnects

Opening a device checks the selected location, supported vendor and product IDs, and serial and registry entry ID when available. After a disconnect, close the old handle, enumerate again and open the new descriptor. Even the same receiver on the same port gets a new registry entry.

A failed tuning change preserves the last committed settings. After a partial write the driver cancels any active stream and rebuilds the previous configuration before the next operation. Wait for the reader to return, retry the setting, reset the buffer and restart streaming. Recovery can itself fail if the PLL remains unlocked or USB is unavailable. Close and reopen in that case. Invalid frequencies and unrepresentable rates are rejected before programming. Close clears bias pins enabled through the handle.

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

For the separate interactive test, run `.build/release/rtlsdr-probe --hotplug`. Wait for the first buffer prompt, unplug the receiver, wait five seconds and reconnect on the same port. The probe waits up to three minutes for reattachment after the read terminates. A pass requires an interrupted read, rejection of the original descriptor, a fresh open, a 1090 MHz tune and at least 4,096,000 bytes from the new stream.

To repeat the gain measurement on Apple Silicon, close other receiver clients and run each executable separately. Homebrew librtlsdr is needed only for comparison.

```sh
clang -ISources/CRTLSDR/include Tests/Compatibility/gain-sweep.c -L.build/release -lSwiftRTLSDRCompat -Wl,-rpath,"$PWD/.build/release" -o .build/sweep-swift
clang -I/opt/homebrew/include Tests/Compatibility/gain-sweep.c -L/opt/homebrew/lib -lrtlsdr -o .build/sweep-homebrew
.build/sweep-swift > .build/swift.csv
.build/sweep-homebrew > .build/homebrew.csv
```

## Evidence and remaining qualification

On an Apple Silicon Mac with a Nooelec NESDR SMArt v5, short runs showed zero observed counter discontinuities at 288 kS/s and 1.2, 2.048 and 2.4 MS/s. Each run included 100 stream/cancel cycles and 20 reopen/close cycles across callback and concurrent teardown. The signed sandbox probe and C and C++ hardware clients passed. EEPROM write coverage uses a mock only.

Additional checks on a Nooelec NESDR SMArt v5 with revision `9153a91` found one early counter discontinuity at byte 3,760 at 1.2 MS/s. Two full reruns passed. A separate one-second comparison at 288,000, 1,200,000, 1,488,375, 2,000,000, 2,048,000, 2,083,334 and 2,400,000 S/s observed no counter gaps with either driver.

Before the HD filter change, the [gain sweep](Tests/Compatibility/nooelec-v5.csv) used the same receiver and antenna sequentially, Swift first and Homebrew librtlsdr second. Input was live RF of unknown power. At each of the 29 ascending C gain settings the test reset the buffer, discarded two 65,536-byte reads and measured the third. RMS is per byte about 127.5. Span is maximum minus minimum. Clipping counts samples at 0 or 255. No I/Q or audio was saved.

At gain 496, KDFC at 90.3 MHz and 1,488,375 S/s measured 14.91 versus 47.25 RMS counts. At 1090 MHz and 2.4 MS/s the values were 3.73 and 3.79. Two 15-second windows per driver in Swift, Homebrew, Homebrew, Swift order yielded 8, 9, 6 and 1 valid DF17 frames respectively. Traffic varied between windows. These measurements cannot establish calibrated sensitivity or a universal gain correction.

After the configuration and USB identity changes, all 25 tests passed in release and strict concurrency builds. Short qualification measured 285,965, 1,197,044, 2,045,083 and 2,396,901 S/s with zero observed gaps. The 100 cancellations, 20 reopen cycles, both hardware clients and the signed sandbox check passed.

A [second sweep](Tests/Compatibility/nooelec-v5-repeat.csv) after the fixes measured 26.13 versus 92.53 RMS counts on KDFC at 496. Homebrew clipped 13,750 of 65,536 bytes. At 1090 MHz the readings were 16.30 and 16.66. ADC level alone is a poor proxy for decode quality.

Before the HD filter change, in sequential 14-second muted KDFC trials using the same ADSBMap decoder, Homebrew reached HD1 stereo in three of three trials. Swift reached FM stereo and RDS. Two default Swift trials and trials with 2.0 and 2.4 MHz tuner bandwidth did not reach HD1 audio. Of five explicit Swift stage settings (LNA/mixer/VGA 10/10/8, 12/12/8, 8/12/10, 13/13/8 and 14/14/8), only 12/12/8 reached digital stereo and fell back twice. Keep the existing gain mapping until controlled measurements establish a reliable improvement.

The Nooelec NESDR SMArt v5 passed one physical unplug and reconnect cycle with `--hotplug`. The probe rejected a mismatched serial before opening. At 2.048 MS/s the read ended with `disconnected` after 880,017,408 bytes. The probe closed the old handle, rejected the stale descriptor after reattachment, opened the freshly enumerated receiver, tuned to 1090 MHz and received 4,194,304 bytes before exiting successfully.

Before tagging 1.0, record the deferred 24-hour 2.048 MS/s soak, memory and CPU trends, extended cycling, and comparative sensitivity and decoding against librtlsdr. Verify conventional R828D and Blog V4 hardware separately. The sandbox check does not establish App Store approval. See [PROVENANCE.md](PROVENANCE.md) and [NOTICE](NOTICE) for the register references and gain model. A commercial distribution review should independently verify source provenance and downstream licenses.


## HD Radio reception

The R820T family now uses a 2 MHz IF for the 1,488,375 Hz bandwidth selected by NRSC-5 CU8 reception. The driver programs R10 with 0x0b under mask 0x1f and R11 with 0x8a under mask 0xef. These values came from live receiver experiments. See the [R820T2 register description, pages 7–8](https://www.rtl-sdr.com/wp-content/uploads/2016/12/R820T2_Register_Description.pdf#page=7) for the filter controls. Tuning and preflight validation share the same profile. Switching profiles updates both the tuner local oscillator and demodulator IF.

On a Nooelec NESDR SMArt v5, tests varied tracking codes 0x24, 0x34 and 0x44, LNA and mixer stages, filter codes and IF. The tracking changes alone made little difference in the sampled settings. A 2.3 MHz IF with 0x0f/0x8f failed to acquire 96.5 in 13 seconds. The 2 MHz profile acquired both stations with the original tracking and gain algorithms. No station-specific overrides are used.

Each trial used one receiver, a muted ADSBMap helper and the same NRSC-5 decoder. The measurement starts at helper launch. HD1 time is the sum of intervals between HD1 selection and FM fallback or trial end. A fallback counts a switch back to analog after HD1 acquisition. Live signal conditions and automatically selected gains can vary across sequential trials.

| Configuration | Station | Trial | First HD1 | Time on HD1 | FM fallbacks |
| --- | --- | ---: | ---: | ---: | ---: |
| Previous Swift profile | 96.5 | 15 s | 10.91 s | 1.47 s | 2 |
| Previous Swift profile | KDFC 90.3 | 15 s | None | 0 s | 0 |
| Homebrew reference, original gain search | 96.5 | 15 s | 5.34 s | 9.66 s | 0 |
| Homebrew reference, original gain search | KDFC 90.3 | 15 s | 3.88 s | 11.12 s | 0 |
| New IF, original gain search | 96.5 | 30 s | 4.85 s | 25.15 s | 0 |
| New IF, original gain search | KDFC 90.3 | 30 s | 4.64 s | 5.66 s | 1 |
| New IF, revised ADSBMap gain search | 96.5 | 60 s | 3.91 s | 56.09 s | 0 |
| New IF, revised ADSBMap gain search | KDFC 90.3 | 60 s | 3.91 s | 56.09 s | 0 |

The 30-second KDFC trial selected the highest gain and lost sync. The updated ADSBMap helper flushes the FIFO after each candidate gain, discards a settling block and chooses the highest gain with a measured peak-to-peak byte span below 72 instead of 128. The 60-second tests used the signed helper with volume zero. Neither reported a sync loss. The driver's gain mapping is unchanged. Other clients using the driver will need to manage their own gain selection.

A second comparison used the revised gain search on both drivers. ADSBMap's `Radio/test-hd-hold.py` ran 96.5 then 90.3 MHz without reopening the handle, 25 seconds per station. Homebrew librtlsdr 2.0.3 ran first. Both produced nonzero decoded peaks on both stations.

| Driver | Station | First HD1 | Time on HD1 | FM fallbacks | Sync losses |
| --- | --- | ---: | ---: | ---: | ---: |
| Homebrew | 96.5 | 5.05 s | 19.95 s | 0 | 0 |
| Homebrew | KDFC 90.3 | 3.01 s | 21.70 s | 1 | 1 |
| SwiftRTLSDR | 96.5 | 3.78 s | 21.22 s | 0 | 0 |
| SwiftRTLSDR | KDFC 90.3 | 3.23 s | 21.77 s | 0 | 0 |

The Swift build passed the zero-loss check in this short comparison. These trials do not establish long-term reliability or an advantage over librtlsdr across other stations, tuners or reception conditions.

## IF selection experiments

### HD Radio at two intermediate frequencies

[Trial measurements](Tests/Compatibility/nooelec-v5-hd-if.csv) use one NESDR SMArt v5, its existing antenna, muted ADSBMap reception, and 1,488,375 S/s. Receiver trials were sequential. A temporary SwiftRTLSDR build varied the tuner and demodulator IF together. Only measurements were saved. The first eight 18-second trials kept R10/R11 at 0x0b/0x8a and used the app's gain search, reversing the order per station on the second pass.

| MHz | IF | Acquisitions | Time to first HD1 | FM fallbacks after acquisition |
| --- | --- | --- | --- | --- |
| 96.5 | 1.525 MHz | 0/2 | None | N/A |
| 96.5 | 2 MHz | 2/2 | 4.95 s, 4.22 s | 0 |
| 90.3 | 1.525 MHz | 2/2 | 3.64 s, 4.39 s | 0 |
| 90.3 | 2 MHz | 2/2 | 3.90 s, 4.06 s | 0 |

On 96.5 the gain search selected 229 and 280 at 1.525 MHz and 157 both times at 2 MHz. Holding the label at 157 for 13 seconds per IF produced lock on both (4.72 s and 3.52 s respectively). At 1.525 MHz changing the high-pass control to 0x8f also yielded lock with fixed gains on both stations. With the same 0x8f change and the app gain search, separate 16-second trials acquired HD1 in 4.66 s at 96.5 and 4.13 s at KDFC. Neither showed a fallback. These results depend on gain and passband placement. The comparison does not reproduce another driver's complete tuner configuration.

### Selecting a profile

[Offset sweeps](Tests/Compatibility/nooelec-v5-offsets.csv) used 2.4 MS/s at stepped tuner centers, with positive offset meaning the carrier was above the tuner center. Each point discarded two 32,768-byte blocks and then measured at least 45 ms on 162.4 MHz or 30 ms on 96.5 MHz. A 2,048-point Hann-windowed FFT measured mean power per bin within 8.5 kHz or 95 kHz of the respective carriers. Each sweep is relative to its strongest point. Inputs include interference and noise. These are short over-the-air measurements, not laboratory transfer functions.

The selector keeps register pairs and IF together. With the 2 MHz profile the 96.5 MHz scan signal at +300 kHz was within 1 dB of the peak and the 162.4 MHz signal at +400 kHz was within 1.1 dB. Both offsets cover the app's off-center scan and weather use. The 1.40–1.50 MHz range is a conservative engineering choice around the tested HD rate. At larger positive offsets the same profile dropped sharply on the VHF sweep. The original wider profiles remain in place for DAB, UAT, marine and ADS-B.

For 1090 MHz the original 3.57 MHz profile and a candidate 2.25 MHz profile (0x06/0x8f) ran in original, candidate, candidate, original order at 2.4 MS/s. Eight-second windows at gain 496 yielded 1, 0, 0 and 8 CRC-valid DF17 frames. Fifteen-second windows with the app's adaptive gain yielded 3, 0, 0 and 0. The count includes frames accepted after decoder correction. Traffic was too sparse for a sensitivity estimate. At 162 MHz, four five-second AIS windows at 288 kS/s and gain 402 yielded 5, 7, 6 and 3 messages with the existing 2.30 MHz profile outside and the 2 MHz profile inside. This small difference does not justify changing the shared AIS/APRS preset.

### Scan gain and receiver coverage

The FM scanner uses hardware gain control at 1.2 MS/s. HD playback uses its own gain search. Extending the HD profile to scanning put 160,305 and 166,397 of 1,212,416 bytes at the ADC rails on 96.5 MHz (offset +300 kHz). Both original runs had zero rail bytes. A band scan using the same detector flagged 31 candidates with the extended profile and 18 with the original. Only the extended scan found 96.5 in that pass. These are candidates, not verified stations. The shared 1.2 MS/s default retains the original IF to avoid introducing clipping.

Run `.build/release/rtlsdr-probe --survey` on an idle receiver. It opens each target independently with hardware gain control, discards two blocks and measures 524,288 bytes. The reported center frequency is the PLL calculation. RMS is relative to 127.5 per input byte. Rail counts include both 0 and 255. The probe exercises tuning and transport only. Its AGC readings do not describe the application's manually selected playback gain. The [Nooelec data sheet](https://www.nooelec.com/store/downloads/dl/file/id/111/product/249/nesdr_smart_rtl_sdr_v5_datasheet_revision_1.pdf#page=2) specifies 1,750 MHz as the upper quadrature limit.

A five-frequency spot check confirmed that no single scan filter removed the gain issue. For example, 1.525 MHz with 0x0b/0x8f found 96.5 but missed 98.9. At 88.5 every preset tested had over 50,000 rail bytes out of 131,072. A future scan comparison should control gain on each station before comparing candidate counts.

[Survey results](Tests/Compatibility/nooelec-v5-survey.csv) cover 15 successful tunes and reads including 1,575.42, 1,691 and 1,750 MHz. The upper-band samples establish PLL lock and USB transfer only. Separate short decoder checks returned AIS and DF17 messages. No APRS frames were observed in three seconds and no UAT frames in 2.5 seconds. There was no service-level DAB, GMRS or marine verification.

The exploratory 1.2 MS/s extension had one counter discontinuity at byte 3,760 during qualification, a position also seen before this work. The final settings passed all four counter rates, 100 cancellations and 20 reopen cycles. The intermittent startup gap remains unexplained.
