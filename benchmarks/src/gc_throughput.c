/* SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
 *
 * Group 2 (gc): GC throughput benchmark.
 * Maintains a persistent ~12 MiB live pointer graph while allocating and
 * retiring waves of short-lived linked nodes to force sustained marking and
 * sweeping under Fil-C FUGC (and equivalent malloc/free work under clang).
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

typedef struct LiveNode {
    struct LiveNode *left;
    struct LiveNode *right;
    uint64_t payload[6];
} LiveNode;

typedef struct TempNode {
    struct TempNode *next;
    uint64_t v0;
    uint64_t v1;
    uint64_t v2;
} TempNode;

#define LIVE_DEPTH 17
#define ROUNDS 1200
#define TEMP_PER_ROUND 8192

static LiveNode *build_live(int depth, uint64_t id) {
    LiveNode *n = (LiveNode *)malloc(sizeof(LiveNode));
    if (!n) {
        fprintf(stderr, "gc_throughput: live OOM\n");
        exit(1);
    }
    for (int k = 0; k < 6; ++k)
        n->payload[k] = id * 2654435761ULL + (uint64_t)k;
    if (depth > 0) {
        n->left = build_live(depth - 1, id * 2 + 1);
        n->right = build_live(depth - 1, id * 2 + 2);
    } else {
        n->left = NULL;
        n->right = NULL;
    }
    return n;
}

static uint64_t verify_and_free_live(LiveNode *n) {
    if (!n) return 0;
    uint64_t h = n->payload[0] ^ n->payload[5];
    h ^= verify_and_free_live(n->left) * 31ULL;
    h ^= verify_and_free_live(n->right) * 131ULL;
    free(n);
    return h;
}

static uint64_t mutate_path(LiveNode *root, uint64_t mask) {
    LiveNode *cur = root;
    uint64_t sum = 0;
    while (cur) {
        sum += cur->payload[0];
        cur->payload[1] ^= mask;
        cur = (mask & 1ULL) ? cur->right : cur->left;
        mask >>= 1;
    }
    return sum;
}

int main(int argc, char **argv) {
    uint64_t rounds = ROUNDS;
    if (argc > 1) {
        unsigned long long v = strtoull(argv[1], NULL, 10);
        if (v > 0) rounds = (uint64_t)v;
    }

    LiveNode *root = build_live(LIVE_DEPTH, 1);
    uint64_t acc = 0;

    for (uint64_t r = 0; r < rounds; ++r) {
        TempNode *head = NULL;
        for (uint64_t i = 0; i < TEMP_PER_ROUND; ++i) {
            TempNode *t = (TempNode *)malloc(sizeof(TempNode));
            if (!t) {
                fprintf(stderr, "gc_throughput: temp OOM\n");
                return 1;
            }
            t->next = head;
            t->v0 = r * 100003ULL + i;
            t->v1 = t->v0 ^ 0x55aa55aa55aa55aaULL;
            t->v2 = t->v0 + t->v1;
            head = t;
        }
        acc ^= mutate_path(root, r * 0x9e3779b97f4a7c15ULL);
        while (head) {
            TempNode *next = head->next;
            acc = (acc * 1099511628211ULL) ^ head->v2;
            free(head);
            head = next;
        }
    }

    acc ^= verify_and_free_live(root);
    printf("RESULT gc_throughput %016llx\n", (unsigned long long)acc);
    return 0;
}
