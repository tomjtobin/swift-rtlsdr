#include "ciokit_usb.h"

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/usb/IOUSBLib.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    uint16_t vid;
    uint16_t pid;
} known_usb_id_t;

// Standard RTL2832U / RTL2838UHIDIR USB VID/PIDs
static const known_usb_id_t kKnownRTLSDRIDs[] = {
    { 0x0bda, 0x2832 }, // Realtek RTL2832U
    { 0x0bda, 0x2838 }, // Realtek RTL2838UHIDIR (Nooelec, RTL-SDR Blog, generic)
    { 0x0ccd, 0x00a9 }, // Terratec Cinergy T Stick Black
    { 0x0ccd, 0x00b3 }, // Terratec NOXON DAB/DAB+
    { 0x0ccd, 0x00d7 }, // Terratec T Stick PLUS
    { 0x15f4, 0x0131 }, // Astrometa DVB-T/T2
    { 0x1f4d, 0xb803 }, // GTek T803
    { 0x1f4d, 0xc803 }, // Lifeview LV5TDeluxe
    { 0x1b80, 0xd3a4 }, // Twintech UT-40
};

static int is_known_rtlsdr(uint16_t vid, uint16_t pid) {
    size_t n = sizeof(kKnownRTLSDRIDs) / sizeof(kKnownRTLSDRIDs[0]);
    for (size_t i = 0; i < n; i++) {
        if (kKnownRTLSDRIDs[i].vid == vid && kKnownRTLSDRIDs[i].pid == pid) {
            return 1;
        }
    }
    return 0;
}

static int map_iokit_error(IOReturn kr) {
    if (kr == kIOReturnSuccess) return CIOKIT_USB_OK;
    if (kr == kIOUSBPipeStalled) return CIOKIT_USB_ERR_STALL;
    if (kr == kIOUSBTransactionTimeout || kr == kIOReturnTimeout) return CIOKIT_USB_ERR_TIMEOUT;
    if (kr == kIOReturnExclusiveAccess || kr == kIOReturnNotPrivileged) return CIOKIT_USB_ERR_ACCESS;
    if (kr == kIOReturnNoDevice || kr == kIOReturnNotResponding || kr == kIOReturnNotAttached) {
        return CIOKIT_USB_ERR_DISCONN;
    }
    return CIOKIT_USB_ERR_IO;
}

static uint32_t read_u32_prop(io_service_t service, CFStringRef key) {
    CFTypeRef val = IORegistryEntryCreateCFProperty(service, key, kCFAllocatorDefault, 0);
    if (!val) return 0;
    uint32_t out = 0;
    if (CFGetTypeID(val) == CFNumberGetTypeID()) {
        CFNumberGetValue((CFNumberRef)val, kCFNumberSInt32Type, &out);
    }
    CFRelease(val);
    return out;
}

static void read_str_prop(io_service_t service, CFStringRef key, char *dst, size_t dst_len) {
    dst[0] = '\0';
    CFTypeRef val = IORegistryEntryCreateCFProperty(service, key, kCFAllocatorDefault, 0);
    if (!val) return;
    if (CFGetTypeID(val) == CFStringGetTypeID()) {
        CFStringGetCString((CFStringRef)val, dst, (CFIndex)dst_len, kCFStringEncodingUTF8);
    }
    CFRelease(val);
}

static int compare_info_by_location(const void *a, const void *b) {
    const ciokit_usb_info_t *ia = (const ciokit_usb_info_t *)a;
    const ciokit_usb_info_t *ib = (const ciokit_usb_info_t *)b;
    if (ia->location_id < ib->location_id) return -1;
    if (ia->location_id > ib->location_id) return 1;
    return 0;
}

