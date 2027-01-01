#!/usr/bin/env python3
"""Run liboqs round trips and known-answer vectors for the enabled algorithms."""

import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
from pathlib import Path
import subprocess
from urllib.request import urlopen


NIST = "https://raw.githubusercontent.com/usnistgov/ACVP-Server/refs/tags/v1.1.0.42/gen-val/json-files"
NIST_DIGESTS = {
    "ML-KEM-keyGen-FIPS203": "d7a62a2c3476957f56dd8d24f9004ea6776ccfe995ffe71a65bb9506dc9c7b1b",
    "ML-KEM-encapDecap-FIPS203": "f1e22b7d399dde7bf61b838770c658a380e4b1cfc4bd395dbed9ec6c1d977d9d",
    "SLH-DSA-keyGen-FIPS205": "d7c53a1b6450087047b57aae83a5a51a0ac89ecdb23ebe071e83fbb69ae9d920",
    "SLH-DSA-sigGen-FIPS205": "62b42e7c27fda5de8a94aba2943ae413b59b6ea08141f3bc035b1eceae235dba",
    "SLH-DSA-sigVer-FIPS205": "a013fc2104f4ed4799d96d51141f65b965969b2cf10646626a021b6d456ce792",
    "ML-DSA-sigGen-FIPS204": "9217e65242588b63fb8169cd64d1d92f6611cf41380802d7e043fffc07b0562a",
    "ML-DSA-sigVer-FIPS204": "85827fd9f058d617b956301d342f2792d66ff188987ccce87f014f0bdb282457",
}
REQUIRED_KEM = "ML-KEM-1024"
REQUIRED_SLH = "SLH_DSA_PURE_SHAKE_256S"


def enabled(tests, category):
    output = subprocess.check_output([tests / f"speed_{category}", "--algs"], text=True)
    return [line for line in output.splitlines() if not line.endswith(" (disabled)")]


def run(tests, label, command, digest=None):
    result = subprocess.run([tests / command[0], *command[1:]], capture_output=True)
    if result.returncode:
        # A Fil-C stop is useful here even when a test prints a full vector
        # on stdout. Keep the report to the operation, status, and first diagnostic.
        lines = result.stderr.decode(errors="replace").strip().splitlines()
        diagnostic = f" {lines[0][:240]}" if lines else ""
        return f"{label} exit={result.returncode}{diagnostic}"
    if digest and hashlib.sha256(result.stdout.replace(b"\r\n", b"\n")).hexdigest() != digest:
        return f"{label} output differs from the upstream KAT"
    return None


def nist_groups(cache, name):
    path = cache / f"{name}.json"
    if path.exists():
        data = path.read_bytes()
    else:
        with urlopen(f"{NIST}/{name}/internalProjection.json", timeout=60) as response:
            data = response.read()
    if hashlib.sha256(data).hexdigest() != NIST_DIGESTS[name]:
        raise ValueError(f"{name}: NIST vector digest mismatch")
    if not path.exists():
        path.write_bytes(data)
    return json.loads(data)["testGroups"]


def slh_name(group, vector):
    prefix = "SLH_DSA_"
    parameter = group["parameterSet"][8:].replace("-", "_").upper()
    if group["preHash"] == "preHash":
        algorithm = vector["hashAlg"].replace("-", "_").replace("/", "_")
        return f"{prefix}{algorithm}_PREHASH_{parameter}"
    return f"{prefix}PURE_{parameter}"


def ml_kem_commands(cache):
    expected = {"keyGen", "encapsulation", "decapsulation", "encapsulationKeyCheck", "decapsulationKeyCheck"}
    covered = set()
    for operation in ("keyGen", "encapDecap"):
        for group in nist_groups(cache, f"ML-KEM-{operation}-FIPS203"):
            if group["parameterSet"] != REQUIRED_KEM:
                continue
            function = group["function"] if operation == "encapDecap" else "keyGen"
            for v in group["tests"]:
                if function == "keyGen":
                    args = ["keyGen", v["d"] + v["z"], v["ek"], v["dk"]]
                elif function == "encapsulation":
                    args = ["encDecAFT", v["m"], v["ek"], v["k"], v["c"]]
                elif function == "decapsulation":
                    args = ["encDecVAL", v["dk"], v["k"], v["c"]]
                elif function in ("encapsulationKeyCheck", "decapsulationKeyCheck"):
                    key = v["ek"] if function == "encapsulationKeyCheck" else v["dk"]
                    args = [function, key, "true" if v["testPassed"] else "false"]
                else:
                    raise ValueError(f"{REQUIRED_KEM}: unsupported ACVP operation {function}")
                covered.add(function)
                yield v["tcId"], args
    if covered != expected:
        raise ValueError(f"{REQUIRED_KEM}: missing ACVP operations {sorted(expected - covered)}")


