/* SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
 *
 * Group 5 (strings): Deterministic CSV/log tokenization, memchr/strstr/memcpy/
 * snprintf formatting, and open-addressed string hash table over ~16 MiB text.
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define LINES 120000
#define PASSES 24
#define HT_SIZE 8192

typedef struct {
    char key[24];
    uint64_t count;
    uint64_t bytes;
} Bucket;

static uint64_t fnv1a(const char *s, size_t len) {
    uint64_t h = 1469598103934665603ULL;
    for (size_t i = 0; i < len; ++i) {
        h ^= (unsigned char)s[i];
        h *= 1099511628211ULL;
    }
    return h;
}

static void ht_add(Bucket *ht, const char *key, size_t len, uint64_t bytes) {
    if (len >= sizeof(ht[0].key)) len = sizeof(ht[0].key) - 1;
    uint64_t h = fnv1a(key, len);
    size_t idx = (size_t)(h & (HT_SIZE - 1));
    for (size_t step = 0; step < HT_SIZE; ++step) {
        size_t pos = (idx + step) & (HT_SIZE - 1);
        if (ht[pos].count == 0) {
            memcpy(ht[pos].key, key, len);
            ht[pos].key[len] = '\0';
            ht[pos].count = 1;
            ht[pos].bytes = bytes;
            return;
        }
        if (strncmp(ht[pos].key, key, len) == 0 && ht[pos].key[len] == '\0') {
            ht[pos].count++;
            ht[pos].bytes += bytes;
            return;
        }
    }
}

int main(int argc, char **argv) {
    int passes = PASSES;
    if (argc > 1) {
        int v = atoi(argv[1]);
        if (v > 0) passes = v;
    }

    size_t cap = (size_t)LINES * 72U;
    char *buf = (char *)malloc(cap);
    Bucket *ht = (Bucket *)calloc(HT_SIZE, sizeof(Bucket));
    if (!buf || !ht) {
        fprintf(stderr, "string_parse_tokenize: OOM\n");
        return 1;
    }

    static const char *methods[4] = {"GET", "POST", "PUT", "DELETE"};
    static const char *routes[8] = {
        "/api/v1/items", "/api/v1/users", "/api/v1/orders", "/healthz",
        "/static/app.js", "/static/main.css", "/api/v2/search", "/metrics"
    };

    size_t used = 0;
    for (size_t i = 0; i < LINES; ++i) {
        int n = snprintf(buf + used, cap - used,
                         "2026-12-06T10:%02zu:%02zu,%s,%s,%u,%zu\n",
                         (i / 60) % 60, i % 60,
                         methods[i & 3U], routes[(i * 7U) & 7U],
                         (unsigned)(200U + ((i % 5U) == 0U ? 4U : 0U)),
                         (size_t)(128U + (i * 37U) % 4096U));
        if (n < 0 || used + (size_t)n >= cap) {
            fprintf(stderr, "string_parse_tokenize: buffer overflow\n");
            return 1;
        }
        used += (size_t)n;
    }
    buf[used] = '\0';

    uint64_t total_checksum = 0;
    for (int pass = 0; pass < passes; ++pass) {
        memset(ht, 0, HT_SIZE * sizeof(Bucket));
        const char *p = buf;
        const char *end = buf + used;
        while (p < end) {
            const char *nl = (const char *)memchr(p, '\n', (size_t)(end - p));
            if (!nl) nl = end;
            const char *c1 = (const char *)memchr(p, ',', (size_t)(nl - p));
            const char *c2 = c1 ? (const char *)memchr(c1 + 1, ',', (size_t)(nl - (c1 + 1))) : NULL;
            const char *c3 = c2 ? (const char *)memchr(c2 + 1, ',', (size_t)(nl - (c2 + 1))) : NULL;
            const char *c4 = c3 ? (const char *)memchr(c3 + 1, ',', (size_t)(nl - (c3 + 1))) : NULL;
            if (c1 && c2 && c3 && c4) {
                uint64_t sz = strtoull(c4 + 1, NULL, 10);
                ht_add(ht, c2 + 1, (size_t)(c3 - (c2 + 1)), sz);
                if (memcmp(c1 + 1, "POST", 4) == 0) {
                    total_checksum += sz;
                }
            }
            p = (nl < end) ? nl + 1 : end;
        }
        for (size_t i = 0; i < HT_SIZE; ++i) {
            if (ht[i].count) {
                total_checksum = (total_checksum * 1315423911ULL) ^ fnv1a(ht[i].key, strlen(ht[i].key)) ^ (ht[i].count * 17ULL) ^ ht[i].bytes ^ (uint64_t)pass;
            }
        }
    }

    free(ht);
    free(buf);
    printf("RESULT string_parse_tokenize %016llx\n", (unsigned long long)total_checksum);
    return 0;
}