int ciokit_usb_list_rtlsdr(ciokit_usb_info_t *out_list, int max_count) {
    CFMutableDictionaryRef matching = IOServiceMatching(kIOUSBDeviceClassName);
    if (!matching) return 0;

    io_iterator_t iter = 0;
    IOReturn kr = IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iter);
    if (kr != kIOReturnSuccess) return 0;

    ciokit_usb_info_t temp[64];
    int found = 0;
    io_service_t service;
    while ((service = IOIteratorNext(iter)) != 0) {
        uint16_t vid = (uint16_t)read_u32_prop(service, CFSTR(kUSBVendorID));
        uint16_t pid = (uint16_t)read_u32_prop(service, CFSTR(kUSBProductID));
        if (is_known_rtlsdr(vid, pid) && found < 64) {
            ciokit_usb_info_t *entry = &temp[found++];
            memset(entry, 0, sizeof(*entry));
            entry->location_id = read_u32_prop(service, CFSTR(kUSBDevicePropertyLocationID));
            IORegistryEntryGetRegistryEntryID(service, &entry->entry_id);
            entry->vendor_id = vid;
            entry->product_id = pid;
            read_str_prop(service, CFSTR(kUSBVendorString), entry->manufacturer, sizeof(entry->manufacturer));
            read_str_prop(service, CFSTR(kUSBProductString), entry->product, sizeof(entry->product));
            read_str_prop(service, CFSTR(kUSBSerialNumberString), entry->serial, sizeof(entry->serial));
        }
        IOObjectRelease(service);
    }
    IOObjectRelease(iter);

    // Deterministic ordering by USB bus location ID
    if (found > 1) {
        qsort(temp, (size_t)found, sizeof(ciokit_usb_info_t), compare_info_by_location);
    }

    if (out_list && max_count > 0) {
        int copy_n = found < max_count ? found : max_count;
        memcpy(out_list, temp, (size_t)copy_n * sizeof(ciokit_usb_info_t));
    }
    return found;
}

struct ciokit_usb_dev {
    IOUSBDeviceInterface320 **device;
    IOUSBInterfaceInterface300 **interface;
    uint8_t bulk_in_pipe;
    uint16_t bulk_in_max_packet;
    atomic_int async_active;
    atomic_int async_cancel;
};

static int find_and_open_interface(ciokit_usb_dev_t *dev) {
    IOUSBFindInterfaceRequest req;
    req.bInterfaceClass = kIOUSBFindInterfaceDontCare;
    req.bInterfaceSubClass = kIOUSBFindInterfaceDontCare;
    req.bInterfaceProtocol = kIOUSBFindInterfaceDontCare;
    req.bAlternateSetting = kIOUSBFindInterfaceDontCare;

    io_iterator_t iter = 0;
    IOReturn kr = (*dev->device)->CreateInterfaceIterator(dev->device, &req, &iter);
    if (kr != kIOReturnSuccess) return map_iokit_error(kr);

    io_service_t intf_service;
    int opened = 0;
    int last_err = CIOKIT_USB_ERR_NOTFOUND;
    while ((intf_service = IOIteratorNext(iter)) != 0) {
        IOCFPlugInInterface **plugIn = NULL;
        SInt32 score = 0;
        kr = IOCreatePlugInInterfaceForService(
            intf_service,
            kIOUSBInterfaceUserClientTypeID,
            kIOCFPlugInInterfaceID,
            &plugIn,
            &score
        );
        IOObjectRelease(intf_service);
        if (kr != kIOReturnSuccess || !plugIn) {
            last_err = map_iokit_error(kr);
            continue;
        }

        IOUSBInterfaceInterface300 **intf = NULL;
        HRESULT res = (*plugIn)->QueryInterface(
            plugIn,
            CFUUIDGetUUIDBytes(kIOUSBInterfaceInterfaceID300),
            (LPVOID *)&intf
        );
        (*plugIn)->Release(plugIn);
        if (res != S_OK || !intf) {
            last_err = CIOKIT_USB_ERR_IO;
            continue;
        }

        UInt8 intf_num = 0;
        (*intf)->GetInterfaceNumber(intf, &intf_num);
        if (intf_num != 0) {
            (*intf)->Release(intf);
            continue;
        }

        kr = (*intf)->USBInterfaceOpen(intf);
        if (kr != kIOReturnSuccess) {
            (*intf)->Release(intf);
            last_err = map_iokit_error(kr);
            continue;
        }

        UInt8 num_endpoints = 0;
        (*intf)->GetNumEndpoints(intf, &num_endpoints);
        uint8_t found_pipe = 0;
        uint16_t found_mps = 512;
        for (UInt8 p = 1; p <= num_endpoints; p++) {
            UInt8 dir = 0, num = 0, xfer = 0, interval = 0;
            UInt16 mps = 0;
            if ((*intf)->GetPipeProperties(intf, p, &dir, &num, &xfer, &mps, &interval) == kIOReturnSuccess) {
                if (dir == kUSBIn && xfer == kUSBBulk) {
                    found_pipe = p;
                    found_mps = mps;
                    break;
                }
            }
        }

        if (!found_pipe) {
            (*intf)->USBInterfaceClose(intf);
            (*intf)->Release(intf);
            last_err = CIOKIT_USB_ERR_NOTFOUND;
            continue;
        }

        dev->interface = intf;
        dev->bulk_in_pipe = found_pipe;
        dev->bulk_in_max_packet = found_mps;
        opened = 1;
        break;
    }
    IOObjectRelease(iter);
    return opened ? CIOKIT_USB_OK : last_err;
}

