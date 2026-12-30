# Fil-C Runtime Provenance

The core Fil-C runtime (`libpizlo` / `libpas`, `filc` C runtime & headers,
`yolounwind`, and `zegarmistrz.h`) is Fil-C original/heavily-customized code
without a separate upstream release tarball. Instead of vendoring blobs into
`filc-patches`, `scripts/fetch-runtime` performs a sparse partial checkout of
the exact subdirectories below from the pinned `FILC_REPO` / `FILC_COMMIT` in
`UPSTREAM`, then applies any patches listed in `runtime/filc/series`.

## Pinned Source

- Repository: `https://github.com/pizlonator/fil-c.git`
- Branch: `deluge`
- Pinned commit: `1f20566355aa5bb949b57831d74c8137f39c0d19`

## Sparse Checkout Paths & Fil-C-Origin-Commits

### `libpas` (750 commits up to `1f20566355aa`)
Allocator, concurrent FUGC garbage collector, capability/bounds runtime, and
`libpizlo.{so,a}` build system. Recent origin commits:
- `1f20566355aa5bb949b57831d74c8137f39c0d19` 2026-12-30 Fix a heap buffer underflow issue in zargs/zcall
- `519ddc9e3a3831ad5ffdda77c0181dcce934e4f8` 2026-12-11 Versioning (bump Fil-C version banner to 0.688)
- `6f0bb8cf1235a1f5d63392b72256661c91b2d88a` 2026-12-06 Fix #387 (frame-lower slot coalescing + zdebug_dump_top_frame helper)
- `240f816f10daeb17778dae82e936414e69401f73` 2026-11-21 filc: allocation-site profiler should use pas_hash_ptr and unprefixed statics
- `ba65d3bb2693429d643a3e866af2d8f63e0627f2` 2026-11-21 filc: allocation-site profiler should use bmalloc, not libc malloc
- `8d74ec6ab1b1fcd1b177bfeb441cfe40c7a1bbd0` 2026-11-13 Fix bugs that made yosh not work on Mac
- `0c7723f3a5baaf1859cc96e6b2fc75e5cef80f9e` 2026-11-13 Fix ARM64 build
- `1c48972fcc247b1be074668089603cd13c735427` 2026-11-07 Fix the four review items in the LLVM JIT runtime and pizlonator

### `filc/include` (260 commits up to `1f20566355aa`)
Public and runtime headers installed into `pizfix/stdfil-include/` (`stdfil.h`,
`pizlonated_runtime.h`, `pizlonated_syscalls.h`, `pizlonated_eh_landing_pad.h`,
`pizlonated_math.h`, `unwind.h`, `filc_test_support.h`). Recent origin commits:
- `519ddc9e3a3831ad5ffdda77c0181dcce934e4f8` 2026-12-11 Versioning (bump FILC_VERSION in stdfil.h to 688u)
- `6f0bb8cf1235a1f5d63392b72256661c91b2d88a` 2026-12-06 Fix #387 (declare zdebug_dump_top_frame in filc_test_support.h)
- `f090ef71eb5fb8a4b0ae4f83fd34b97d00401bd4` 2026-11-07 Sprint 3: llvmpipe-on-Fil-C-JIT relink of GL processes + live desktop verification
- `ffe0059e2470d4cdc8a01c72a874fc800c207cad` 2026-11-05 Add a bunch of checks to the Fil-C runtime to make sure that you can't use the LLVM JIT API in a way that asserts (or crashes) in LLVM.
- `f383feef5c55e62e12f54073014e7a6216cb31ee` 2026-11-01 Dramatically simplify the implementation of the LLVM JIT wrappers