def slh_commands(cache, slh, full):
    keygen = set()
    for group in nist_groups(cache, "SLH-DSA-keyGen-FIPS205"):
        name = "SLH_DSA_PURE_" + group["parameterSet"][8:].replace("-", "_").upper()
        if name == REQUIRED_SLH or (full and name in slh):
            for v in group["tests"]:
                keygen.add(name)
                args = ["keyGen", v["skSeed"], v["skPrf"], v["pkSeed"], v["pk"], v["sk"]]
                yield name, v["tcId"], args
    if REQUIRED_SLH not in keygen:
        raise ValueError(f"{REQUIRED_SLH}: missing ACVP key generation vectors")

    for operation in ("sigGen", "sigVer"):
        verifying = operation == "sigVer"
        cases = {}
        for group in nist_groups(cache, f"SLH-DSA-{operation}-FIPS205"):
            for vector in group["tests"]:
                cases.setdefault(slh_name(group, vector), []).append((group, vector))
        if slh - cases.keys():
            raise ValueError(f"{operation}: missing ACVP vectors for {sorted(slh - cases.keys())}")
        if verifying:
            check_rejection_only(cases)
        for name in sorted(slh):
            selected = cases[name]
            if name != REQUIRED_SLH and not full:
                if verifying:
                    rejected = [(group, v) for group, v in selected if not v["testPassed"]]
                    selected = rejected or selected[:1]
                else:
                    selected = []
            for group, v in selected:
                suffix = "int" if group["signatureInterface"] == "internal" else "ext"
                key = v["pk"] if verifying else v["sk"]
                args = [f"{operation}_{suffix}", key, v["message"], v["signature"]]
                if suffix == "ext":
                    args.append(v["context"])
                if verifying:
                    args.append("1" if v["testPassed"] else "0")
                else:
                    args.append("" if group["deterministic"] else v["additionalRandomness"])
                yield name, v["tcId"], args


def extmu_commands(cache, extmu):
    covered = {"sigGen": set(), "sigVer": set()}
    for operation, verifying in (("sigGen", False), ("sigVer", True)):
        if extmu:
            groups = nist_groups(cache, f"ML-DSA-{operation}-FIPS204")
            for group in groups:
                name = group["parameterSet"] + "-extmu"
                if not group["externalMu"] or name not in extmu or name in covered[operation]:
                    continue
                v = next((v for v in group["tests"] if v.get("testPassed", True)), None)
                if v is None:
                    continue
                key = v["pk"] if verifying else v["sk"]
                args = [f"{operation}_extmu", key, v["mu"], v["signature"]]
                args.append("1" if verifying else v.get("rnd", "0" * 64))
                covered[operation].add(name)
                yield name, v["tcId"], args

        missing = extmu - covered[operation]
        if missing:
            raise ValueError(f"{operation}: missing ACVP vectors for {', '.join(sorted(missing))}")


def rejection_only_variants():
    return set(Path(__file__).with_name("slh-dsa-rejection-only.txt").read_text().splitlines())


def check_rejection_only(cases):
    expected = rejection_only_variants()
    observed = {name for name, vectors in cases.items() if not any(v["testPassed"] for _, v in vectors)}
    if expected != observed:
        raise ValueError(
            "SLH-DSA rejection-only ACVP coverage changed "
            f"(added: {sorted(observed - expected)}, removed: {sorted(expected - observed)})"
        )
    if not any(v["testPassed"] for _, v in cases[REQUIRED_SLH]):
        raise ValueError("SLH-DSA-SHAKE-256s requires an accepting ACVP verification vector")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("build", type=Path)
    parser.add_argument("jobs", type=int)
    parser.add_argument("--full", action="store_true", help="include extended SLH-DSA round trips and additional KATs")
    args = parser.parse_args()
    tests = args.build / "tests"
    kems = enabled(tests, "kem")
    sigs = enabled(tests, "sig")
    if REQUIRED_KEM not in kems or REQUIRED_SLH not in sigs:
        parser.exit(1, "Required ML-KEM-1024 or SLH_DSA_PURE_SHAKE_256S is disabled\n")
    if any(name.startswith("Classic-McEliece") for name in kems):
        parser.exit(1, "Classic McEliece is enabled\n")

    checks = []
    slh = {name for name in sigs if name.startswith("SLH_DSA_")}
    extmu = {name for name in sigs if name.endswith("-extmu")}
    rejection_only = slh & rejection_only_variants()
    for category, names in (("kem", kems), ("sig", sigs)):
        kats = json.loads((args.source / "tests" / "KATs" / category / "kats.json").read_text())
        for name in names:
            command = [f"test_{category}", name]
            if name in slh and not args.full:
                command.extend(("1", "1", "0"))
            elif name in rejection_only:
                # Exercise signing, successful verification, and the message
                # bitflip check even where ACVP only tests rejection.
                command.extend(("1", "1", "1"))
            checks.append((f"{category} {name} roundtrip", command, None))
            if name not in slh and name not in extmu:
                command = [f"kat_{category}", name]
                variant = "single"
                if name == REQUIRED_KEM:
                    command.append("--all")
                    variant = "all"
                checks.append((f"{category} {name} KAT", command, kats[name][variant]))

    cache = args.build / "nist-acvp"
    cache.mkdir(exist_ok=True)
    coverage_error = None
    try:
        for case, command in ml_kem_commands(cache):
            label = f"{REQUIRED_KEM} ACVP {command[0]} tcId={case}"
            checks.append((label, ["vectors_kem", REQUIRED_KEM, *command], None))
        for sequence in (slh_commands(cache, slh, args.full), extmu_commands(cache, extmu)):
            for name, case, command in sequence:
                checks.append((f"{name} ACVP {command[0]} tcId={case}", ["vectors_sig", name, *command], None))
    except (OSError, KeyError, ValueError) as error:
        coverage_error = f"ACVP coverage: {error}"
    with ThreadPoolExecutor(max_workers=max(1, min(args.jobs, 8))) as pool:
        failed = [failure for failure in pool.map(lambda check: run(tests, *check), checks) if failure]
    for failure in failed:
        print(f"LIBOQS_TEST_FAIL {failure}")
    if coverage_error:
        print(f"LIBOQS_TEST_FAIL {coverage_error}")
    scope = "full" if args.full else "standard"
    print(f"LIBOQS_TESTS kem={len(kems)} sig={len(sigs)} passed={len(checks) - len(failed)} "
          f"failed={len(failed) + bool(coverage_error)} acvp_rejection_only={len(rejection_only)} scope={scope}")
    return bool(failed or coverage_error)


if __name__ == "__main__":
    raise SystemExit(main())
