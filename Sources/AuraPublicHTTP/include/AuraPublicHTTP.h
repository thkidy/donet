#ifndef AURA_PUBLIC_HTTP_H
#define AURA_PUBLIC_HTTP_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
typedef struct aura_fetch_stop aura_fetch_stop;
aura_fetch_stop *aura_fetch_stop_new(void);
void aura_fetch_stop_cancel(aura_fetch_stop *s);
void aura_fetch_stop_free(aura_fetch_stop *s);
bool aura_public_ip_literal(const char *ip);
bool aura_evidence_budget(size_t used, size_t chunk, size_t cap);
/* No redirects, cookies, browser, proxies, credentials, subresources or disk cache.
   Return HTTP status, or zero on any policy, cancellation, timeout, or I/O failure. */
int aura_evidence_get(const char *host, const char *path, bool robots, unsigned timeout_ms,
                      uint8_t *output, size_t cap, size_t *used, aura_fetch_stop *stop);
#endif