int ciokit_usb_open(uint32_t location_id, uint16_t vendor, uint16_t product,
                    const char *serial, uint64_t entry_id, ciokit_usb_dev_t **out_dev) {
    if (!out_dev) return CIOKIT_USB_ERR_PARAM;
    *out_dev = NULL;

    CFMutableDictionaryRef matching = IOServiceMatching(kIOUSBDeviceClassName);
    if (!matching) return CIOKIT_USB_ERR_IO;

    io_iterator_t iter = 0;
    IOReturn kr = IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iter);
    if (kr != kIOReturnSuccess) return map_iokit_error(kr);

    io_service_t target = 0;
    io_service_t service;
    while ((service = IOIteratorNext(iter)) != 0) {
        uint32_t loc = read_u32_prop(service, CFSTR(kUSBDevicePropertyLocationID));
        if (loc == location_id && is_known_rtlsdr(vendor, product) &&
            read_u32_prop(service, CFSTR(kUSBVendorID)) == vendor &&
            read_u32_prop(service, CFSTR(kUSBProductID)) == product) {
            // Check the exact service we retain, before issuing any device requests.
            uint64_t current_id = 0;
            char current_serial[128] = {0};
            read_str_prop(service, CFSTR(kUSBSerialNumberString), current_serial, sizeof(current_serial));
            if ((!entry_id || (IORegistryEntryGetRegistryEntryID(service, &current_id) == KERN_SUCCESS &&
                               current_id == entry_id)) &&
                (!serial || !*serial || strcmp(current_serial, serial) == 0)) {
                target = service;
                break;
            }
        }
        IOObjectRelease(service);
    }
    IOObjectRelease(iter);

    if (!target) return CIOKIT_USB_ERR_NOTFOUND;

    IOCFPlugInInterface **plugIn = NULL;
    SInt32 score = 0;
    kr = IOCreatePlugInInterfaceForService(
        target,
        kIOUSBDeviceUserClientTypeID,
        kIOCFPlugInInterfaceID,
        &plugIn,
        &score
    );
    IOObjectRelease(target);
    if (kr != kIOReturnSuccess || !plugIn) return map_iokit_error(kr);

    IOUSBDeviceInterface320 **usb_dev = NULL;
    HRESULT res = (*plugIn)->QueryInterface(
        plugIn,
        CFUUIDGetUUIDBytes(kIOUSBDeviceInterfaceID320),
        (LPVOID *)&usb_dev
    );
    (*plugIn)->Release(plugIn);
    if (res != S_OK || !usb_dev) return CIOKIT_USB_ERR_IO;

    kr = (*usb_dev)->USBDeviceOpen(usb_dev);
    if (kr != kIOReturnSuccess) {
        (*usb_dev)->Release(usb_dev);
        return map_iokit_error(kr);
    }

    UInt8 config = 0;
    if ((*usb_dev)->GetConfiguration(usb_dev, &config) == kIOReturnSuccess && config == 0) {
        IOUSBConfigurationDescriptorPtr desc = NULL;
        if ((*usb_dev)->GetConfigurationDescriptorPtr(usb_dev, 0, &desc) == kIOReturnSuccess && desc) {
            (*usb_dev)->SetConfiguration(usb_dev, desc->bConfigurationValue);
        }
    }

    ciokit_usb_dev_t *dev = (ciokit_usb_dev_t *)calloc(1, sizeof(ciokit_usb_dev_t));
    if (!dev) {
        (*usb_dev)->USBDeviceClose(usb_dev);
        (*usb_dev)->Release(usb_dev);
        return CIOKIT_USB_ERR_IO;
    }
    dev->device = usb_dev;
    atomic_init(&dev->async_active, 0);
    atomic_init(&dev->async_cancel, 0);

    int rc = find_and_open_interface(dev);
    if (rc != CIOKIT_USB_OK) {
        (*usb_dev)->USBDeviceClose(usb_dev);
        (*usb_dev)->Release(usb_dev);
        free(dev);
        return rc;
    }

    *out_dev = dev;
    return CIOKIT_USB_OK;
}

