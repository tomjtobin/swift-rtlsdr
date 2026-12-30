// Optional live comparison. Build once per driver and run serially on the same
// antenna. Only aggregate levels leave this process.
#include <rtl-sdr.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>

static int measure(rtlsdr_dev_t *dev, unsigned frequency, unsigned rate, int gain) {
    unsigned char block[65536];
    if (rtlsdr_set_tuner_gain(dev, gain) || rtlsdr_reset_buffer(dev)) return -1;
    for (int i = 0; i < 3; ++i) {
        int received = 0;
        if (rtlsdr_read_sync(dev, block, sizeof block, &received) ||
            received != (int)sizeof block) return -1;
    }
    double power = 0;
    int low = 255, high = 0, clipped = 0;
    for (size_t i = 0; i < sizeof block; ++i) {
        int value = block[i];
        if (value < low) low = value;
        if (value > high) high = value;
        if (value == 0 || value == 255) ++clipped;
        power += (value - 127.5) * (value - 127.5);
    }
    printf("%u,%u,%d,%.2f,%d,%d\n", frequency, rate, gain,
           sqrt(power / sizeof block), high - low, clipped);
    return 0;
}

int main(void) {
    rtlsdr_dev_t *dev = NULL;
    if (rtlsdr_open(&dev, 0)) return EXIT_FAILURE;
    int result = EXIT_FAILURE;
    int gains[128];
    int count = rtlsdr_get_tuner_gains(dev, NULL);
    if (count <= 0 || count > 128 || rtlsdr_get_tuner_gains(dev, gains) != count ||
        rtlsdr_set_tuner_gain_mode(dev, 1)) goto done;
    puts("frequency_hz,rate_sps,gain_tenths_db,rms,span,clip");
    for (int band = 0; band < 2; ++band) {
        unsigned rate = band ? 2400000 : 1488375;
        unsigned frequency = band ? 1090000000 : 90300000;
        if (rtlsdr_set_sample_rate(dev, rate) || rtlsdr_set_center_freq(dev, frequency)) goto done;
        for (int i = 0; i < count; ++i) {
            if (measure(dev, frequency, rate, gains[i])) goto done;
        }
    }
    result = EXIT_SUCCESS;
done:
    if (rtlsdr_close(dev)) return EXIT_FAILURE;
    return result;
}
