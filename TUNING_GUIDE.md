# Receiver Tuning & Adaptive Gain Guide

Building a reliable SDR receiver in a real RF environment — especially indoors or near FM broadcast, pager, or cellular towers — requires more than tuning a frequency and turning on automatic gain control. This guide explains how to combine SwiftRTLSDR's front-end primitives (`IFProfile`, `setStageGains`, `setHybridGain`, `readLiveLNAGain`, and `SignalMeasurement`) into clean, goal-driven tuning loops.

The register-level details below target **Rafael Micro R820T / R820T2 / R860** tuners (`device.tunerKind == .r820t`). For R828D hardware, fall back to `.automatic` or `.manual(tenthsDB:)` and automatic IF bandwidth.

---

## 1. Understand the Signal Chain (Pre-Filter vs. Post-Filter)

On R820T-family dongles, your signal passes through four distinct stages before reaching the 8-bit ADC:

```text
Antenna
  │
  ▼
[ LNA  (R5, 0..15) ] ◄── Wideband RF detector (R13 threshold; live readback via R3)
  │
  ▼
[ Mixer (R7, 0..15) ] ◄── Wideband RF/IF detector (R14 threshold)
  │
  ▼
[ Analog IF Bandpass Filter (R10/R11 + LO/DDC IF via IFProfile) ]
  │
  ▼
[ IF VGA (R12, 0..15) ] ──► [ RTL2832U 8-bit ADC ] ──► SignalMeasurement (span / RMS / rails)
```

Two failure modes look completely different in I/Q data:

1. **In-band / post-filter overload:** A strong signal inside the IF passband drives the VGA into the 8-bit ADC rails (`0` or `255`). `SignalMeasurement` catches this immediately via `span` and `clippingFraction`.
2. **Out-of-band / pre-filter overload:** A strong nearby FM station, VHF pager, or LTE tower compresses the **LNA or Mixer** *before* the analog IF filter removes it. The ADC never clips — `SignalMeasurement` can look quiet and healthy — yet intermodulation raises the noise floor and weak signals disappear.

Good receiver tuning loops separate those two regimes instead of treating "gain" as a single knob.

---

## 2. Picking a Tuning Strategy by Receiver Class

| Receiver class | Recommended starting strategy | Primary feedback metric |
|---|---|---|
| **Wideband / multi-channel VHF/UHF voice** (marine VHF, weather, GMRS/PMR, airband) | Hybrid AGC: `setHybridGain(lna: nil, mixer: nil, vga: 8, lnaThreshold: 0x31, mixerThreshold: 0x53)` | `SignalMeasurement` rails, channel squelch/SNR |
| **Wideband OFDM broadcast** (DAB/DAB+) | Hybrid AGC with `vga: 9, lnaThreshold: 0x31, mixerThreshold: 0x53` + `setDigitalAGC(true)` | OFDM sync / FIC CRC / SNR |
| **High-dynamic-range digital beside strong analog** (HD Radio / NRSC-5, weak digital signals next to strong carriers) | Matched `IFProfile` + settled manual gain search (`span < 72`) + closed-loop stage trades & IF hopping | MER, BER, packet loss, concealed audio |
| **Narrowband burst / packet** (AIS, APRS, telemetry) | Narrow `IFProfile` (`.narrow` or `.medium`) + either conservative hybrid AGC or fixed LNA/Mixer with VGA-only stepping | CRC-valid frame rate + ADC peak/clipping |
| **Fast wideband pulse** (1090 MHz ADS-B, 978 MHz UAT) | Wide `IFProfile` (`.wide` / `.automatic`) + manual LNA-first ladder stepped slowly by strong-burst fraction | % frames above `-3 dBFS` (target 1–5%) + rail clipping |
| **Fast channel sweep / band scan** | Fixed IF profile + 1–3 step settled manual gain bracket (`SignalMeasurement`) | Pilot/carrier detector + zero-clip guard |

---

## 3. Core Patterns & Code Examples

### Pattern A — Hybrid Hardware AGC (`setHybridGain`)

Stock `.automatic` AGC sets `R13 = 0x53`, `R14 = 0x75`, and fixes `VGA = 11` (`0x0b`), which is roughly **+10.5 dB hotter** at the ADC than manual mode's `VGA = 8`. In urban VHF/FM environments that extra post-filter gain pushes strong channels straight into the 8-bit rails.

