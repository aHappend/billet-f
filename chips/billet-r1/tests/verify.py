#!/usr/bin/env python3
"""Admitted BILLET-R1 behavior, SoftShell and negative-control adapter."""

import argparse
import hashlib
import json
import math
import os
from pathlib import Path
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass

# Runtime enables PYTHONSAFEPATH; use only the declared sibling source directory.
sys.path.insert(0, str(Path(__file__).resolve().parent))
from reference import (RESULT_BYTES, RESULT_WORDS, Query, ddr_planes, expected_result,
                       extrema_query, frozen_query, mixed_query, replacement_query)

TARGET = "bedrock-longspeak-arria10"
REPORT_SCHEMA = "billet-r1-verification/v1"
ANCHORS = {"empty_256", "late_unsigned_ties_256", "no_matches_512", "signed_scaled_anyof_512"}
PROBES = {
    "behavior": {"incomplete_query", "softreg_full_write", "invalid_geometry",
                 "abort_busy_write_and_ddr_reset", "role_reset_with_stalled_avalon"},
    "softshell": {"dma_reset_partial_rx_and_residue", "dma_sticky_fault_recovery"},
}
METRICS = ("scan_cycles", "ddr_beats", "ddr_bursts", "max_burst_beats", "longest_score_streak",
           "request_to_first_feed_cycles", "feed_to_retire_cycles", "inter_retirement_gap_cycles",
           "last_retire_to_publish_cycles",
           "native_request_stall_cycles", "native_response_bubble_cycles")


@dataclass(frozen=True)
class Case:
    id: str
    query: Query
    expected: bytes
    frozen: bool = False
    full_rate: bool = False
    random_stalls: bool = False
    dma: bool = False


class Mismatch(ValueError):
    pass


def compare(name, expected, actual):
    if len(actual) != len(expected):
        raise Mismatch(f"{name}: received {len(actual)} bytes, expected {len(expected)}")
    if expected != actual:
        offset = next(i for i, (want, got) in enumerate(zip(expected, actual)) if want != got)
        raise Mismatch(f"{name}: byte {offset}: expected 0x{expected[offset]:02x}, got 0x{actual[offset]:02x}")


def load_anchors(data):
    publication = json.loads(data)
    if publication["schema"] != "vulcan-black-box-vectors/v1" or set(publication["cases"]) != ANCHORS:
        raise ValueError("Frozen publication does not contain the four admitted anchors")
    anchors = []
    for name, row in sorted(publication["cases"].items()):
        if set(row["expected"]) != set(RESULT_WORDS):
            raise ValueError(f"{name}: frozen result must have all 18 named words")
        words = [row["expected"][word] for word in RESULT_WORDS]
        if any(type(word) is not int or not 0 <= word < 2**64 for word in words):
            raise ValueError(f"{name}: frozen output words must be unsigned 64-bit patterns")
        expected = struct.pack("<18Q", *words)
        query = frozen_query(row["inputs"])
        compare(f"{name} independent scalar cross-check of frozen oracle", expected, expected_result(query))
        anchors.append(Case(name, query, expected, frozen=True))
    return anchors


def suite_cases(suite, anchors):
    def derived(name, query, **flags):
        return Case(name, query, expected_result(query), **flags)

    if suite == "softshell":
        return [*anchors, derived("dma_loaded_256", mixed_query(256, 11), dma=True)]
    return [*anchors,
            derived("signed_extrema_inactive_upper_256", extrema_query(256)),
            derived("signed_extrema_512", extrema_query(512)),
            derived("seeded_ddr_stalls_512", mixed_query(512, 333), random_stalls=True),
            derived("consecutive_heap_replacements_256", replacement_query(256, 517), full_rate=True),
            derived("consecutive_heap_replacements_512", replacement_query(512, 1025), full_rate=True)]