### `filc/src` (66 commits up to `1f20566355aa`)
Pizlonated side of `libpizlo` (`runtime.c`, `snprintf.c`, `syscall.h`,
`unwind.c`, `gcc_personality.c`, `pizlonated_eh_landing_pad.c`). Recent origin commits:
- `587d1bb8db875b5995d5a99dca388952466e0f3d` 2026-11-20 filc: route SYS_pidfd_send_signal in zsys_syscall; util-linux: safe fsopen probe
- `a8c295674428f4a83f7fc06a9dd2fe85defab6de` 2026-10-15 Add support for statmount and listmount. Also make sure we expose open_tree, move_mount, fsopen, fsconfig, fsmount, fspick, mount_setattr, statmount, and listmount via syscall(2).
- `c48d6f6cee55c633521f963219856cf5d2b45347` 2026-09-26 cosmo: stop exposing Linux-only syscalls from yolocosmo/usercosmo and the Fil-C runtime
- `3eb0af4740f73b5352f8fc44c6d8fe67fef69870` 2026-08-15 Fix #299. This adds support for oversize and misaligned atomics.

### `filc/main` (14 commits up to `1f20566355aa`)
Program entry CRT shims (`main.c` -> `filc_crt.o`/`filc_mincrt.o`, `main_jit.c`
-> `filc_jit_crt.o`/`filc_jit_mincrt.o`). Recent origin commits:
- `bc99f1d90f20a319a5aff1952ee68900e78518a6` 2026-10-31 Initial implementation of LLVM JIT support. It's really rough.
- `39ee664dbf0b7db841ae05269201e757447290ee` 2026-03-27 Make it possible to build libpas with g++, but don't make that the default.
- `8677034123570922b9d839a2a331f5775014e9f2` 2024-07-22 Fully switch Fil-C over to Linux/X86_64 and use a Musl Sando architecture

### `yolounwind` (6 commits up to `1f20566355aa`)
Un-pizlonated unwinder archive (`libyolounwind.a`) running beneath `libpizlo`.
All origin commits:
- `5acb41d4baa707656c0dec7f4235a1d1dd581bbd` 2026-09-26 cosmo: gate aarch64 x18/x28 register reservations on the cosmo flavor
- `c09c93d5d3b75ca0184eb9a3c326c3747d3dcdfe` 2026-09-26 cosmo: fix aarch64 libc++ iostream - reserve x18/x28 in every pizlonated object
- `51f8f39557fe5d4ecfa8452ef1c66983cd737431` 2026-09-26 cosmo: aarch64 Fil-C cosmo port (yolocosmo/libpas/usercosmo cross builds + driver support, qemu-verified)
- `4287de907b914b47e90f4db327c2e581df2dfd64` 2025-12-23 Fix license headers
- `cadecbb11172a9c8fb4fcf5814357c4b9f25ba42` 2025-11-19 Fix yolounwind for glibc now that we're including libyolort.
- `73dc226a9e19c2aac9750082b815d7a66fddb7b4` 2025-11-18 Use a stub unwind library instead of gcc_eh.

### `projects/zegarmistrz/include` (7 commits up to `1f20566355aa`)
Header `zegarmistrz.h` installed into `pizfix/stdfil-include/` by
`libpas/Makefile-setup`. All origin commits:
- `4f51f21dd6fab1e3fd78e74b5f96ed1869d7c4d1` 2026-11-03 Wire up zegarmistrz through the Fil-C runtime and wire it up to the simple OpenSSL tests
- `fc9ed1961af5da823121aa707a1ec50f58244b56` 2026-10-24 Teach zegarmistrz about the constant-timeliness of instuctions
- `0a86dd2a52fdd8a850932bfa9a11bb4316aac0a3` 2026-10-02 Make it easier for a guest to interact with zegarmistrz.
- `346728ea48f7c526bb0166a11e573ab28d2dc4ff` 2026-09-27 Refactor the way registers work in zegarmistrz and add tests of tainting masked/compress/expand loads/stores and make them pass.
- `8e7fa8edc9602dfb52ebb108dbd4b6f255622d24` 2026-09-27 Add zegarmistrz: a X86_64 emulator that I'll be able to use for dynamic data flow analysis.

## Local Runtime Patch Series (`runtime/filc/series`)

- `02-filc-panic-tolerate-closed-log-fd.patch` (`P1-Toolchain`, `Upstream-Candidate`):
  Tolerate unwritable or closed log file descriptors during `libpas`/Fil-C panic
  logging so memory-safety panics complete cleanly instead of recursively panicking.
- `03-filc-prctl-caps-and-dlsym-rtld-next.patch` (`P1-Toolchain`, `Upstream-Candidate`):
  Forward scalar Linux capability `prctl` options and support caller-aware
  `dlsym(RTLD_NEXT, ...)` via `zsys_dlsym_ra()`.