`setHybridGain` lets you keep hardware LNA and/or Mixer AGC active while lowering the takeover thresholds (`R13`, `R14`) and holding `VGA` at a cleaner headroom level:

```swift
if device.tunerKind == .r820t {
    // Hardware LNA + Mixer AGC with tighter overload thresholds and VGA = 8
    try device.setHybridGain(
        lna: nil,
        mixer: nil,
        vga: 8,
        lnaThreshold: 0x31,
        mixerThreshold: 0x53
    )
} else {
    try device.setGainMode(.automatic)
}
```

In C (`CRTLSDR`):

```c
#ifdef SWIFT_RTLSDR_HYBRID_AGC
if (rtlsdr_get_tuner_type(dev) == RTLSDR_TUNER_R820T) {
    swift_rtlsdr_set_hybrid_gain(dev, -1, -1, 8, 0x31, 0x53);
} else
#endif
{
    rtlsdr_set_tuner_gain_mode(dev, 0);
}
```

**Threshold tuning notes:**
* Start urban voice and weather receivers at `lnaThreshold: 0x31, mixerThreshold: 0x53, vga: 8`. Increase VGA only when a channel measurement shows a benefit. A higher ADC RMS alone does not establish a better signal.
* On exposed antennas with strong local FM, `lnaThreshold: 0x31` can pull LNA gain down hard enough on weak 2m VHF bands (e.g., 144 MHz packet) to leave ADC RMS below 1 count. For weak narrowband VHF packet receivers, prefer fixed high-LNA staging (`setStageGains`) or a higher threshold (`0x53`) paired with post-filter VGA adaptation.
* For wideband OFDM with digital AGC enabled (such as DAB), `vga: 9` preserves a little extra ADC swing on weak ensembles.
* Avoid overly aggressive thresholds like `lnaThreshold: 0x10` as a default — on quiet bands they back the LNA down far enough to raise the quantization floor.
* You can also run **split hybrid mode** — e.g. `lna: nil, mixer: 8, vga: 8` — to let the hardware wideband detector guard the LNA while keeping Mixer and VGA fixed and predictable.
* Returning to `setGainMode(.automatic)` automatically restores hardware defaults (`R13 = 0x53`, `R14 = 0x75`).

---

#### Exposed antenna spot check (2027-01-01)

One Nooelec NESDR SMArt v5 running driver `78d0b2e` received NOAA
162.400 MHz in three sequential 10-second windows. Median channel SNR was
37 dB in all three. Hybrid VGA 8 and 9 produced RMS 6.22 and 8.67 counts
with zero rail bytes. Stock automatic gain produced RMS 28.09 and 68
rail bytes. Marine VHF and both GMRS clusters also had zero rail bytes
at both hybrid settings. Keep VGA 8 for headroom on this setup.

A separate sweep used automatic LNA and mixer, R13 and R14 both `0x53`,
VGA 8 and digital AGC off. After at least 350 ms of settling, each
frequency was sampled for two seconds.

| MHz | R3 range | Max span | RMS | Rail bytes |
| ---: | ---: | ---: | ---: | ---: |
| 88.5 | 9–11 | 255 | 96.84 | 1,702,913 |
| 90.3 | 7–11 | 132 | 16.26 | 0 |
| 96.5 | 7–11 | 254 | 37.48 | 6 |
| 144.390 | 9–11 | 7 | 0.91 | 0 |
| 156.875 | 6–11 | 91 | 3.90 | 0 |
| 162.000 | 10–11 | 15 | 0.79 | 0 |
| 162.400 | 7–11 | 66 | 8.36 | 0 |
| 462.6375 | 7–10 | 29 | 2.47 | 0 |
| 1090 | 7–10 | 115 | 2.25 | 0 |

Eight of nine frequencies dipped below R3 code 10. Only two showed rail
hits, including 29.4% of bytes at 88.5 MHz. Use low R3 as a prompt to
check signal measurements and decoder performance. This sweep alone
cannot establish compression or a loss of decoded frames.

### Pattern B — Wideband Overload Visibility (`readLiveLNAGain`)

While LNA AGC is active (`lna: nil`), `readLiveLNAGain()` (or `swift_rtlsdr_read_lna_gain`) reads the tuner's live hardware LNA gain code (`R3[3:0]`, `0...15`) over I2C.

* `14...15` indicates a clean RF front end (no wideband compression).
* Lower readings (`6...12`) indicate that strong pre-IF RF energy is triggering the wideband detector and backing off the LNA.

