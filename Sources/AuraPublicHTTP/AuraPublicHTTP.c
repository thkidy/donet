#include "AuraPublicHTTP.h"
#include <arpa/inet.h>
#include <curl/curl.h>
#include <ctype.h>
#include <fcntl.h>
#include <ifaddrs.h>
#include <netinet/in.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

/* No generic URL opener: Swift checks individual documented page paths and the C
   transport independently checks the exact HTTPS origin and actual socket address. */
static const char *const origins[] = {"en.wikipedia.org", "ru.wikipedia.org", "developer.mozilla.org",
    "docs.python.org", "docs.swift.org", "www.swift.org", "docs.rust-lang.org",
    "support.apple.com", "science.nasa.gov"};
struct aura_fetch_stop { atomic_bool flag; };
aura_fetch_stop *aura_fetch_stop_new(void) {
    aura_fetch_stop *s = malloc(sizeof(*s));
    if (s) atomic_init(&s->flag, false);
    return s;
}
void aura_fetch_stop_cancel(aura_fetch_stop *s) { if (s) atomic_store(&s->flag, true); }
void aura_fetch_stop_free(aura_fetch_stop *s) { free(s); }
bool aura_evidence_budget(size_t used, size_t chunk, size_t cap) {
    return used <= cap && chunk <= cap - used;
}

static bool public_v4(const uint8_t *a) {
    return !(a[0] == 0 || a[0] == 10 || a[0] == 127 || a[0] >= 224 ||
        (a[0] == 100 && (a[1] & 192) == 64) || (a[0] == 169 && a[1] == 254) ||
        (a[0] == 172 && (a[1] & 240) == 16) ||
        (a[0] == 192 && (a[1] == 168 || (a[1] == 0 && (a[2] == 0 || a[2] == 2)) ||
                          (a[1] == 88 && a[2] == 99))) ||
        (a[0] == 198 && (a[1] == 18 || a[1] == 19 || (a[1] == 51 && a[2] == 100))) ||
        (a[0] == 203 && a[1] == 0 && a[2] == 113));
}
static bool public_v6(const uint8_t *a) {
    /* Global unicast only; also exclude special-use, documentation and
       transition/tunnel ranges. IPv4-mapped and NAT64 literals cannot pass. */
    return (a[0] & 0xe0) == 0x20 &&
        !(a[0] == 0x20 && (a[1] == 0x02 ||
          (a[1] == 0x01 && (a[2] <= 1 || (a[2] == 0x0d && a[3] == 0xb8))))) &&
        !(a[0] == 0x3f && a[1] == 0xff && (a[2] & 0xf0) == 0) &&
        !(a[10] == 0x5e && a[11] == 0xfe && (a[8] & 0xfd) == 0 && a[9] == 0);
}
bool aura_public_ip_literal(const char *ip) {
    struct in_addr a4; struct in6_addr a6;
    if (!ip) return false;
    if (inet_pton(AF_INET, ip, &a4) == 1) return public_v4((const uint8_t *)&a4);
    if (inet_pton(AF_INET6, ip, &a6) == 1) return public_v6((const uint8_t *)&a6);
    return false;
}
static const uint8_t *ip_part(const struct sockaddr *sa) {
    if (!sa) return NULL;
    if (sa->sa_family == AF_INET) return (const uint8_t *)&((const struct sockaddr_in *)sa)->sin_addr;
    if (sa->sa_family == AF_INET6) return (const uint8_t *)&((const struct sockaddr_in6 *)sa)->sin6_addr;
    return NULL;
}
static bool on_local_link(const struct sockaddr *sa) {
    struct ifaddrs *addrs = NULL;
    if (getifaddrs(&addrs) != 0) return true;
    const uint8_t *remote = ip_part(sa);
    const size_t n = sa->sa_family == AF_INET ? 4 : 16;
    bool found = false;
    for (struct ifaddrs *it = addrs; it && !found; it = it->ifa_next) {
        if (!it->ifa_addr || it->ifa_addr->sa_family != sa->sa_family) continue;
        const uint8_t *own = ip_part(it->ifa_addr);
        if (memcmp(remote, own, n) == 0) { found = true; break; }
        if (!it->ifa_netmask || it->ifa_netmask->sa_family != sa->sa_family) continue;
        const uint8_t *mask = ip_part(it->ifa_netmask);
        if (!mask) continue;
        bool match = true;
        for (size_t i = 0; i < n; i++) if ((remote[i] & mask[i]) != (own[i] & mask[i])) { match = false; break; }
        if (match) found = true;
    }
    freeifaddrs(addrs);
    return found;
}
static curl_socket_t open_public(void *ctx, curlsocktype purpose, struct curl_sockaddr *addr) {
    (void)ctx;
    if (purpose != CURLSOCKTYPE_IPCXN || !addr || addr->socktype != SOCK_STREAM) return CURL_SOCKET_BAD;
    const struct sockaddr *sa = &addr->addr;
    if (sa->sa_family == AF_INET) {
        if (addr->addrlen < sizeof(struct sockaddr_in) || ((const struct sockaddr_in *)sa)->sin_port != htons(443) ||
            !public_v4(ip_part(sa))) return CURL_SOCKET_BAD;
    } else if (sa->sa_family == AF_INET6) {
        if (addr->addrlen < sizeof(struct sockaddr_in6) || ((const struct sockaddr_in6 *)sa)->sin6_port != htons(443) ||
            ((const struct sockaddr_in6 *)sa)->sin6_scope_id || !public_v6(ip_part(sa))) return CURL_SOCKET_BAD;
    } else return CURL_SOCKET_BAD;
    if (on_local_link(sa)) return CURL_SOCKET_BAD;
    int fd = socket(addr->family, addr->socktype, addr->protocol);
    if (fd >= 0 && fcntl(fd, F_SETFD, FD_CLOEXEC) == -1) { close(fd); return CURL_SOCKET_BAD; }
    return fd;
}

