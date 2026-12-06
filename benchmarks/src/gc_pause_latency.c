/* SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
 *
 * Group 2 (gc): Mutator pause-latency histogram benchmark.
 * Maintains a live object ring while running 20,000 timed batches of 256
 * allocations and pointer dereferences. Prints a deterministic RESULT checksum
 * plus a dedicated GC_PAUSE_US percentile line (p50/p95/p99/p999/max in us).
 */
#define _POSIX_C_SOURCE 200809L

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

typedef struct Obj {
    struct Obj *peer;
    uint64_t a;
    uint64_t b;
    uint64_t c;
} Obj;

#define LIVE_RING 65536
#define BATCHES 80000
#define OPS_PER_BATCH 256

static int cmp_u64(const void *pa, const void *pb) {
    uint64_t a = *(const uint64_t *)pa;
    uint64_t b = *(const uint64_t *)pb;
    return (a > b) - (a < b);
}

static uint64_t now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

int main(void) {
    Obj **ring = (Obj **)calloc(LIVE_RING, sizeof(Obj *));
    uint64_t *batch_ns = (uint64_t *)malloc(BATCHES * sizeof(uint64_t));
    if (!ring || !batch_ns) {
        fprintf(stderr, "gc_pause_latency: init OOM\n");
        return 1;
    }

    for (size_t i = 0; i < LIVE_RING; ++i) {
        Obj *o = (Obj *)malloc(sizeof(Obj));
        if (!o) {
            fprintf(stderr, "gc_pause_latency: warmup OOM\n");
            return 1;
        }
        o->peer = ring[i > 0 ? i - 1 : 0];
        o->a = (uint64_t)i * 2654435761ULL;
        o->b = o->a ^ 0xa5a5a5a5a5a5a5a5ULL;
        o->c = o->a + o->b;
        ring[i] = o;
    }

    uint64_t checksum = 0xfeedfacecafebeefULL;
    size_t cursor = 0;

    for (size_t b = 0; b < BATCHES; ++b) {
        uint64_t t0 = now_ns();
        for (size_t k = 0; k < OPS_PER_BATCH; ++k) {
            size_t slot = (cursor++) & (LIVE_RING - 1);
            Obj *old = ring[slot];
            if (old) {
                checksum ^= old->c;
                if (old->peer) checksum += old->peer->a;
                free(old);
            }
            Obj *n = (Obj *)malloc(sizeof(Obj));
            if (!n) {
                fprintf(stderr, "gc_pause_latency: batch OOM\n");
                return 1;
            }
            size_t peer_slot = (slot + 131U) & (LIVE_RING - 1);
            n->peer = ring[peer_slot];
            n->a = (uint64_t)(b * OPS_PER_BATCH + k);
            n->b = n->a * 6364136223846793005ULL + 1ULL;
            n->c = n->a ^ n->b;
            ring[slot] = n;
        }
        uint64_t t1 = now_ns();
        batch_ns[b] = (t1 >= t0) ? (t1 - t0) : 0ULL;
    }

    for (size_t i = 0; i < LIVE_RING; ++i) {
        if (ring[i]) {
            checksum ^= ring[i]->c;
            free(ring[i]);
        }
    }

    qsort(batch_ns, BATCHES, sizeof(uint64_t), cmp_u64);
    double p50  = (double)batch_ns[(BATCHES * 50) / 100] / 1000.0;
    double p95  = (double)batch_ns[(BATCHES * 95) / 100] / 1000.0;
    double p99  = (double)batch_ns[(BATCHES * 99) / 100] / 1000.0;
    double p999 = (double)batch_ns[(BATCHES * 999) / 1000] / 1000.0;
    double pmax = (double)batch_ns[BATCHES - 1] / 1000.0;

    free(batch_ns);
    free(ring);

    printf("RESULT gc_pause_latency %016llx\n", (unsigned long long)checksum);
    printf("GC_PAUSE_US p50=%.3f p95=%.3f p99=%.3f p999=%.3f max=%.3f batches=%d\n",
           p50, p95, p99, p999, pmax, BATCHES);
    return 0;
}