void ciokit_usb_close(ciokit_usb_dev_t *dev) {
    if (!dev) return;
    if (dev->interface) {
        (*dev->interface)->AbortPipe(dev->interface, dev->bulk_in_pipe);
        (*dev->interface)->USBInterfaceClose(dev->interface);
        (*dev->interface)->Release(dev->interface);
        dev->interface = NULL;
    }
    if (dev->device) {
        (*dev->device)->USBDeviceClose(dev->device);
        (*dev->device)->Release(dev->device);
        dev->device = NULL;
    }
    free(dev);
}

int ciokit_usb_control_out(
    ciokit_usb_dev_t *dev,
    uint16_t wValue,
    uint16_t wIndex,
    const uint8_t *data,
    uint16_t length,
    uint32_t timeout_ms
) {
    if (!dev || !dev->device) return CIOKIT_USB_ERR_PARAM;
    IOUSBDevRequestTO req;
    memset(&req, 0, sizeof(req));
    req.bmRequestType = USBmakebmRequestType(kUSBOut, kUSBVendor, kUSBDevice);
    req.bRequest = 0;
    req.wValue = wValue;
    req.wIndex = wIndex;
    req.wLength = length;
    req.pData = (void *)data;
    req.noDataTimeout = timeout_ms;
    req.completionTimeout = timeout_ms;
    IOReturn kr = (*dev->device)->DeviceRequestTO(dev->device, &req);
    return map_iokit_error(kr);
}

int ciokit_usb_control_in(
    ciokit_usb_dev_t *dev,
    uint16_t wValue,
    uint16_t wIndex,
    uint8_t *data,
    uint16_t length,
    uint32_t timeout_ms,
    uint32_t *out_transferred
) {
    if (!dev || !dev->device || (!data && length > 0)) return CIOKIT_USB_ERR_PARAM;
    IOUSBDevRequestTO req;
    memset(&req, 0, sizeof(req));
    req.bmRequestType = USBmakebmRequestType(kUSBIn, kUSBVendor, kUSBDevice);
    req.bRequest = 0;
    req.wValue = wValue;
    req.wIndex = wIndex;
    req.wLength = length;
    req.pData = data;
    req.noDataTimeout = timeout_ms;
    req.completionTimeout = timeout_ms;
    IOReturn kr = (*dev->device)->DeviceRequestTO(dev->device, &req);
    if (out_transferred) *out_transferred = req.wLenDone;
    return map_iokit_error(kr);
}

int ciokit_usb_clear_bulk_in(ciokit_usb_dev_t *dev) {
    if (!dev || !dev->interface) return CIOKIT_USB_ERR_PARAM;
    IOReturn kr = (*dev->interface)->ClearPipeStallBothEnds(dev->interface, dev->bulk_in_pipe);
    return map_iokit_error(kr);
}

int ciokit_usb_read_bulk_sync(
    ciokit_usb_dev_t *dev,
    uint8_t *buf,
    uint32_t length,
    uint32_t timeout_ms,
    uint32_t *out_read
) {
    if (!dev || !dev->interface || !buf) return CIOKIT_USB_ERR_PARAM;
    UInt32 size = length;
    IOReturn kr = (*dev->interface)->ReadPipeTO(
        dev->interface,
        dev->bulk_in_pipe,
        buf,
        &size,
        timeout_ms,
        timeout_ms * 2
    );
    if (kr == kIOUSBPipeStalled) {
        (*dev->interface)->ClearPipeStallBothEnds(dev->interface, dev->bulk_in_pipe);
        size = length;
        kr = (*dev->interface)->ReadPipeTO(
            dev->interface,
            dev->bulk_in_pipe,
            buf,
            &size,
            timeout_ms,
            timeout_ms * 2
        );
    }
    if (out_read) *out_read = (uint32_t)size;
    return map_iokit_error(kr);
}

typedef struct {
    ciokit_usb_dev_t *dev;
    ciokit_usb_async_cb_t callback;
    void *user_ctx;
    uint32_t buf_len;
    int in_flight;
    int fatal_error;
} async_ring_state_t;

typedef struct {
    async_ring_state_t *state;
    uint8_t *buf;
} async_slot_t;

static void async_pipe_callback(void *refcon, IOReturn result, void *arg0) {
    async_slot_t *slot = (async_slot_t *)refcon;
    async_ring_state_t *st = slot->state;
    uint32_t bytes_read = (uint32_t)(uintptr_t)arg0;

    if (!atomic_load(&st->dev->async_cancel)) {
        if (result == kIOReturnSuccess) {
            if (bytes_read > 0 && st->callback) {
                st->callback(slot->buf, bytes_read, st->user_ctx);
            }
            if (!atomic_load(&st->dev->async_cancel)) {
                IOReturn kr = (*st->dev->interface)->ReadPipeAsync(
                    st->dev->interface,
                    st->dev->bulk_in_pipe,
                    slot->buf,
                    st->buf_len,
                    async_pipe_callback,
                    slot
                );
                if (kr == kIOReturnSuccess) {
                    return; // Still in flight
                }
                st->fatal_error = map_iokit_error(kr);
                atomic_store(&st->dev->async_cancel, 1);
            }
        } else {
            st->fatal_error = map_iokit_error(result);
            atomic_store(&st->dev->async_cancel, 1);
        }
    }

    st->in_flight--;
}

