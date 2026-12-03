// C interface of the magilink Rust library (link/src/lib.rs).
#pragma once
#include <stdint.h>
#include <stddef.h>

void ml_generate_key(uint8_t *out32);
int32_t ml_host_start(const uint8_t *key32, uint16_t port, char *out_id, size_t cap);
int32_t ml_host_online(void);
int32_t ml_client_open(const char *remote_id, char *err, size_t cap);
int32_t ml_client_path(const char *remote_id, uint32_t *rtt_ms);
void ml_network_change(void);
