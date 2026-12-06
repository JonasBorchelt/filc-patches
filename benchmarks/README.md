# Fil-C Benchmark Suite (`filc-patches`)

Reproducible performance and memory benchmark harness for `filc-patches`
(an unofficial Fil-C distribution), comparing Fil-C builds against standard
host `clang` builds of the exact same source code.

## Metrics & Overhead-Index

Every workload is compiled and executed with both Fil-C and standard host
`clang` using identical compiler optimization flags. For each workload the
harness records:

- **Wall time ratio** (`median(Fil-C) / median(clang)`)
- **CPU time ratio** (`median(ru_utime + ru_stime, Fil-C) / median(ru_utime + ru_stime, clang)`), capturing concurrent FUGC collector thread work in addition to wall-clock time
- **Peak RSS ratio** (`median(ru_maxrss, Fil-C) / median(ru_maxrss, clang)` in KiB via Linux `wait4`)
- **GC pause latency percentiles** (`p50`, `p95`, `p99`, `p99.9`, `max` in microseconds for `gc_pause_latency`), stored separately from wall-clock time

Group factors are the geometric mean of workload ratios within each group.
The **Overhead-Index (lower is better)** is the equal-weighted geometric mean
of the 6 timing group wall-time factors (`alloc`, `gc`, `pointer`, `compute`,
`strings`, `interpreters`), normalized to `0.1.10 = 100`:

```text
overhead_index(version) = 100.0 * overall_wall_factor(version) / overall_wall_factor(0.1.10)
```

Lower values indicate lower overhead relative to host `clang`.

## Measurement Methodology

- **Execution host:** Dedicated x86-64 KVM virtual machine with fixed CPU affinity (`taskset -c 0-3` by default, configurable via `FILC_BENCH_CPUS`).
- **Drift mitigation:** Because the benchmark runner executes inside a virtual machine, each workload runs 1 unmeasured warmup per side followed by 5 measured repetitions in alternating AB/BA order (`Fil-C, clang`, then `clang, Fil-C`, ...), summarized by median alongside min, max, span, and all raw values.
- **Reference stability:** The CI container image is pinned by exact OCI digest, and both the container digest and host `clang --version` are recorded in every JSON run entry. Any change in container image or host `clang` requires re-measuring all compared versions.
- **Correctness gate:** Every workload validates its deterministic checksum. Fil-C and `clang` must produce identical normalized output with exit code `0` and no Fil-C runtime panic on every repetition; any mismatch aborts the run without writing JSON output.
- **Versioned append-only storage:** Results are stored in `<output-dir>/<version>.json` under an exclusive file lock. Repeated runs append a new entry to `runs[]` rather than overwriting previous measurements.
- **Release baseline:** `0.1.10` is loaded strictly from a local release archive directory (`--release-dir` / `FILC_RELEASE_ARCHIVE_DIR/0.1.10`), verified against `SHA256SUMS` and `MANIFEST`, and never downloaded from external hosts.

## Measurement Groups (7)

1. **`alloc` (Alloc-Tempo):** `benchmarks/src/alloc_small_churn.c`, `benchmarks/src/alloc_mixed_sizes.c` (`-O3`).
2. **`gc` (GC-Durchsatz & Pausen):** `benchmarks/src/gc_throughput.c`, `benchmarks/src/gc_pause_latency.c` (`-O3`).
3. **`pointer` (Zeigerlastiger Code):** Pinned upstream `filc/benchmarks/{binarytrees.cpp,richards.c,deltablue.c}` (`UPSTREAM_PINS.json`, commit `50133d7eaa61`).
4. **`compute` (Rechnen):** Pinned upstream `filc/benchmarks/{n-body-2.c,n-body.c,spectralnorm.c,fannkuch-redux-2.cpp}` (`UPSTREAM_PINS.json`).
5. **`strings` (Strings & Text):** `benchmarks/src/string_parse_tokenize.c`, `benchmarks/src/json_lexer_utf8.c` (`-O3`).
6. **`interpreters` (Lua, Python, Ruby 4.0, PHP 8.5):**
   - **Lua 5.4.7:** Unmodified upstream tarball built with Fil-C vs. host `clang`.
   - **Python 3.12.16:** Same pinned tarball. Fil-C builds with `--without-pymalloc --without-freelists` (required by Fil-C's memory model); host `clang` keeps standard CPython allocators.
   - **Ruby 4.0.10:** Same pinned tarball. Both sides disable JIT (`--disable-yjit --disable-zjit`) for interpreter-to-interpreter comparison.
   - **PHP 8.5.13:** Same pinned tarball. Both sides disable OPcache JIT, PCRE JIT, and asm fibers (`--disable-opcache-jit --without-pcre-jit --disable-fiber-asm`); host `clang` keeps standard Zend memory management.
7. **`memory` (Peak-RSS):** Geometric mean of `wait4(ru_maxrss)` Peak-RSS ratios across all workloads in groups 1 to 6, plus per-workload KiB medians.
