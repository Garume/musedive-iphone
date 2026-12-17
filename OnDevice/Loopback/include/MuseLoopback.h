#pragma once
#include <stdint.h>

// Keys point to exactly 32 bytes. The implementation copies them before returning.
// Returns null on failure, including an occupied port. Bind address is always 127.0.0.1.
void *md_loopback_start(const uint8_t *server_private, const uint8_t *client_public, uint16_t port);
int32_t md_loopback_running(const void *handle);
// Stop once, with no concurrent calls using this handle. Joins the worker before returning.
void md_loopback_stop(void *handle);