void ciokit_usb_prepare_async(ciokit_usb_dev_t *dev) {
    atomic_store(&dev->async_cancel, 0);
}

int ciokit_usb_read_bulk_async(
    ciokit_usb_dev_t *dev,
    uint32_t num_buffers,
    uint32_t buf_len,
    ciokit_usb_async_cb_t callback,
    void *ctx
) {
    if (!dev || !dev->interface || !callback) return CIOKIT_USB_ERR_PARAM;
    if (num_buffers == 0) num_buffers = 16;
    if (buf_len == 0) buf_len = 262144;
    if (num_buffers > 64) num_buffers = 64;
    if ((uint64_t)num_buffers * buf_len > 256ULL * 1024 * 1024) return CIOKIT_USB_ERR_PARAM;

    int expected = 0;
    if (!atomic_compare_exchange_strong(&dev->async_active, &expected, 1)) {
        return CIOKIT_USB_ERR_ACCESS;
    }

    CFRunLoopSourceRef source = NULL;
    IOReturn kr = (*dev->interface)->CreateInterfaceAsyncEventSource(dev->interface, &source);
    if (kr != kIOReturnSuccess || !source) {
        atomic_store(&dev->async_active, 0);
        return source ? map_iokit_error(kr) : CIOKIT_USB_ERR_IO;
    }

    CFRunLoopRef rl = CFRunLoopGetCurrent();
    CFRunLoopAddSource(rl, source, kCFRunLoopDefaultMode);

    async_ring_state_t state;
    memset(&state, 0, sizeof(state));
    state.dev = dev;
    state.callback = callback;
    state.user_ctx = ctx;
    state.buf_len = buf_len;

    async_slot_t *slots = (async_slot_t *)calloc(num_buffers, sizeof(async_slot_t));
    uint8_t *pool = (uint8_t *)malloc((size_t)num_buffers * (size_t)buf_len);
    if (!slots || !pool) {
        free(slots);
        free(pool);
        CFRunLoopRemoveSource(rl, source, kCFRunLoopDefaultMode);
        CFRelease(source);
        atomic_store(&dev->async_active, 0);
        return CIOKIT_USB_ERR_IO;
    }

    for (uint32_t i = 0; i < num_buffers; i++) {
        if (atomic_load(&dev->async_cancel)) break;
        slots[i].state = &state;
        slots[i].buf = pool + (size_t)i * (size_t)buf_len;
        kr = (*dev->interface)->ReadPipeAsync(
            dev->interface,
            dev->bulk_in_pipe,
            slots[i].buf,
            buf_len,
            async_pipe_callback,
            &slots[i]
        );
        if (kr != kIOReturnSuccess) {
            state.fatal_error = map_iokit_error(kr);
            atomic_store(&dev->async_cancel, 1);
            break;
        }
        state.in_flight++;
    }

    // Only the owner thread touches the pipe during cancellation. Abort after
    // submission, and keep slots alive even if another source stops the loop.
    int abort_attempts = 0;
    while (state.in_flight > 0) {
        if (abort_attempts < 3 && atomic_load(&dev->async_cancel)) {
            kr = (*dev->interface)->AbortPipe(dev->interface, dev->bulk_in_pipe);
            if (kr == kIOReturnSuccess) {
                abort_attempts = 3;
            } else if (++abort_attempts == 3 && !state.fatal_error) {
                state.fatal_error = map_iokit_error(kr);
            }
        }
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.02, true);
    }

    CFRunLoopRemoveSource(rl, source, kCFRunLoopDefaultMode);
    CFRelease(source);
    free(pool);
    free(slots);
    atomic_store(&dev->async_active, 0);
    return state.fatal_error;
}

int ciokit_usb_cancel_async(ciokit_usb_dev_t *dev) {
    if (!dev || !dev->interface) return CIOKIT_USB_ERR_PARAM;
    atomic_store(&dev->async_cancel, 1);
    return CIOKIT_USB_OK;
}
