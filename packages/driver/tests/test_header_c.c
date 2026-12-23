// Compiles RFSharedAudio.h as C11 (the host imports it through Swift's clang
// importer as C) and checks the layout matches the C++ view.
#include "RFSharedAudio.h"

int rf_header_c_check(void) {
    if (sizeof(RFSharedAudio) != RF_HEADER_SIZE) return 1;
    if (offsetof(RFSharedAudio, write_index) != 128) return 2;
    if (offsetof(RFSharedAudio, read_index) != 256) return 3;
    if (offsetof(RFSharedAudio, host_heartbeat) != 288) return 4;
    if (offsetof(RFSharedAudio, audio_data) != 512) return 5;
    return 0;
}
