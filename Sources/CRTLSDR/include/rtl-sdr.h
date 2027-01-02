#ifndef SWIFT_RTLSDR_COMPAT_H
#define SWIFT_RTLSDR_COMPAT_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct rtlsdr_dev rtlsdr_dev_t;

#define SWIFT_RTLSDR_PROFILES 1
#define SWIFT_RTLSDR_HYBRID_AGC 1
#define SWIFT_RTLSDR_DEMOD_FIR 1
// R820T matched IF profiles in Hz: 1525000, 2000000, 2300000, 3570000.
// Zero resumes automatic selection. set_tuner_bandwidth supersedes a profile.
int swift_rtlsdr_set_if_profile(rtlsdr_dev_t *dev, uint32_t hz);
uint32_t swift_rtlsdr_get_if(rtlsdr_dev_t *dev);
int swift_rtlsdr_get_stages(rtlsdr_dev_t *dev, int *lna, int *mixer, int *vga);
// Hybrid per-stage gain: negative lna or mixer enables hardware AGC on that stage (0..15 = manual).
// vga must be 0..15. Negative threshold keeps hardware default (R13=0x53 LNA, R14=0x75 Mixer).
int swift_rtlsdr_set_hybrid_gain(rtlsdr_dev_t *dev, int lna, int mixer, int vga,
                                 int lna_vth, int mix_vth);
// Reads the tuner's live hardware LNA gain code (R3[3:0], 0..15), or -1 on error.
int swift_rtlsdr_read_lna_gain(rtlsdr_dev_t *dev);
// RTL2832U demodulator FIR presets: 0 = automatic (narrow <= 300 kS/s, stock above),
// 1 = stock DVB-T (default), 2 = narrow Kaiser anti-alias.
int swift_rtlsdr_set_demod_fir_preset(rtlsdr_dev_t *dev, int preset);
// Explicit 16 half-symmetric taps (c[0..7] in -128..127, c[8..15] in -2048..2047).
int swift_rtlsdr_set_demod_fir(rtlsdr_dev_t *dev, const int16_t *coeffs, int count);
// Returns span or -1 for invalid IQ. RMS and rail byte count are optional.
int swift_rtlsdr_measure(const uint8_t *iq, uint32_t bytes, double *rms, uint32_t *rails);

enum rtlsdr_tuner {
    RTLSDR_TUNER_UNKNOWN = 0,
    RTLSDR_TUNER_E4000,
    RTLSDR_TUNER_FC0012,
    RTLSDR_TUNER_FC0013,
    RTLSDR_TUNER_FC2580,
    RTLSDR_TUNER_R820T,
    RTLSDR_TUNER_R828D
};

typedef void (*rtlsdr_read_async_cb_t)(unsigned char *buf, uint32_t len, void *ctx);

uint32_t rtlsdr_get_device_count(void);
const char *rtlsdr_get_device_name(uint32_t index);
int rtlsdr_get_device_usb_strings(uint32_t index, char *manufact, char *product, char *serial);

int rtlsdr_open(rtlsdr_dev_t **dev, uint32_t index);
int rtlsdr_close(rtlsdr_dev_t *dev);
int rtlsdr_get_usb_strings(rtlsdr_dev_t *dev, char *manufact, char *product, char *serial);

int rtlsdr_set_center_freq(rtlsdr_dev_t *dev, uint32_t freq);
uint32_t rtlsdr_get_center_freq(rtlsdr_dev_t *dev);

int rtlsdr_set_freq_correction(rtlsdr_dev_t *dev, int ppm);
int rtlsdr_get_freq_correction(rtlsdr_dev_t *dev);

enum rtlsdr_tuner rtlsdr_get_tuner_type(rtlsdr_dev_t *dev);
int rtlsdr_get_tuner_gains(rtlsdr_dev_t *dev, int *gains);
int rtlsdr_set_tuner_gain(rtlsdr_dev_t *dev, int gain);
int rtlsdr_get_tuner_gain(rtlsdr_dev_t *dev);
int rtlsdr_set_tuner_gain_mode(rtlsdr_dev_t *dev, int manual);
int rtlsdr_set_tuner_stage_gains(rtlsdr_dev_t *dev, int lna, int mixer, int vga);
int rtlsdr_set_tuner_bandwidth(rtlsdr_dev_t *dev, uint32_t bw);
int rtlsdr_set_dithering(rtlsdr_dev_t *dev, int dither);

int rtlsdr_set_sample_rate(rtlsdr_dev_t *dev, uint32_t rate);
uint32_t rtlsdr_get_sample_rate(rtlsdr_dev_t *dev);

int rtlsdr_set_agc_mode(rtlsdr_dev_t *dev, int on);
int rtlsdr_set_direct_sampling(rtlsdr_dev_t *dev, int on);
int rtlsdr_set_offset_tuning(rtlsdr_dev_t *dev, int on);
int rtlsdr_get_offset_tuning(rtlsdr_dev_t *dev);
int rtlsdr_set_bias_tee(rtlsdr_dev_t *dev, int on);

int rtlsdr_reset_buffer(rtlsdr_dev_t *dev);
int rtlsdr_read_sync(rtlsdr_dev_t *dev, void *buf, int len, int *n_read);
int rtlsdr_read_async(
    rtlsdr_dev_t *dev,
    rtlsdr_read_async_cb_t cb,
    void *ctx,
    uint32_t buf_num,
    uint32_t buf_len
);
int rtlsdr_get_index_by_serial(const char *serial);
int rtlsdr_get_direct_sampling(rtlsdr_dev_t *dev);
int rtlsdr_set_testmode(rtlsdr_dev_t *dev, int on);
int rtlsdr_set_bias_tee_gpio(rtlsdr_dev_t *dev, int gpio, int on);
int rtlsdr_get_xtal_freq(rtlsdr_dev_t *dev, uint32_t *rtl, uint32_t *tuner);
int rtlsdr_set_xtal_freq(rtlsdr_dev_t *dev, uint32_t rtl, uint32_t tuner);
int rtlsdr_set_tuner_if_gain(rtlsdr_dev_t *dev, int stage, int gain);
int rtlsdr_read_eeprom(rtlsdr_dev_t *dev, uint8_t *data, uint8_t offset, uint16_t len);
int rtlsdr_write_eeprom(rtlsdr_dev_t *dev, uint8_t *data, uint8_t offset, uint16_t len);
int rtlsdr_wait_async(rtlsdr_dev_t *dev, rtlsdr_read_async_cb_t cb, void *ctx);
int rtlsdr_cancel_async(rtlsdr_dev_t *dev);

#ifdef __cplusplus
}
#endif

#endif /* SWIFT_RTLSDR_COMPAT_H */
