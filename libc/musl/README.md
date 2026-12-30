# libc/musl

Maintained Fil-C patch series for both musl variants against upstream
`musl` commit `9fa28ece75d8a2191de7c5bb53bed224c5947417` (v1.2.6, pinned in
`UPSTREAM`), with zero vendored musl source files.

- `yolomusl/`: un-pizlonated underlying libc (`libyoloc.so`, `libyoloc.a`,
  `ld-fil1-<arch>.so`, CRT objects) used beneath `libpizlo`.
- `usermusl/`: pizlonated userland libc (`libc.so`, `libc.a`, headers)
  compiled with Fil-C `clang -yolo-assembler` and routed through `zsys_*`.

## Usage

```sh
./scripts/apply-musl yolomusl .work/yolomusl
./scripts/apply-musl usermusl .work/usermusl
```

`01-usermusl-filc.patch` and `01-yolomusl-filc.patch` carry
`Fil-C-Origin-Commits` headers with the exact `pizlonator/fil-c` commits. The
other patches of each series build on them and name their upstream status.
