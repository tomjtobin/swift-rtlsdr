#include "rtl-sdr.h"

// Anchor translation unit so SwiftPM builds the CRTLSDR C header target cleanly.
int swift_rtlsdr_c_abi_version(void) {
    return 1;
}