def hex_lines(data, width):
    return "".join(f"{int.from_bytes(data[i:i+width], 'little'):0{2*width}x}\n"
                   for i in range(0, len(data), width))


def stage_stimulus(stage, cases):
    inputs = stage / "inputs"
    inputs.mkdir()
    ddr_lines, test_lines = [], []
    data_files = ["inputs/ddr.hex", "inputs/cases.hex"]
    for i, case in enumerate(cases):
        query = case.query
        sig, desc = ddr_planes(query)
        sig_base = i * 2048 + 16
        desc_base = sig_base + len(sig)//64 if case.dma else i * 2048 + 1200
        flags = case.full_rate | (case.random_stalls << 1) | (case.dma << 2)
        test_lines.append(hex_lines(struct.pack("<6Q", sig_base, desc_base, len(query.documents),
                                               query.scale << 16 | (query.dimensions == 512),
                                               query.mask, flags)
                                    + query.signature.to_bytes(64, "little")
                                    + query.int4.to_bytes(256, "little") + case.expected, 8))
        if case.dma:
            (inputs / "dma.hex").write_text(hex_lines(sig + desc, 64), encoding="ascii")
            data_files.append("inputs/dma.hex")
        else:
            for base, plane in ((sig_base, sig), (desc_base, desc)):
                if plane:
                    ddr_lines.append(f"@{base:x}\n{hex_lines(plane, 64)}")
    (inputs / "cases.hex").write_text("".join(test_lines), encoding="ascii")
    (inputs / "ddr.hex").write_text("".join(ddr_lines), encoding="ascii")
    return data_files


def source_files(root, suite):
    manifest_path = "rtl/longspeak_sources.json"
    manifest = json.loads((root / manifest_path).read_bytes())
    if manifest["schema"] != "vulcan-longspeak-sources/v1":
        raise ValueError("Wrong LongsPeak source manifest schema")
    declared = manifest["sources"]
    if (len(declared) != len(set(declared)) or "rtl/vulcan_role.sv" not in declared
            or "rtl/vulcan_role.sdc" not in declared
            or any(not re.fullmatch(r"rtl/[A-Za-z0-9_]+\.(sv|sdc)", p) for p in declared)):
        raise ValueError("Invalid LongsPeak source closure")
    rtl = [path for path in declared if path.endswith(".sv")]
    if suite == "softshell":
        rtl = ["fpga/longspeak/Types/ShellTypes.sv", *rtl,
               "fpga/longspeak/longspeak_dma_cdc.sv", "fpga/longspeak/SoftShell.sv"]
    top = {"behavior": "role_tb", "softshell": "softshell_tb"}[suite]
    return top, [*rtl, "tests/ddr_model.sv", f"tests/{top}.sv", manifest_path]


def simulator_timeout(suite):
    remaining = [240.0 if suite == "behavior" else 480.0]
    if "VULCAN_PATROL_CHECK_TIMEOUT_S" in os.environ:
        remaining.append(float(os.environ["VULCAN_PATROL_CHECK_TIMEOUT_S"]))
    if "VULCAN_EXECUTION_DEADLINE" in os.environ:
        remaining.append(float(os.environ["VULCAN_EXECUTION_DEADLINE"]) - time.time())
    if any(not math.isfinite(value) for value in remaining) or min(remaining) < 10:
        raise ValueError("Insufficient finite Runtime lease for the simulator")
    return min(remaining) - 5


