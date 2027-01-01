# liboqs

The port builds the upstream default algorithm selection using generic C
backends without OpenSSL. Classic McEliece is explicitly disabled, matching
the upstream default. The shared build installs the headers, pkg-config
metadata, and CMake package. A second build supplies `liboqs.a` without
overwriting the shared library's CMake export.

The OpenSSH `sntrup761` C source keeps its existing inline assembly, which
forms part of its constant-time arithmetic. The build check lists this
one file as an explicit exception. The BIKE comparison and benchmark
patches, consumer tests, and object selections draw on an independent
Fil-C port review draft.

The release archive is pinned by SHA-256. GitHub did not publish an archive
signature for this release. The source verifier checks the OpenPGP signature
on the pinned release commit and compares the archive with that commit's Git
export. [Upstream release](https://github.com/open-quantum-safe/liboqs/releases/tag/0.17.0)

The port runs the upstream KEM and signature round trips for every enabled
algorithm. Standard builds exercise SLH-DSA with the short upstream round
trip and every pinned ACVP rejection case. A variant with only accepting
verification cases runs one of them. ML-KEM-1024 runs the complete
upstream deterministic KAT and all 80 pinned ACVP cases, including key
validation. Pure SLH-DSA-SHAKE-256s runs all 66 pinned ACVP cases, including
10 key generations, 28 signatures, and 28 verifications. Four of those
verifications must accept and 24 must reject. Other KEM and signature KATs
keep the single-case upstream digest checks and the ML-DSA external-`mu`
ACVP checks.

Set `FILC_PORT_OQS_FULL_TESTS=1` on a ports run for the extended SLH-DSA
correctness tests and all 1,248 pinned SLH-DSA ACVP cases. A run on
1 January 2027 passed an earlier version of this scope, with the extended
round trips and representative ACVP cases. The full pinned sets for
ML-KEM-1024 and SLH-DSA-SHAKE-256s are part of both scopes.

The port checks all pairs of four BIKE integer boundary values. A consumer
links and runs against the installed shared and static libraries and uses
`find_package(liboqs CONFIG REQUIRED)` for the CMake check. The upstream
stateful signature options remain at their defaults.

The pinned NIST ACVP catalog has verification cases for all 156 SLH-DSA
variants. [NIST ACVP v1.1.0.42](https://github.com/usnistgov/ACVP-Server/releases/tag/v1.1.0.42)
For the 120 prehash variants below, the cases all expect rejection.
The test compares coverage against the
[pinned list of algorithm identifiers](files/slh-dsa-rejection-only.txt).
Each listed variant runs its ACVP rejection cases and a round trip, which
also checks that a truncated signature is rejected. The extended run adds
all signing vectors and the upstream rejection test with a modified message.

| Prehash | SHA2 parameter sets with rejection-only vectors | SHAKE parameter sets with rejection-only vectors |
| --- | --- | --- |
| SHA2-224 | 128f, 128s, 192f, 192s, 256s | 128f, 128s, 192f, 192s, 256s |
| SHA2-256 | 128s, 192f, 256f, 256s | 128f, 128s, 192f, 192s, 256s |
| SHA2-384 | 128f, 128s, 192f, 192s, 256s | 128f, 128s, 192f, 192s, 256f, 256s |
| SHA2-512/224 | 128f, 128s, 192s, 256f, 256s | 128f, 192f, 192s, 256f, 256s |
| SHA2-512/256 | 128f, 128s, 192f, 256f, 256s | 192f, 192s, 256f |
| SHA2-512 | 128f, 192s, 256f | 128f, 128s, 192f, 192s, 256f, 256s |
| SHA3-224 | 128f, 128s, 192f, 192s, 256f, 256s | 128f, 128s, 192f, 192s, 256f, 256s |
| SHA3-256 | 128f, 128s, 192f, 192s, 256f, 256s | 128f, 128s, 192f, 256f |
| SHA3-384 | 128s, 192f, 192s, 256f | 128f, 128s, 256f, 256s |
| SHA3-512 | 128f, 128s, 192f, 192s, 256f, 256s | 128s, 192s, 256f, 256s |
| SHAKE-128 | 128f, 128s, 192f, 192s, 256f, 256s | 128f, 128s, 192f, 192s, 256f, 256s |
| SHAKE-256 | 128f, 192f, 192s, 256f | 128f, 128s, 192f, 192s, 256f, 256s |

The build check records active empty assembly barriers and saves the
selected Fil-C function bodies (`pizlonatedFIP…`), their objects, and a
branch and integer division count under `_build/filc-constant-time`.
If `FILC_REPORT_ARCHIVE_DIR` is set, this directory is archived there.

The results below come from a review of the x86-64 objects of the run on
1 January 2027. The implementation symbols were disassembled.

| Function body | Conditional branches | Checked implementation behavior |
| --- | ---: | --- |
| `OQS_MEM_secure_bcmp` | 12 | Combines byte differences through XOR and OR over its public length. |
| Kyber1024 `verify` | 12 | Accumulates differences over the public length and converts the result to a bit with a condition-code instruction. |
| Kyber1024 `cmov` / `cmov_int16` | 13 / 5 | Uses a register mask for selection. The scalar 16-bit body has only Fil-C safety branches. |
| NTRU HPS4096821 `cmov` | 13 | Uses an XOR/AND mask update over the public range. |
| FrodoKEM-1344-SHAKE `ct_verify` | 12 | Accumulates 16-bit differences with XOR and OR over the public range. |
| ML-KEM-1024 `poly_frommsg` | 14 | Converts message bits to coefficients using shifts and masks inside fixed-size loops. |
| ML-KEM-1024 `poly_compress_d5` / `poly_compress_d11` | 17 / 17 | Uses multiply/shift arithmetic with fixed loop bounds. |
| ML-KEM-1024 `dec` | 89 | Key validation and Fil-C checks branch. The valid-key path accumulates the ciphertext comparison over 1,568 bytes and selects the 32-byte result with a mask. |

The selected bodies contain zero integer divisions. The counts include
Fil-C's runtime checks as well as the algorithm's control flow. This
review covers the listed bodies and the stated operations only.

The benchmark runs the upstream speed programs with the same generic C
configuration and `-O2` under Fil-C and host Clang. Each operation runs
for at least three seconds on the same runner. The benchmarks run before
the functional tests. Both compiler outputs are saved in `benchmarks.txt`
inside the object archive.

The library includes MIT, Apache-2.0, BSD-3-Clause, and public-domain code.
The portable ML-KEM and SLH-DSA sources allow Apache-2.0, ISC, or MIT.
The package collects a copy of each distinct vendored license or notice
and includes the licensing headers for those two implementations and the
XKCP endian helper. The NIST random generator is used by the KAT programs
and its separate notice is included with the source distribution.