- `04-filc-fugc-pagemap-scan-sparse-aux-and-threshold.patch` (`P1-Toolchain`, `Upstream-Candidate`):
  Use Linux `PAGEMAP_SCAN` ioctl on `/proc/self/pagemap` (`PAGE_IS_PRESENT | PAGE_IS_SWAPPED`,
  excluding only unmapped `pte_none`/`pmd_none` holes and `PAGE_IS_PFNZERO`) for
  sparse large non-global `aux` marking (`>= 1 MiB`) and resident-aware FUGC trigger
  threshold / worker-parallelism accounting, while keeping `verse_heap_live_bytes`
  invariants and upstream bit-identical thresholds when `unpopulated == 0` or
  `FUGC_PAGEMAP_SCAN=0`. Opens `/proc/self/pagemap` once during single-threaded
  runtime init (and reopens in the `fork()` child before resuming GC), relocated
  via `F_DUPFD_CLOEXEC` to a high FD (`>= 1000` or `rlim_cur - 32`), validated
  before scan with `fstat` `(st_dev, st_ino)`, with linear fallback and no GC-thread
  `open()`/`close()`. Also forwards semantically transparent `MADV_PAGEOUT` and
  `MADV_HUGEPAGE` hints best-effort to inward-page-aligned `aux` sub-ranges.
- `05-libpas-integer-monotonic-time.patch` (`P1-Toolchain`, `Upstream-Candidate`):
  Replace floating-point `double` conversion and `pas_save/set/restore_float_environment`
  in `libpas/src/libpas/pas_monotonic_time.c` (Linux, FreeBSD, OpenBSD) with 64-bit
  integer arithmetic (`(uint64_t)ts.tv_sec * UINT64_C(1000000000) + (uint64_t)ts.tv_nsec`),
  eliminating FP-environment save/restore overhead on allocator epoch queries while
  preserving full nanosecond precision and all Fil-C safety checks.
- `06-filc-deferred-pthread-cancel.patch` (`P1-Toolchain`, `Upstream-Candidate`):
  Add `zthread_interrupt()`, `zthread_set_cancel_disabled()`, and
  `zsys_futex_timedwait_cp()` and wrap POSIX blocking cancellation-point syscalls
  in `libpas/src/libpas/filc_runtime.c` with `filc_enter_cancel_point()` /
  `filc_leave_cancel_point()` so `yolomusl`'s native `__cp_begin..__cp_end`
  cancellation stub interrupts blocking syscalls race-free without ever invoking
  `yolomusl` `pthread_exit()` or touching Fil-C frames, capabilities, or GC
  safepoints.
- `07-filc-atomic-ptr-box-mirror-lock.patch` (`P1-Toolchain`, `Upstream-Candidate`):
  Serialize out-of-band `filc_atomic_box` updates with their in-band raw pointer
  mirror writes across `filc_store_ptr_atomic_with_ptr_pair()`,
  `filc_weak_cas_ptr()`, `filc_strong_cas_ptr_with_manual_tracking()`, and
  `filc_xchg_ptr_with_manual_tracking()` using a 256-stripe cache-line-aligned
  `pas_lock` table keyed by slot address, keeping box allocation and store
  barriers outside the lock (GC- and `fork()`-safe), keeping
  `filc_load_ptr_atomic_with_manual_tracking()` lock-free, avoiding any mirror
  write on failed CAS, and installing initial atomic boxes via CAS under the
  stripe lock.
