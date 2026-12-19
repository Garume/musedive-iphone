#pragma once
#include <stdint.h>

// Keys point to exactly 32 bytes. The implementation copies them before returning.
// Returns null on failure, including an occupied port. Bind address is always 127.0.0.1.
void *md_loopback_start(const uint8_t *server_private, const uint8_t *client_public, uint16_t port);
int32_t md_loopback_running(const void *handle);
// Pause closes the socket and joins the worker, retaining negotiated keys/counters.
// Resume returns 1 on success. Serialize these calls with all other handle calls.
void md_loopback_pause(void *handle);
int32_t md_loopback_resume(void *handle);
// Stop once, with no concurrent calls using this handle. Joins the worker before returning.
void md_loopback_stop(void *handle);
// Explicit one-shot permission for developer image installation on the next connection.
int md_developer_image_set_directory(const char *path);
int md_developer_image_status(void);
// Numeric stage/category/subcode/OS error. No identifying data is returned.
uint64_t md_developer_image_diagnostic(void);
// Session UUID in network order. 1 Calculator, 2 Notes, 3 UTF-8 clipboard write.
// Nonzero ticket only on acceptance. Poll returns 0 pending, 1 success, -1 failure.
uint64_t md_action_start(uint64_t high, uint64_t low, int32_t kind, const uint8_t *bytes, uintptr_t length);
int32_t md_action_poll(uint64_t ticket, int32_t cancel);