typedef struct {
    uint8_t *out; size_t cap, size, headers; bool robots, type_ok, deny, end_status;
    long status; aura_fetch_stop *stop;
} transfer;
static size_t body(char *data, size_t unit, size_t nmemb, void *arg) {
    transfer *t = arg;
    if (unit != 1 || !t->type_ok || t->deny || atomic_load(&t->stop->flag) ||
        !aura_evidence_budget(t->size, nmemb, t->cap)) return 0;
    memcpy(t->out + t->size, data, nmemb); t->size += nmemb;
    return nmemb;
}
static bool token(const char *s, const char *expected) {
    size_t n = strlen(expected);
    return !strncasecmp(s, expected, n) && (s[n] == 0 || s[n] == ';' || s[n] == ' ' || s[n] == '\t');
}
static size_t header(char *buffer, size_t unit, size_t n, void *arg) {
    transfer *t = arg;
    if (unit != 1 || !aura_evidence_budget(t->headers, n, 16384) || n >= 4096 || atomic_load(&t->stop->flag)) return 0;
    t->headers += n;
    char line[4096]; memcpy(line, buffer, n); line[n] = 0;
    char *end = line + n;
    while (end > line && (end[-1] == '\r' || end[-1] == '\n' || end[-1] == ' ' || end[-1] == '\t')) *--end = 0;
    if (!strncasecmp(line, "HTTP/", 5)) {
        char *sp = strchr(line, ' '); if (!sp) return 0;
        t->status = strtol(sp+1, NULL, 10); t->type_ok = false; t->deny = false;
    } else if (!line[0]) {
        if (t->status >= 200 && t->status != 200) { t->end_status = true; return 0; } /* No error/redirect bodies. */
        if (t->status == 200 && (!t->type_ok || t->deny)) return 0;
    } else {
        char *colon = strchr(line, ':');
        if (colon == NULL || line[0] == ' ' || line[0] == '\t') return 0;
        *colon = 0; char *v = colon+1; while (*v == ' ' || *v == '\t') v++;
        if (!strcasecmp(line, "content-type") && t->status == 200) {
            bool okay = token(v, t->robots ? "text/plain" : "text/html");
            if (!okay) t->deny = true;
            t->type_ok = okay;
        }
        if (t->status == 200 && ((!strcasecmp(line, "content-encoding") && !token(v, "identity")) ||
            (!strcasecmp(line, "x-robots-tag") && strcasecmp(v, "all")) ||
            !strcasecmp(line, "content-disposition") || !strcasecmp(line, "www-authenticate") ||
            !strcasecmp(line, "retry-after") || !strcasecmp(line, "cf-mitigated"))) t->deny = true;
    }
    return n;
}
static int progress(void *data, curl_off_t a, curl_off_t b, curl_off_t c, curl_off_t d) {
    (void)a; (void)b; (void)c; (void)d;
    return atomic_load(&((aura_fetch_stop *)data)->flag) ? 1 : 0;
}
static pthread_once_t once = PTHREAD_ONCE_INIT;
static CURLcode curl_init_result;
static void init_curl(void) { curl_init_result = curl_global_init(CURL_GLOBAL_DEFAULT); }

/* Multi polling keeps cancellation responsive even on an idle socket or during
   asynchronous name resolution; no persistent reader, child process or timer. */
static CURLcode perform_bounded(CURL *easy, aura_fetch_stop *stop) {
    CURLM *multi = curl_multi_init();
    if (!multi) return CURLE_FAILED_INIT;
    if (curl_multi_add_handle(multi, easy) != CURLM_OK) { curl_multi_cleanup(multi); return CURLE_FAILED_INIT; }
    CURLcode result = CURLE_ABORTED_BY_CALLBACK;
    while (!atomic_load(&stop->flag)) {
        int running = 0;
        if (curl_multi_perform(multi, &running) != CURLM_OK) break;
        if (!running) {
            int count = 0; CURLMsg *msg;
            while ((msg = curl_multi_info_read(multi, &count)) != NULL)
                if (msg->msg == CURLMSG_DONE && msg->easy_handle == easy) result = msg->data.result;
            break;
        }
        int ready = 0;
        if (curl_multi_poll(multi, NULL, 0, 75, &ready) != CURLM_OK) break;
    }
    curl_multi_remove_handle(multi, easy); curl_multi_cleanup(multi);
    return result;
}

