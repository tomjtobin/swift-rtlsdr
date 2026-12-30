#include <rtl-sdr.h>
#include <assert.h>
#include <string.h>

static void close_callback(unsigned char *bytes, uint32_t length, void *context) {
    assert(bytes && length);
    assert(rtlsdr_close((rtlsdr_dev_t *)context) == 0);
}

int main(int argc, char **argv) {
    uint8_t iq[] = {0, 127, 128, 255};
    uint32_t rails = 0;
    double rms = 0;
    assert(swift_rtlsdr_measure(iq, sizeof iq, &rms, &rails) == 255);
    assert(rails == 2 && rms > 90 && rms < 91);
    assert(swift_rtlsdr_set_if_profile(NULL, 2000000) == -1);
    assert(swift_rtlsdr_get_if(NULL) == 0);
    assert(swift_rtlsdr_get_stages(NULL, NULL, NULL, NULL) == -1);
    assert(rtlsdr_get_index_by_serial(NULL) == -1);
    assert(rtlsdr_close(NULL) == -1);
    assert(rtlsdr_get_direct_sampling(NULL) == -1);
    assert(rtlsdr_set_testmode(NULL, 1) == -1);
    assert(rtlsdr_set_bias_tee_gpio(NULL, 0, 0) == -1);
    assert(rtlsdr_set_xtal_freq(NULL, 0, 0) == -1);
    assert(rtlsdr_get_xtal_freq(NULL, NULL, NULL) == -1);
    assert(rtlsdr_read_eeprom(NULL, NULL, 0, 0) == -1);
    assert(rtlsdr_write_eeprom(NULL, NULL, 0, 0) == -1);
    assert(rtlsdr_set_tuner_if_gain(NULL, 0, 0) == -1);
    assert(rtlsdr_wait_async(NULL, close_callback, NULL) == -1);
    if (argc == 2 && !strcmp(argv[1], "--hardware")) {
        assert(rtlsdr_get_device_count() > 0);
        const char *name = rtlsdr_get_device_name(0);
        assert(name == rtlsdr_get_device_name(0) && *name);
        rtlsdr_dev_t *dev = NULL;
        assert(rtlsdr_open(&dev, 0) == 0);
        assert(rtlsdr_set_sample_rate(dev, 2048000) == 0);
        assert(rtlsdr_set_center_freq(dev, 100000000) == 0);
        assert(rtlsdr_set_testmode(dev, 1) == 0);
        assert(rtlsdr_reset_buffer(dev) == 0);
        assert(rtlsdr_wait_async(dev, close_callback, dev) == 0);
        assert(rtlsdr_close(dev) == -1);
    }
    return 0;
}
