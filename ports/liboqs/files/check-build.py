#!/usr/bin/env python3
"""Collect the active empty barriers and the ML-KEM-1024 object review material."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import tarfile
import tempfile


ASM = re.compile(r'\b(?:asm|__asm|__asm__)(?:\s+(?:volatile|__volatile|__volatile__|inline|goto))*\s*\(\s*("([^"\\]|\\.)*")')
SOURCE_LINE = re.compile(r'^#\s+(\d+)\s+"([^"]+)"')
MLKEM = "mlkem-native_ml-kem-1024_ref/mlkem/src"
SNTRUP = Path("src/kem/ntruprime/sntrup761_openssh/sntrup761.c")
SYMBOLS = {
    f"src/kem/ml_kem/{MLKEM}/compress.c": ("poly_frommsg", "poly_compress_d5", "poly_compress_d11"),
    f"src/kem/ml_kem/{MLKEM}/kem.c": ("dec",),
    "src/common/common.c": ("OQS_MEM_secure_bcmp",),
    "src/kem/kyber/pqcrystals-kyber_kyber1024_ref/verify.c": ("verify", "cmov", "cmov_int16"),
    "src/kem/ntru/pqclean_ntruhps4096821_clean/cmov.c": ("cmov",),
    "src/kem/frodokem/external/frodo/frodo1344shake.c": ("ct_verify",),
}
FILC_IMPLEMENTATION = re.compile(r"^pizlonatedFIP\d+_")


def verify_config(build):
    header = build / "include" / "oqs" / "oqsconfig.h"
    enabled = set(re.findall(r"^#define +(OQS_\w+) +1\s*$", header.read_text(), re.MULTILINE))
    expected = {"OQS_ENABLE_KEM_ml_kem_1024", "OQS_ENABLE_SIG_slh_dsa_pure_shake_256s"}
    forbidden = {
        "OQS_DIST_BUILD", "OQS_USE_OPENSSL", "OQS_ENABLE_KEM_CLASSIC_MCELIECE",
        "OQS_USE_CUPQC", "OQS_USE_ICICLE", "OQS_USE_SHA3_AVX512VL", "OQS_ENABLE_SHA3_xkcp_low_avx2",
    }
    forbidden.update(name for name in enabled if name.startswith("OQS_USE_") and name.endswith("_INSTRUCTIONS"))
    if expected - enabled or forbidden & enabled:
        raise ValueError(f"{header}: missing={sorted(expected - enabled)} forbidden={sorted(forbidden & enabled)}")


def dependencies(build):
    listing = subprocess.check_output(["ninja", "-C", build, "-t", "deps"], text=True)
    result = {}
    current = None
    for line in listing.splitlines():
        if ": #deps " in line and not line.startswith(" "):
            current = (build / line.split(": #deps ", 1)[0]).resolve()
            result[current] = []
        elif current is not None and line.startswith("    "):
            result[current].append((build / line.strip()).resolve())
    return result


def built_sources(source, build):
    deps = dependencies(build)
    manifest = json.loads((build / "compile_commands.json").read_text())
    for entry in manifest:
        directory = Path(entry["directory"])
        path = (directory / entry["file"]).resolve()
        if not path.is_relative_to(source / "src"):
            continue
        if path.suffix != ".c":
            raise ValueError(f"generic liboqs target compiled a non-C source: {path.relative_to(source)}")
        command = shlex.split(entry["command"])
        output = command.index("-o")
        obj = (directory / command[output + 1]).resolve()
        yield path, obj, directory, command, deps.get(obj)


def active_assembly(source, path, directory, command):
    output = command.index("-o")
    command = command[:output] + command[output + 2:]
    command.remove("-c")
    preprocessed = subprocess.check_output([*command, "-E"], cwd=directory, text=True, errors="replace")
    current = path
    number = 1
    for line in preprocessed.splitlines():
        marker = SOURCE_LINE.match(line)
        if marker:
            number = int(marker[1])
            current = (directory / marker[2]).resolve()
            continue
        if current.is_relative_to(source):
            for match in ASM.finditer(line):
                relative = current.relative_to(source)
                location = f"{path.relative_to(source)}\t{relative}:{number}"
                if match[1] == '""':
                    yield "barrier", location
                elif relative == SNTRUP and path == current:
                    yield "sntrup761_openssh", location
                else:
                    yield "unexpected", location
        number += 1


def disassemble(evidence, relative, obj):
    archived = evidence / "objects" / (relative + ".o")
    archived.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(obj, archived)
    output = subprocess.check_output(["nm", "--defined-only", archived], text=True)
    addresses = {fields[-1]: fields[0] for fields in (line.split() for line in output.splitlines()) if len(fields) == 3}
    symbols = list(addresses)
    recorded = []
    for suffix in SYMBOLS[relative]:
        candidates = [symbol for symbol in symbols
                      if FILC_IMPLEMENTATION.match(symbol) and symbol.endswith("_" + suffix)]
        if len(candidates) != 1:
            raise ValueError(f"{obj}: expected one Fil-C implementation ending in _{suffix}, found {candidates}")
        symbol = candidates[0]
        # Fil-C can give one body two names, and objdump knows only one of them.
        for name in [symbol] + [name for name in symbols if addresses[name] == addresses[symbol]]:
            listing = subprocess.check_output(["objdump", "-dlr", "--no-show-raw-insn", f"--disassemble={name}", archived])
            if f"<{name}>:".encode() in listing:
                break
        else:
            raise ValueError(f"{obj}: disassembly for {symbol} missing")
        (evidence / f"{symbol}.objdump").write_bytes(listing)
        mnemonics = re.findall(rb"^\s*[0-9a-f]+:\s+([a-z][a-z0-9.]*)", listing, re.MULTILINE)
        if len(mnemonics) <= 3:
            raise ValueError(f"{obj}: incomplete disassembly for {symbol}")
        integer_divisions = sum(bool(re.fullmatch(rb"(?:i?div[bwlq]?|[us]div)", op)) for op in mnemonics)
        conditional_branches = sum(
            (op.startswith(b"j") and not op.startswith(b"jmp")) or
            op.startswith(b"b.") or op in (b"cbz", b"cbnz", b"tbz", b"tbnz")
            for op in mnemonics
        )
        recorded.append(f"{symbol}\t{conditional_branches}\t{integer_divisions}\t{hashlib.sha256(listing).hexdigest()}")
    return recorded


def archive_evidence(evidence):
    reports = os.environ.get("FILC_REPORT_ARCHIVE_DIR")
    pipeline = os.environ.get("CI_PIPELINE_NUMBER", "")
    if not reports or not pipeline.isdecimal():
        return
    with tempfile.TemporaryDirectory(prefix="liboqs-evidence-", dir=reports) as temp:
        archive = Path(temp) / "evidence.tar.gz"
        with tarfile.open(archive, "w:gz") as tar:
            tar.add(evidence, arcname=evidence.name)
        digest = hashlib.sha256(archive.read_bytes()).hexdigest()
        destination = Path(reports) / f"liboqs-ct-{pipeline}-{digest[:12]}.tar.gz"
        archive.replace(destination)
        print(f"LIBOQS_BUILD_ARTIFACT path={destination} sha256={digest}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("build", type=Path)
    args = parser.parse_args()
    source, build = args.source.resolve(), args.build.resolve()
    verify_config(build)
    evidence = build / "filc-constant-time"
    evidence.mkdir(exist_ok=True)
    barriers = set()
    symbols = set()
    exceptions = set()
    unexpected = set()
    candidates = {}
    for path, obj, directory, command, deps in built_sources(source, build):
        files = [item for item in (deps or []) if item.is_relative_to(source) and item.is_file()]
        for item in files:
            if item not in candidates:
                candidates[item] = bool(ASM.search(item.read_text(errors="replace")))
        if deps is None or any(candidates[item] for item in files):
            records = {"barrier": barriers, "sntrup761_openssh": exceptions, "unexpected": unexpected}
            for kind, location in active_assembly(source, path, directory, command):
                records[kind].add(location)
        relative = path.relative_to(source).as_posix()
        if relative in SYMBOLS and "internal.dir" not in obj.parts:
            symbols.update(disassemble(evidence, relative, obj))
    (evidence / "barriers.tsv").write_text("\n".join(sorted(barriers)) + "\n")
    (evidence / "sntrup761-openssh-asm.tsv").write_text("\n".join(sorted(exceptions)) + "\n")
    (evidence / "objects.tsv").write_text(
        "symbol\tconditional_branches\tinteger_divisions\tsha256\n" + "\n".join(sorted(symbols)) + "\n"
    )
    if unexpected:
        (evidence / "unexpected-asm.tsv").write_text("\n".join(sorted(unexpected)) + "\n")
        for location in sorted({record.split("\t")[1] for record in unexpected}):
            print(f"LIBOQS_UNEXPECTED_ASM {location}")
    archive_evidence(evidence)
    if unexpected:
        parser.exit(1, "The generic liboqs build contains unreviewed assembly\n")
    if not any(f"{MLKEM}/verify.h:" in entry for entry in barriers):
        parser.exit(1, "The ML-KEM-1024 generic build did not keep its empty value barriers\n")
    if len(symbols) != sum(map(len, SYMBOLS.values())):
        parser.exit(1, "Missing review objects\n")
    print(f"LIBOQS_BUILD_EVIDENCE barriers={len(barriers)} sntrup761_asm={len(exceptions)} "
          f"objects={len(symbols)} path={evidence}")


if __name__ == "__main__":
    main()