int aura_evidence_get(const char *host, const char *path, bool robots, unsigned timeout_ms,
                      uint8_t *out, size_t cap, size_t *used, aura_fetch_stop *stop) {
    if (!host || !path || !out || !cap || cap > (robots ? 49152u : 196608u) || !used ||
        !stop || atomic_load(&stop->flag) || !timeout_ms || timeout_ms > 4500) return 0;
    *used = 0; bool allowed = false;
    for (size_t i = 0; i < sizeof(origins)/sizeof(*origins); i++) if (!strcmp(host, origins[i])) allowed = true;
    if (!allowed || path[0] != '/' || path[1] == '/' || (robots && strcmp(path, "/robots.txt"))) return 0;
    for (const unsigned char *p = (const unsigned char *)path; *p; p++)
        if (*p < 33 || *p > 126 || *p == '?' || *p == '#' || *p == '\\') return 0;
    char url[2200]; int len = snprintf(url, sizeof url, "https://%s%s", host, path);
    if (len <= 0 || (size_t)len >= sizeof url) return 0;
    pthread_once(&once, init_curl);
    if (curl_init_result != CURLE_OK) return 0;
    const curl_version_info_data *version = curl_version_info(CURLVERSION_NOW);
    if (!version || !(version->features & CURL_VERSION_ASYNCHDNS)) return 0;
    CURL *c = curl_easy_init(); if (!c) return 0;
    transfer t = {.out=out, .cap=cap, .robots=robots, .stop=stop};
    int result = 0;
    struct curl_slist *hdr = NULL, *h = NULL;
#define ADDHDR(s) do { h = curl_slist_append(hdr, (s)); if (!h) goto done; hdr = h; } while(0)
#define OPT(k,v) do { if(curl_easy_setopt(c, (k), (v)) != CURLE_OK) goto done; } while(0)
    ADDHDR(robots ? "Accept: text/plain" : "Accept: text/html");
    ADDHDR("Accept-Encoding: identity"); ADDHDR("Cache-Control: no-store");
    OPT(CURLOPT_URL, url); OPT(CURLOPT_PROTOCOLS_STR, "https"); OPT(CURLOPT_REDIR_PROTOCOLS_STR, "https");
    OPT(CURLOPT_FOLLOWLOCATION, 0L); OPT(CURLOPT_NETRC, (long)CURL_NETRC_IGNORED);
    OPT(CURLOPT_DISALLOW_USERNAME_IN_URL, 1L); OPT(CURLOPT_PROXY, ""); OPT(CURLOPT_NOPROXY, "*");
    OPT(CURLOPT_HTTPAUTH, (long)CURLAUTH_NONE); OPT(CURLOPT_PROXYAUTH, (long)CURLAUTH_NONE);
    OPT(CURLOPT_SSL_VERIFYPEER, 1L); OPT(CURLOPT_SSL_VERIFYHOST, 2L);
    OPT(CURLOPT_HTTP_VERSION, (long)CURL_HTTP_VERSION_1_1); OPT(CURLOPT_HTTPHEADER, hdr);
    OPT(CURLOPT_NOSIGNAL, 1L); OPT(CURLOPT_MAXFILESIZE_LARGE, (curl_off_t)cap);
    OPT(CURLOPT_USERAGENT, "AURA-WebSearch/1.0");
    OPT(CURLOPT_TIMEOUT_MS, (long)timeout_ms); OPT(CURLOPT_CONNECTTIMEOUT_MS, (long)timeout_ms);
    OPT(CURLOPT_NOPROGRESS, 0L); OPT(CURLOPT_XFERINFOFUNCTION, progress); OPT(CURLOPT_XFERINFODATA, stop);
    OPT(CURLOPT_OPENSOCKETFUNCTION, open_public);
    OPT(CURLOPT_HEADERFUNCTION, header); OPT(CURLOPT_HEADERDATA, &t);
    OPT(CURLOPT_WRITEFUNCTION, body); OPT(CURLOPT_WRITEDATA, &t);
    CURLcode code = perform_bounded(c, stop);
    if (!atomic_load(&stop->flag) && ((code == CURLE_OK && t.status == 200 && t.type_ok && !t.deny) ||
        (code == CURLE_WRITE_ERROR && t.end_status && !t.deny))) {
        result = (int)t.status; *used = t.size;
    }
done:
    curl_easy_cleanup(c); curl_slist_free_all(hdr);
    return result;
}
