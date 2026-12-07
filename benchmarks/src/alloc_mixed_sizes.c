/* SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
 *
 * Group 1 (alloc): Mixed-size malloc/realloc/free workload (32 B .. 64 KiB).
 * Deterministic xorshift64 size distribution with periodic realloc growth.
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define SLOTS 1024
#define TOTAL_OPS 4000000

static uint64_t xorshift64(uint64_t *state) {
    uint64_t x = *state;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    *state = x;
    return x;
}

static size_t pick_size(uint64_t r) {
    unsigned bucket = (unsigned)(r & 15U);
    if (bucket < 8) return 32 + (size_t)((r >> 4) & 223U);          /* 32..255 B */
    if (bucket < 13) return 256 + (size_t)((r >> 4) & 3839U);       /* 256..4095 B */
    if (bucket < 15) return 4096 + (size_t)((r >> 4) & 12287U);     /* 4..16 KiB */
    return 16384 + (size_t)((r >> 4) & 49151U);                     /* 16..64 KiB */
}

int main(int argc, char **argv) {
    uint64_t total_ops = TOTAL_OPS;
    if (argc > 1) {
        unsigned long long v = strtoull(argv[1], NULL, 10);
        if (v > 0) total_ops = (uint64_t)v;
    }

    unsigned char *ptrs[SLOTS];
    size_t lens[SLOTS];
    memset(ptrs, 0, sizeof(ptrs));
    memset(lens, 0, sizeof(lens));

    uint64_t rng = 0xd1b54a32d192ed03ULL;
    uint64_t checksum = 0x123456789abcdef0ULL;

    for (uint64_t i = 0; i < total_ops; ++i) {
        uint64_t r = xorshift64(&rng);
        size_t slot = (size_t)(r % SLOTS);
        if (ptrs[slot] != NULL && ((r >> 16) & 3U) == 0U && lens[slot] < 32768U) {
            size_t new_sz = lens[slot] * 2U;
            unsigned char *q = (unsigned char *)realloc(ptrs[slot], new_sz);
            if (!q) {
                fprintf(stderr, "alloc_mixed_sizes: realloc OOM\n");
                return 1;
            }
            q[new_sz - 1] = (unsigned char)(q[0] ^ (unsigned char)(i & 0xffU));
            ptrs[slot] = q;
            lens[slot] = new_sz;
        } else {
            if (ptrs[slot] != NULL) {
                checksum = (checksum * 1315423911ULL) ^ ptrs[slot][0] ^ ((uint64_t)ptrs[slot][lens[slot] - 1] << 12) ^ lens[slot];
                free(ptrs[slot]);
            }
            size_t sz = pick_size(r >> 20);
            unsigned char *p = (unsigned char *)malloc(sz);
            if (!p) {
                fprintf(stderr, "alloc_mixed_sizes: malloc OOM\n");
                return 1;
            }
            p[0] = (unsigned char)(r & 0xffU);
            p[sz / 2] = (unsigned char)((r >> 8) & 0xffU);
            p[sz - 1] = (unsigned char)((r >> 16) & 0xffU);
            ptrs[slot] = p;
            lens[slot] = sz;
        }
    }

    for (size_t s = 0; s < SLOTS; ++s) {
        if (ptrs[s] != NULL) {
            checksum ^= (uint64_t)ptrs[s][0] + ((uint64_t)ptrs[s][lens[s] - 1] << 8) + lens[s];
            free(ptrs[s]);
        }
    }

    printf("RESULT alloc_mixed_sizes %016llx\n", (unsigned long long)checksum);
    return 0;
}
