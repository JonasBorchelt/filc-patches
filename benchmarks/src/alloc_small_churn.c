/* SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
 *
 * Group 1 (alloc): Small-object malloc/free burst and ringbuffer churn.
 * Exercises allocator fast-path throughput across 16..256 byte allocations.
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define RING_SIZE 4096
#define TOTAL_OPS 20000000

static uint64_t xorshift64(uint64_t *state) {
    uint64_t x = *state;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    *state = x;
    return x;
}

int main(int argc, char **argv) {
    uint64_t total_ops = TOTAL_OPS;
    if (argc > 1) {
        unsigned long long v = strtoull(argv[1], NULL, 10);
        if (v > 0) total_ops = (uint64_t)v;
    }

    unsigned char *ring[RING_SIZE];
    size_t sizes[RING_SIZE];
    memset(ring, 0, sizeof(ring));
    memset(sizes, 0, sizeof(sizes));

    uint64_t rng = 0x9e3779b97f4a7c15ULL;
    uint64_t checksum = 0;

    for (uint64_t i = 0; i < total_ops; ++i) {
        size_t slot = (size_t)(i & (RING_SIZE - 1));
        if (ring[slot] != NULL) {
            checksum ^= (uint64_t)ring[slot][0] + ((uint64_t)ring[slot][sizes[slot] - 1] << 8);
            checksum = (checksum * 1099511628211ULL) ^ sizes[slot];
            free(ring[slot]);
        }
        uint64_t r = xorshift64(&rng);
        size_t sz = 16 + (size_t)(r & 240ULL); /* 16..256 bytes */
        unsigned char *p = (unsigned char *)malloc(sz);
        if (!p) {
            fprintf(stderr, "alloc_small_churn: OOM at op %llu\n", (unsigned long long)i);
            return 1;
        }
        p[0] = (unsigned char)(r & 0xffU);
        p[sz - 1] = (unsigned char)((r >> 8) & 0xffU);
        ring[slot] = p;
        sizes[slot] = sz;
    }

    for (size_t slot = 0; slot < RING_SIZE; ++slot) {
        if (ring[slot] != NULL) {
            checksum ^= (uint64_t)ring[slot][0] + ((uint64_t)ring[slot][sizes[slot] - 1] << 8);
            free(ring[slot]);
        }
    }

    printf("RESULT alloc_small_churn %016llx\n", (unsigned long long)checksum);
    return 0;
}