- `08-filc-kvm-ioctl-allowlist.patch` (`P1-Toolchain`, `Upstream-Candidate`):
  Intercept Linux `KVMIO` (`0xAE`) ioctls in `filc_native_zsys_ioctl()` behind a
  fail-closed allowlist (logging rejected unallowlisted KVM ioctls and
  `KVM_ENABLE_CAP` capabilities once to stderr and returning `ENOSYS`), track
  live user `mmap()` regions and protections across `mmap`/`mprotect`/`mremap`/
  `filc_unmap` with fork-safe leaf locking, validate `KVM_SET_USER_MEMORY_REGION`
  and `KVM_SET_USER_MEMORY_REGION2` `userspace_addr` across the full `memory_size`
  span against live `FILC_OBJECT_FLAG_MMAP` bounds and R/W protections (plus
  Fil-C capability bounds when present), bounds-check `KVM_GET_DIRTY_LOG`
  (failing closed with `ENOENT` and a one-time stderr log on untracked slots)/
  `KVM_CLEAR_DIRTY_LOG` `dirty_bitmap` and `KVM_X86_SET_MSR_FILTER` per-range
  MSR bitmap capabilities into stack-local copies, track dynamic `KVM_CAP_XSAVE2`
  sizes for `KVM_GET_XSAVE2`/`KVM_SET_XSAVE`, restrict `KVM_ENABLE_CAP` to
  verified scalar-only capabilities (rejecting pointer-bearing capabilities such
  as `KVM_CAP_HYPERV_ENLIGHTENED_VMCS`), validate fixed-size x86_64 KVM ioctls
  (`KVM_REINJECT_CONTROL`, `KVM_SET_VAPIC_ADDR`, `KVM_TPR_ACCESS_REPORTING`) and
  flexible-array counts against overflow, and run `KVM_RUN` directly across
  `filc_exit`/`filc_enter`.
- `09-filc-seccomp-tsync.patch` (`P1-Toolchain`, `Upstream-Candidate`):
  Add `filc_native_zsys_seccomp()` (`zsys_seccomp`) and route `SYS_seccomp` in
  `filc/src/runtime.c::zsys_syscall()` so Linux `seccomp(2)` with
  `SECCOMP_FILTER_FLAG_TSYNC` works natively under Fil-C: allowlists filter
  flags strictly (`TSYNC`, `LOG`, `SPEC_ALLOW`, `TSYNC_ESRCH`; rejects
  `NEW_LISTENER`/`USER_NOTIF` and unknown flags with `EINVAL`), validates
  capability bounds on `struct sock_fprog` and its `struct sock_filter` array
  (`1 <= len <= BPF_MAXINSNS`) and copies instructions into a native runtime
  buffer before calling the kernel, forwards `SECCOMP_GET_ACTION_AVAIL` and
  `SECCOMP_GET_NOTIF_SIZES` via stack-local copies, rejects valid
  `SECCOMP_SET_MODE_STRICT` while returning kernel-expected `EINVAL`/`EFAULT`
  on invalid probe arguments, keeps `num_threads == 1` mandatory without
  `TSYNC`, and allows multithreaded `prctl(PR_SET_NO_NEW_PRIVS, 1)` (strictly
  restrictive) while keeping `num_threads == 1` for any non-1 value.
- `10-filc-execveat.patch` (`P1-Toolchain`, `Upstream-Candidate`):
  Add `filc_native_zsys_execveat()` (`zsys_execveat`) and route `SYS_execveat`
  in `filc/src/runtime.c::zsys_syscall()` so direct `syscall(SYS_execveat, ...)`
  and `usermusl` `fexecve(3)` work natively under Fil-C: validates `dirfd`
  against reserved Fil-C FDs via `check_fd()`, capability-checks and deep-copies
  `pathname`, `argv`, and (when non-NULL) `envp` into native temporary buffers
  before calling the kernel, and strictly allowlists flags
  (`AT_EMPTY_PATH | AT_SYMLINK_NOFOLLOW`), returning `EINVAL` on any unknown
  flag bit.
- `12-filc-unsupported-syscall-enosys.patch` (`P1-Toolchain`, `Upstream-Candidate`):
  Return `-1` with application `errno` set to `ENOSYS` for syscall numbers
  outside the checked dispatcher. Existing wrappers continue to validate their
  arguments before any kernel call.
- `13-filc-checked-prlimit.patch` (`P1-Toolchain`, `Upstream-Candidate`):
  Validate the optional new and old resource-limit buffers separately before
  one Linux prlimit64 call. The kernel checks the requested process and limit.
