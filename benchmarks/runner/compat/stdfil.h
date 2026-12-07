#ifndef FILC_BENCH_COMPAT_STDFIL_H
#define FILC_BENCH_COMPAT_STDFIL_H

/* Host-clang fallback only (searched via -idirafter, so Fil-C always uses
 * its own <stdfil.h> from the toolchain sysroot). Upstream richards.c
 * includes <stdfil.h> for zgc_alloc() startup allocations and zprintf()
 * result output. */
#include <stdio.h>
#include <stdlib.h>

static inline void *zgc_alloc(size_t count) {
    return calloc(1, count);
}

#define zprintf printf

#ifdef __APPLE__
/* macOS <stdlib.h> transitively declares wait(int *), colliding with
 * richards.c's own wait(void). */
#define wait richards_wait
#endif

#endif
