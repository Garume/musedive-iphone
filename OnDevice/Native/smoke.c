// Link both C interfaces from the same archive, including DeviceHub's ABI checks.
#define main devicehub_smoke_main
#include "../../.build/cell-use/.build/devicehub/Rust/DeviceHubFFI/tests/ffi_smoke.c"
#undef main
#include "../Loopback/include/MuseLoopback.h"

int main(void) {
    if (devicehub_smoke_main() != 0) return 1;
    if (md_loopback_start(NULL, NULL, 52677) != NULL) return 2;
    if (md_loopback_running(NULL) != 0 || md_loopback_resume(NULL) != 0) return 3;
    md_loopback_pause(NULL);
    md_loopback_stop(NULL);
    if (md_developer_image_set_directory(NULL) != 1) return 4;
    if (md_developer_image_status() != 0) return 5;
    if (md_developer_image_diagnostic() != 0) return 6;
    if (md_action_start(0, 0, 0, NULL, 0) != 0 || md_action_poll(0, 0) != -1) return 7;
    return 0;
}