- `15-filc-kvm-pin-guest-memory.patch` (`P1-Toolchain`, `Upstream-Candidate`):
  KVM accesses guest memory at any time after `KVM_SET_USER_MEMORY_REGION`
  returned. `filc_pin_object()` keeps the object alive until the process ends,
  because the runtime cannot tell when the last descriptor of the VM is closed.
  After `munmap()`, only the address range stays reserved. The table of user
  mappings now takes part in the weak census of the GC, so a dead object cannot
  be registered. `KVM_GET_DIRTY_LOG` writes to a buffer that ends at an
  inaccessible page. It returns `EFAULT` if the slot is larger than recorded.
- `16-filc-signal-during-swapcontext.patch` (`P1-Toolchain`, `Submitted`):
  `swapcontext()` and `setcontext()` switch the stack before the runtime sets
  its new limit. A signal in between was mistaken for a stack overflow. The
  lower one of the two limits now applies during the switch. Submitted as
  [PR #421](https://github.com/pizlonator/fil-c/pull/421).
- `17-filc-thread-exit-in-fiber.patch` (`P1-Toolchain`, `Submitted`):
  A thread can exit after `swapcontext()` or `setcontext()` took it to a fiber.
  Its own context stayed runnable, its suspended fibers were not scanned, and
  the exit ran on the stack of the fiber. The GC then read stacks that were gone
  and freed live objects. The runtime now cleans up all three. Submitted as
  [PR #422](https://github.com/pizlonator/fil-c/pull/422).
- `18-filc-syscall-int-result.patch` (`P1-Toolchain`, `Submitted`):
  `syscall()` read the result of every wrapper as a `long`. Most wrappers return
  `int` and only set the low half, so an error was 4294967295 instead of -1 and
  a check for a negative result missed it. The dispatcher now reads the type that
  the wrapper returns. Submitted as
  [PR #416](https://github.com/pizlonator/fil-c/pull/416).
- `19-filc-fanotify.patch` (`P1-Toolchain`, `Submitted`):
  `fanotify_init()` and `fanotify_mark()` only existed for glibc, a program with
  musl was stopped. They now work with both. The path of `fanotify_mark()` can be
  `NULL`, for example with `FAN_MARK_FLUSH`. Submitted as
  [PR #410](https://github.com/pizlonator/fil-c/pull/410).
- `20-filc-optional-null-arguments.patch` (`P1-Toolchain`, `Submitted`):
  Linux allows a `NULL` path for `utimensat()`, `futimesat()` and `acct()` and a
  `NULL` result for `clock_getres()`. The runtime stopped the program. musl calls
  `utimensat()` like this in `futimens()`. `quotactl()` did not recognize its
  commands because of a signed shift. Submitted as
  [PR #412](https://github.com/pizlonator/fil-c/pull/412) and
  [PR #409](https://github.com/pizlonator/fil-c/pull/409).
- `21-filc-linux-syscalls.patch` (`P1-Toolchain`, `Submitted`):
  Adds `sync_file_range()`, passes the CPU argument of `membarrier()` on and lets
  `syscall()` reach `preadv2`, `pwritev2`, `sync_file_range` and `membarrier`.
  Submitted as [PR #417](https://github.com/pizlonator/fil-c/pull/417).
- `22-filc-signal-queue-syscalls.patch` (`P1-Toolchain`, `Submitted`):
  Adds `rt_sigqueueinfo` and `rt_tgsigqueueinfo` for `syscall()`, because libc has
  no function that sends a complete `siginfo_t`. Submitted with
  [PR #419](https://github.com/pizlonator/fil-c/pull/419).
- `23-filc-fibers-change-threads.patch` (`P1-Toolchain`, `Fil-C-Specific`):
  Lets a fiber from `makecontext()` continue on another thread. Each fiber has its
  own thread-shaped state, which stays valid while the fiber is suspended. The
  context of a thread's own stack still belongs to that thread. Needs
  `llvm/13-filc-fibers-change-threads.patch`.

## Other Runtime Components

- `compiler-rt` (`crtbegin.o`, `crtend.o`, `libyolort.a`): built unpatched from
  the pinned LLVM release tree (`scripts/fetch --sparse`).
- `libc++` and `libc++abi`: built from the pinned LLVM release tree with
  `runtime/cxx/01-libcxx-libcxxabi-filc.patch` applied.