```swift
// Option 1: Live telemetry while running in hybrid AGC mode
let liveLNA = try device.readLiveLNAGain() // 0...15

// Option 2: Startup RF-environment sniff before locking manual stages
try device.setHybridGain(lna: nil, mixer: 8, vga: 8, lnaThreshold: 0x31)
Thread.sleep(forTimeInterval: 0.30) // Hardware LNA AGC slews in ~250–350 ms
let safeLNA = try device.readLiveLNAGain()
let vgaCompensation = min(15, 8 + Int(14 > safeLNA ? (14 - safeLNA) / 2 : 0))
try device.setStageGains(lna: safeLNA, mixer: 8, vga: UInt8(vgaCompensation))
```

**Important caveats:**
* **Settling time:** On R820T2/R860 silicon, the hardware LNA AGC loop takes **~250–350 ms** to slew across codes after a frequency or threshold change. Do not sample `readLiveLNAGain()` after only 10–20 ms and assume it has settled.
* **Pair with `SignalMeasurement`:** `R3` reflects only the pre-IF wideband LNA detector. Strong *in-band* carriers can clip the 8-bit ADC (`> 4%` rail bytes) while `R3` still reads `10–11` at `R13 = 0x53`. Always combine `readLiveLNAGain()` with `SignalMeasurement` (`clippingFraction`/`span`) and decoder health rather than treating `R3 >= 10` as proof of no overload.

---

### Pattern C — Settled Manual Headroom Search (`SignalMeasurement`)

For signals with a large ratio between an in-band carrier and weak subcarriers (such as hybrid analog+digital FM, where digital sidebands sit ~20 dB below the FM carrier), even conservative hardware AGC can clip on a strong local transmitter. A binary search over `supportedGainsTenthsDB` using `SignalMeasurement` finds the highest clean gain in ~5–6 probes (~100 ms):

```swift
func selectHeadroomGain(device: RTLSDRDevice, maxSpan: Int = 72) throws -> Int {
    let gains = device.supportedGainsTenthsDB
    var lo = 0, hi = gains.count - 1
    while lo <= hi {
        let mid = (lo + hi) / 2
        try device.setGainMode(.manual(tenthsDB: gains[mid]))
        try device.resetBuffer()
        // Discard one complete block so the analog stages and USB FIFO settle
        _ = try device.readSync(count: 32_768)
        let block = try device.readSync(count: 32_768)

        guard let m = block.withUnsafeBufferPointer({ SignalMeasurement($0) }) else { break }
        let overloaded = m.span >= maxSpan || m.clippingFraction > 0.001
        if overloaded {
            hi = mid - 1
        } else {
            lo = mid + 1
        }
    }
    let chosen = gains[max(0, hi)]
    try device.setGainMode(.manual(tenthsDB: chosen))
    try device.resetBuffer()
    return chosen
}
```

Why `maxSpan: 72` instead of `200`? Keeping peak-to-peak ADC swing under ~72 counts leaves roughly **11 dB of headroom** below 8-bit full scale, preventing third-order intermodulation from burying weak sidebands before raw samples ever touch `0` or `255`. For constant-envelope or single-carrier FM, a looser target like `maxSpan: 140–160` is fine.

---

### Pattern D — Closed-Loop Stage Trading & IF Hopping

Once streaming, monitor your decoder's own health (BER, MER, CRC error rate, concealed frames) over multi-second windows rather than reacting to single blocks. When ADC levels are not clipping (`clippingFraction == 0`) yet demodulation quality stays poor across two consecutive windows, you have three surgical knobs to A/B test against your baseline score:

1. **Trade LNA for Mixer (`LNA - 1, Mixer + 1`):** Reduces front-end RF compression while keeping total gain roughly constant.
2. **Trade LNA for VGA (`LNA - 1, VGA + 1`):** Moves gain *behind* the analog IF bandpass filter — the most effective adjustment when an adjacent-channel carrier is overloading the front end.
3. **Switch `IFProfile` (e.g., `.medium` 2.0 MHz ↔ `.low` 1.525 MHz):** Shifts the superheterodyne image frequency (`f_target + 2 × IF`) by `950 kHz`. If a strong transmitter happens to sit at `f_target + 4.0 MHz`, moving to `1.525 MHz` moves the image to `f_target + 3.05 MHz` without changing your output sample rate.