def collect_observations(log, suite, cases):
    observations, samples, probes, transfers, egress = {}, {}, set(), {}, {}
    for line in log.splitlines():
        fields = line.split()
        if not fields:
            continue
        kind, *parts = fields
        if kind == "BILLET-RESULT":
            index = int(parts[0])
            if index in observations or len(parts) != 19 or not all(
                    re.fullmatch(r"[a-fA-F0-9]{16}", word) for word in parts[1:]):
                raise ValueError(f"Malformed or duplicate result record: {line}")
            observations[index] = struct.pack("<18Q", *(int(word, 16) for word in parts[1:]))
        elif kind == "BILLET-METRICS":
            index = int(parts[0])
            if index in samples or len(parts) != 1 + len(METRICS):
                raise ValueError(f"Malformed or duplicate metrics record: {line}")
            samples[index] = dict(zip(METRICS, map(int, parts[1:]), strict=True))
        elif kind == "BILLET-PROBE":
            if len(parts) != 1 or parts[0] in probes:
                raise ValueError(f"Malformed or duplicate probe: {line}")
            probes.add(parts[0])
        elif kind == "BILLET-TRANSFER":
            direction, size, requests = parts
            if direction in transfers:
                raise ValueError(f"Duplicate DMA transfer: {line}")
            transfers[direction] = {"bytes": int(size), "native_requests": int(requests)}
        elif kind == "BILLET-EGRESS":
            offset, word = parts
            index = int(offset)
            if index in egress or not re.fullmatch(r"[a-fA-F0-9]{64}", word):
                raise ValueError(f"Malformed or duplicate DMA egress beat: {line}")
            egress[index] = int(word, 16).to_bytes(32, "little")
    want = set(range(len(cases)))
    if observations.keys() != want or samples.keys() != want or probes != PROBES[suite]:
        raise ValueError(f"{suite}: missing or extra simulation observations, metrics, or probes")
    if suite == "softshell":
        dma_case, = (case for case in cases if case.dma)
        sig, desc = ddr_planes(dma_case.query)
        if (set(transfers) != {"ingress", "egress"} or transfers["egress"]["bytes"] != RESULT_BYTES
                or transfers["ingress"]["bytes"] != len(sig) + len(desc)
                or any(item["native_requests"] < 2 for item in transfers.values())):
            raise ValueError("Missing complete page-split DMA transfers")
        offsets = list(range(0, RESULT_BYTES, 32))
        if egress.keys() != set(offsets):
            raise ValueError("Missing or extra native DMA egress beats")
        observed = b"".join(egress[offset] for offset in offsets)
        compare("native DMA egress, including padding", dma_case.expected.ljust(len(observed), b"\0"), observed)
        transfers["egress"]["observed_hex"] = observed[:RESULT_BYTES].hex()
    elif transfers or egress:
        raise ValueError("Unexpected DMA transfers in behavior report")
    result = {}
    for i, case in enumerate(cases):
        actual = observations[i]
        compare(case.id, case.expected, actual)
        result[case.id] = {"oracle": "frozen" if case.frozen else "scalar-reference",
                           "dimensions": case.query.dimensions, "candidates": len(case.query.documents),
                           "expected_hex": case.expected.hex(), "observed_hex": actual.hex(),
                           **samples[i]}
    return {"cases": result, "protocol_probes": sorted(probes), "transfers": transfers}


def simulate(root, suite, cases):
    top, sources = source_files(root, suite)
    with tempfile.TemporaryDirectory(prefix=f"billet-{suite}-", dir="/tmp") as work:
        stage = Path(work)
        for name in sources:
            dest = stage / name
            dest.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(root / name, dest)
        data_files = stage_stimulus(stage, cases)
        argv = [sys.executable, "-m", "vulcan_agent.vulcan_kit.simulation", "--project", str(stage),
                "--top", top, "--target", TARGET, "--jobs", "16",
                "--timeout-s", str(simulator_timeout(suite)), "--plusarg", f"+cases={len(cases)}"]
        if suite == "softshell":
            argv += ["--define", "USE_ECC_DDR", "--vendor-lib", "altera_mf.v"]
        argv += [arg for path in sources + data_files for arg in ("--input", path)]
        process = subprocess.run(argv, capture_output=True, text=True, check=False)
        if not process.stdout.strip():
            raise ValueError(f"Simulation runner exited {process.returncode}: {process.stderr.strip()}")
        receipt = json.loads(process.stdout)
        phases = receipt["phases"]
        if process.returncode or receipt["status"] != "passed" or not receipt["inputs_current"]:
            phase = phases.get("run") or phases["build"]
            log = "\n".join(Path(phase[key]).read_text(errors="replace")[-12000:]
                            for key in ("stdout", "stderr"))
            raise ValueError(f"{suite} simulator {phase['result']['status']}, "
                             f"exit {phase['result']['exit_code']}:\n{log}")
        observation = collect_observations(Path(phases["run"]["stdout"]).read_text(), suite, cases)
        observation["simulator"] = {"target": receipt["target_profile"], "tool": receipt["tool"],
                                    "input_sha256": receipt["input_sha256"], "invocation": argv,
                                    "phases": {name: {"argv": phase["argv"],
                                                      "process": phase["result"]}
                                               for name, phase in phases.items()}}
        return observation


