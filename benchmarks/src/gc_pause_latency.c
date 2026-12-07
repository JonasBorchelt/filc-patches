/* SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
 *
 * Group 2 (gc): Mutator pause-latency histogram benchmark.
 * Maintains a live object ring pointing into a persistent live anchor graph
 * while running 80,000 timed batches of 256 allocations and pointer
 * dereferences. Prints a deterministic RESULT checksum plus a dedicated
 * GC_PAUSE_US percentile line (p50/p95/p99/p999/max in us).
 *
 * Optional argv[1] overrides the batch count (minimum 10) for fast smoke runs.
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
#define ANCHOR_COUNT 1024
#define DEFAULT_BATCHES 80000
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

int main(int argc, char **argv) {
    size_t batches = DEFAULT_BATCHES;
    if (argc > 1) {
        unsigned long long v = strtoull(argv[1], NULL, 10);
        if (v >= 10ULL && v <= 1000000ULL) batches = (size_t)v;
    }

    Obj **anchors = (Obj **)calloc(ANCHOR_COUNT, sizeof(Obj *));
    Obj **ring = (Obj **)calloc(LIVE_RING, sizeof(Obj *));
    uint64_t *batch_ns = (uint64_t *)malloc(batches * sizeof(uint64_t));
    if (!anchors || !ring || !batch_ns) {
        fprintf(stderr, "gc_pause_latency: init OOM\n");
        return 1;
    }

    /* Persistent live anchor graph: outlives every ring entry so ring[i]->peer
     * always references a valid live heap object while forcing GC graph tracing. */
    for (size_t i = 0; i < ANCHOR_COUNT; ++i) {
        Obj *a = (Obj *)malloc(sizeof(Obj));
        if (!a) {
            fprintf(stderr, "gc_pause_latency: anchor OOM\n");
            return 1;
        }
        a->peer = NULL;
        a->a = (uint64_t)(i + 1) * 11400714819323198485ULL;
        a->b = a->a ^ 0x5a5a5a5a5a5a5a5aULL;
        a->c = a->a + a->b;
        anchors[i] = a;
    }
    for (size_t i = 0; i < ANCHOR_COUNT; ++i) {
        anchors[i]->peer = anchors[(i + 1) & (ANCHOR_COUNT - 1)];
    }

    for (size_t i = 0; i < LIVE_RING; ++i) {
        Obj *o = (Obj *)malloc(sizeof(Obj));
        if (!o) {
            fprintf(stderr, "gc_pause_latency: warmup OOM\n");
            return 1;
        }
        o->peer = anchors[i & (ANCHOR_COUNT - 1)];
        o->a = (uint64_t)i * 2654435761ULL;
        o->b = o->a ^ 0xa5a5a5a5a5a5a5a5ULL;
        o->c = o->a + o->b;
        ring[i] = o;
    }

    uint64_t checksum = 0xfeedfacecafebeefULL;
    size_t cursor = 0;

    for (size_t b = 0; b < batches; ++b) {
        uint64_t t0 = now_ns();
        for (size_t k = 0; k < OPS_PER_BATCH; ++k) {
            size_t slot = (cursor++) & (LIVE_RING - 1);
            Obj *old = ring[slot];
            if (old) {
                checksum ^= old->c;
                if (old->peer) {
                    checksum += old->peer->a;
                    if (old->peer->peer) checksum ^= old->peer->peer->b;
                }
                free(old);
            }
            Obj *n = (Obj *)malloc(sizeof(Obj));
            if (!n) {
                fprintf(stderr, "gc_pause_latency: batch OOM\n");
                return 1;
            }
            size_t anchor_slot = (slot * 131U + b) & (ANCHOR_COUNT - 1);
            n->peer = anchors[anchor_slot];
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
            if (ring[i]->peer) checksum += ring[i]->peer->a;
            free(ring[i]);
        }
    }
    for (size_t i = 0; i < ANCHOR_COUNT; ++i) {
        if (anchors[i]) {
            checksum ^= anchors[i]->c;
            free(anchors[i]);
        }
    }

    qsort(batch_ns, batches, sizeof(uint64_t), cmp_u64);
    double p50  = (double)batch_ns[(batches * 50) / 100] / 1000.0;
    double p95  = (double)batch_ns[(batches * 95) / 100] / 1000.0;
    double p99  = (double)batch_ns[(batches * 99) / 100] / 1000.0;
    double p999 = (double)batch_ns[(batches * 999) / 1000] / 1000.0;
    double pmax = (double)batch_ns[batches - 1] / 1000.0;

    free(batch_ns);
    free(ring);
    free(anchors);

    printf("RESULT gc_pause_latency %016llx\n", (unsigned long long)checksum);
    printf("GC_PAUSE_US p50=%.3f p95=%.3f p99=%.3f p999=%.3f max=%.3f batches=%zu\n",
           p50, p95, p99, p999, pmax, batches);
    return 0;
}
