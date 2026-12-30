#ifndef CIOKIT_USB_H
#define CIOKIT_USB_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct ciokit_usb_dev ciokit_usb_dev_t;

typedef struct {
    uint64_t entry_id;
    uint32_t location_id;
    uint16_t vendor_id;
    uint16_t product_id;
    char manufacturer[128];
    char product[128];
    char serial[128];
} ciokit_usb_info_t;

enum {
    CIOKIT_USB_OK           =  0,
    CIOKIT_USB_ERR_NOTFOUND = -1,
    CIOKIT_USB_ERR_STALL    = -2,
    CIOKIT_USB_ERR_TIMEOUT  = -3,
    CIOKIT_USB_ERR_ACCESS   = -4,
    CIOKIT_USB_ERR_DISCONN  = -5,
    CIOKIT_USB_ERR_IO       = -6,
    CIOKIT_USB_ERR_PARAM    = -7
};

typedef void (*ciokit_usb_async_cb_t)(const uint8_t *buf, uint32_t len, void *ctx);

// Enumerate attached RTL2832U-compatible USB devices.
// Returns number of matching devices found (up to max_count written into out_list if non-NULL).
int ciokit_usb_list_rtlsdr(ciokit_usb_info_t *out_list, int max_count);

// Open device by location_id (from ciokit_usb_list_rtlsdr) and claim bulk interface 0.
int ciokit_usb_open(uint32_t location_id, uint16_t vendor, uint16_t product,
                    const char *serial, uint64_t entry_id, ciokit_usb_dev_t **out_dev);

// Release interface and close device.
void ciokit_usb_close(ciokit_usb_dev_t *dev);

// Vendor device-recipient control transfers (bRequest = 0).
int ciokit_usb_control_out(
    ciokit_usb_dev_t *dev,
    uint16_t wValue,
    uint16_t wIndex,
    const uint8_t *data,
    uint16_t length,
    uint32_t timeout_ms
);

int ciokit_usb_control_in(
    ciokit_usb_dev_t *dev,
    uint16_t wValue,
    uint16_t wIndex,
    uint8_t *data,
    uint16_t length,
    uint32_t timeout_ms,
    uint32_t *out_transferred
);

// Clear stall on bulk IN pipe.
int ciokit_usb_clear_bulk_in(ciokit_usb_dev_t *dev);

// Synchronous bulk IN read.
int ciokit_usb_read_bulk_sync(
    ciokit_usb_dev_t *dev,
    uint8_t *buf,
    uint32_t length,
    uint32_t timeout_ms,
    uint32_t *out_read
);

// Reset cancellation before publishing the reader to other threads.
void ciokit_usb_prepare_async(ciokit_usb_dev_t *dev);

// Queued asynchronous bulk IN ring on the calling thread's CFRunLoop.
// Blocks until ciokit_usb_cancel_async() is called or the device disconnects.
int ciokit_usb_read_bulk_async(
    ciokit_usb_dev_t *dev,
    uint32_t num_buffers,
    uint32_t buf_len,
    ciokit_usb_async_cb_t callback,
    void *ctx
);

// Thread-safe cancellation of an active ciokit_usb_read_bulk_async() call.
int ciokit_usb_cancel_async(ciokit_usb_dev_t *dev);

#ifdef __cplusplus
}
#endif

#endif /* CIOKIT_USB_H */