def negative_control(behavior, golden_sha, anchors):
    if (behavior["schema"] != REPORT_SCHEMA or behavior["suite"] != "behavior"
            or behavior["status"] != "passed" or behavior["golden_sha256"] != golden_sha):
        raise ValueError("Negative-control requires passing behavior observations bound to this frozen oracle")
    anchor_bytes = {}
    for case in anchors:
        actual = bytes.fromhex(behavior["cases"][case.id]["observed_hex"])
        compare(case.id, case.expected, actual)
        anchor_bytes[case.id] = actual
    signed_id = "signed_scaled_anyof_512"
    tie_id = "late_unsigned_ties_256"
    flipped = bytearray(anchor_bytes[signed_id])
    flipped[24] ^= 0x01
    tied = bytearray(anchor_bytes[tie_id])
    first, second = tied[16:32], tied[32:48]
    if (int.from_bytes(tied[:4], "little") < 2 or first[8:] != second[8:] or first == second):
        raise ValueError("The observed tie case did not provide two distinguishable equal-score ranks")
    tied[16:32], tied[32:48] = second, first
    rejected = {}
    for key, name, mutant in (("score_bit_flip", signed_id, flipped), ("equal_score_rank_swap", tie_id, tied)):
        try:
            compare(name, anchor_bytes[name], mutant)
        except Mismatch as error:
            rejected[key] = {"case": name, "diagnostic": str(error), "mutant_hex": mutant.hex()}
        else:
            raise ValueError(f"Comparator accepted {key}")
    return {"rejected": rejected}


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--suite", choices=["behavior", "softshell", "negative-control"], required=True)
    parser.add_argument("--golden", type=Path, required=True)
    parser.add_argument("--report", type=Path, required=True)
    parser.add_argument("--observed", type=Path)
    args = parser.parse_args()
    if (args.observed is not None) != (args.suite == "negative-control"):
        parser.error("--observed is required for negative-control and only valid for that suite")
    data = args.golden.read_bytes()
    golden_sha = hashlib.sha256(data).hexdigest()
    anchors = load_anchors(data)
    if args.observed is not None:
        observed = args.observed.read_bytes()
        result = negative_control(json.loads(observed), golden_sha, anchors)
        result["behavior_sha256"] = hashlib.sha256(observed).hexdigest()
    else:
        result = simulate(Path.cwd(), args.suite, suite_cases(args.suite, anchors))
    if args.golden.read_bytes() != data:
        raise ValueError("Frozen oracle changed while executing the check")
    args.report.parent.mkdir(parents=True, exist_ok=True)
    with args.report.open("x", encoding="utf-8") as report:
        json.dump({"schema": REPORT_SCHEMA, "suite": args.suite, "status": "passed",
                   "golden_sha256": golden_sha, "physical_execution": False,
                   "engineering_acceptance": False, **result}, report, indent=2)
        report.write("\n")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError) as error:
        sys.exit(f"BILLET-R1 verification failed: {error}")