```swift
// Inspect committed manual stages and shift one step downstream
if let (lna, mixer, vga) = device.stageGains, lna > 0, vga < 15 {
    try device.setStageGains(lna: lna - 1, mixer: mixer, vga: vga + 1)
}

// Or shift IF to dodge an image at f_target + 2 * IF
let nextIF: IFProfile = (device.ifProfile == .low) ? .medium : .low
try device.setIFProfile(nextIF)
```

Always score each candidate over a fixed evaluation window and **revert to the baseline** if quality does not improve — never chain unverified changes on top of a rejected probe.

---

### Pattern E — Post-Filter VGA Loop & Hardware Anti-Alias FIR for Narrowband Packet Receivers

For bursty narrowband protocols (AIS, APRS, FSK telemetry at `225–300 kS/s`), two things matter: preventing strong adjacent signals from aliasing into the narrow sample rate, and avoiding AGC pumping on packet arrivals.

1. **In-chip anti-alias FIR (`setDemodFIR`, opt-in):** Below `300 kS/s`, the RTL2832U engages its 4:1 prescaler so the 32-tap symmetric hardware FIR runs at `7.2 MHz`. The default `.stock` DVB-T FIR stays wide open past `±350 kHz`, which can let strong adjacent carriers at `±180–350 kHz` alias into `±25–72 kHz`. Calling `setDemodFIR(.automatic)` (or `swift_rtlsdr_set_demod_fir_preset(dev, 0)`) loads a narrow Kaiser low-pass FIR (`K(0.015, 2.5)`) at `<= 300 kS/s` (+16 to +28 dB better out-of-band alias rejection, ~1 dB rolloff at `±72 kHz`) and restores `.stock` above `300 kS/s`. Validate `.automatic` / `.narrow` on your target signal offset before enabling it unconditionally.
2. Select a narrow IF profile (`.narrow` 2.3 MHz or `.medium` 2.0 MHz) and keep PLL dithering enabled (`setDithering(true)`, on by default) to suppress fractional-N spurs.
3. Either fix LNA and Mixer at a measured operating point (e.g., `setStageGains(lna: 14, mixer: 8, vga: 9)`) or put LNA on conservative hardware AGC with fixed Mixer (`setHybridGain(lna: nil, mixer: 8, vga: 9, lnaThreshold: 0x31)`).
4. Adapt **only `VGA`** slowly (every ~5 seconds):
   * Step `VGA` down by 1 immediately if `> 0.5%` of bytes clip near the rails (`<= 1` or `>= 254`).
   * Hold steady whenever valid CRC-checked frames are arriving.
   * Step `VGA` up by 1 only after several consecutive quiet windows with **zero valid frames** and a genuinely low ADC peak (e.g., `peak < 48` around 127.5). A quiet channel alone is not evidence of insufficient gain.

---

### Pattern F — Burst-Aware Adaptation for Pulsed Wideband Signals

On pulsed bands like 1090 MHz ADS-B, average RMS stays low even when nearby aircraft clip the receiver on individual microsecond bursts. Adapt gain over ~3-second windows using two signals:

* **Step down by 1** if either raw ADC rail clipping exceeds `0.5%` *or* more than `5%` of CRC-valid frames exceed `-3 dBFS`.
* **Hold steady** when `1%–5%` of valid frames exceed `-3 dBFS`.
* **Step up by 1** only after 3 consecutive clean, quiet windows (`< 0.05%` ADC rail clipping and `< 1%` loud frames) to prevent gain hunting.

---

## 4. Operational Checklist

* **Flush and settle before measuring:** After any `setCenterFrequency`, `setIFProfile`, `setTunerBandwidth`, or gain change, call `resetBuffer()` and discard at least one `32_768`-byte block before computing `SignalMeasurement` or SNR.
* **Keep `readAsync` callbacks lightweight:** Do not write files, sleep, or perform blocking reconfiguration inside the USB callback. If a tuning loop needs to run a synchronous probe, call `cancelAsync()`, wait for `readAsync` to return, reconfigure, call `resetBuffer()`, and restart streaming.
* **Key cached profiles by device serial (`device.info.serial`):** Individual dongles, antennas, and locations vary significantly. Treat cached gains and IF profiles as **hints**: re-check `SignalMeasurement` on tune and fall back to a fresh search if the RF environment changed.
* **Match `IFProfile` and bandwidth cleanly:** Remember that `setIFProfile(.medium)` persists across `setSampleRate` and `setCenterFrequency` calls until you call `setIFProfile(.automatic)` or an explicit `setTunerBandwidth(...)`. Always reset to `.automatic` when switching between receiver modes on a shared handle.
