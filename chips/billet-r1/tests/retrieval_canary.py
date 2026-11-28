#!/usr/bin/env python3
"""Exercise retrieval cadence, DDR stalls and a live mode change."""

import argparse
from dataclasses import replace
import hashlib
import json
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
from reference import ddr_planes, expected_result, mixed_query, replacement_query
from verify import Case, METRICS, TARGET, compare, hex_lines, load_anchors, source_files, stage_stimulus

TOP = "retrieval_canary_tb"


def cases():
    first = replacement_query(256, 65)
    mixed = mixed_query(512, 129)
    old = replace(mixed_query(512, 13), mask=0x80000000)
    fresh = replace(mixed_query(256, 13), mask=0b101)
    return [Case(name, query, expected_result(query), full_rate=full_rate, random_stalls=stalls)
            for name, query, full_rate, stalls in (
                ("odd_tail_late_ties_256", first, True, False),
                ("selective_stalled_512", mixed, False, True),
                ("no_matches_512", old, False, False),
                ("reloaded_recovery_256", fresh, False, False))]


def stage_inputs(stage, vectors):
    paths = stage_stimulus(stage, vectors)
    case_file = stage / "inputs/cases.hex"
    words = case_file.read_text().splitlines(keepends=True)
    old_bases = [int(word, 16) for word in words[128:130]]
    new_bases = [int(word, 16) for word in words[192:194]]
    words[192:194] = words[128:130]
    case_file.write_text("".join(words), encoding="ascii")
    ddr_file = stage / "inputs/ddr.hex"
    ddr_file.write_text(ddr_file.read_text().split(f"@{new_bases[0]:x}\n", 1)[0], encoding="ascii")
    changed = []
    for base, old, new in zip(old_bases, ddr_planes(vectors[2].query), ddr_planes(vectors[3].query),
                              strict=True):
        for offset in range(0, len(new), 64):
            payload = new[offset:offset+64]
            if payload != old[offset:offset+64]:
                changed.append(hex_lines(struct.pack("<Q", base*64 + offset) + payload, 8))
    reload = "inputs/reload.hex"
    (stage / reload).write_text("".join(changed), encoding="ascii")
    return paths + [reload], len(changed)


def observe(log, vectors, reload_count):
    actual, metrics, reloads = {}, {}, []
    for line in log.splitlines():
        parts = line.split()
        if not parts:
            continue
        kind, *fields = parts
        if kind in {"BILLET-RESULT", "BILLET-METRICS"}:
            index = int(fields[0])
            table = actual if kind == "BILLET-RESULT" else metrics
            if index in table:
                raise ValueError(f"Duplicate canary record: {line}")
            table[index] = (struct.pack("<18Q", *(int(word, 16) for word in fields[1:]))
                            if table is actual else
                            dict(zip(METRICS, map(int, fields[1:]), strict=True)))
        elif kind == "BILLET-RELOAD":
            reloads.append(int(fields[0]))
    if set(actual) != set(range(len(vectors))) or actual.keys() != metrics.keys() or reloads != [reload_count]:
        raise ValueError("Missing or unexpected canary readbacks, metrics or reload count")
    results = {}
    for i, vector in enumerate(vectors):
        compare(vector.id, vector.expected, actual[i])
        n = len(vector.query.documents)
        signature_beats = n if vector.query.dimensions == 512 else (n+1)//2
        sample = metrics[i]
        if sample["ddr_bursts"] != (n+127)//128 + (signature_beats+31)//32:
            raise ValueError(f"{vector.id}: wrong DDR burst count: {sample}")
        if sample["longest_score_streak"] > n or sample["feed_to_retire_cycles"] <= 0:
            raise ValueError(f"{vector.id}: invalid scoring cadence: {sample}")
        results[vector.id] = {"dimensions": vector.query.dimensions, "candidates": n,
                              "expected_hex": vector.expected.hex(), "observed_hex": actual[i].hex(),
                              **sample}
    return results


def simulate(root, vectors):
    prior_top, sources = source_files(root, "behavior")
    sources[sources.index(f"tests/{prior_top}.sv")] = f"tests/{TOP}.sv"
    lease = min(float(os.environ.get("VULCAN_PATROL_CHECK_TIMEOUT_S", "360")),
                float(os.environ.get("VULCAN_EXECUTION_DEADLINE", "inf")) - time.time())
    with tempfile.TemporaryDirectory(prefix="billet-canary-", dir="/tmp") as work:
        stage = Path(work)
        for name in sources:
            dest = stage / name
            dest.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(root / name, dest)
        inputs, reload_count = stage_inputs(stage, vectors)
        argv = [sys.executable, "-m", "vulcan_agent.vulcan_kit.simulation", "--project", str(stage),
                "--top", TOP, "--target", TARGET, "--jobs", "16", "--timeout-s", str(lease-5),
                "--plusarg", f"+cases={len(vectors)}", "--plusarg", f"+reloads={reload_count}",
                *(item for name in sources + inputs for item in ("--input", name))]
        process = subprocess.run(argv, capture_output=True, text=True, check=False)
        if not process.stdout.strip():
            raise ValueError(f"Canary simulator exited {process.returncode}: {process.stderr.strip()}")
        receipt = json.loads(process.stdout)
        phases = receipt["phases"]
        if process.returncode or receipt["status"] != "passed" or not receipt["inputs_current"]:
            phase = phases.get("run") or phases["build"]
            logs = "\n".join(Path(phase[key]).read_text(errors="replace")[-12000:]
                             for key in ("stdout", "stderr"))
            raise ValueError(f"Canary simulator failed ({phase['result']['status']}):\n{logs}")
        return {"cases": observe(Path(phases["run"]["stdout"]).read_text(), vectors, reload_count),
                "reloaded_beats": reload_count,
                "simulator": {"target": receipt["target_profile"], "tool": receipt["tool"],
                              "input_sha256": receipt["input_sha256"], "invocation": argv,
                              "phases": {name: {"argv": phase["argv"], "process": phase["result"]}
                                         for name, phase in phases.items()}}}


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--golden", type=Path, required=True)
    parser.add_argument("--report", type=Path, required=True)
    args = parser.parse_args()
    golden = args.golden.read_bytes()
    anchors = load_anchors(golden)
    result = simulate(Path.cwd(), cases())
    if args.golden.read_bytes() != golden:
        raise ValueError("Frozen oracle changed while executing the canary")
    args.report.parent.mkdir(parents=True, exist_ok=True)
    with args.report.open("x", encoding="utf-8") as report:
        json.dump({"schema": "billet-r1-retrieval-canary/v1", "status": "passed",
                   "golden_sha256": hashlib.sha256(golden).hexdigest(),
                   "validated_frozen_anchors": [anchor.id for anchor in anchors],
                   "physical_execution": False, "engineering_acceptance": False, **result}, report, indent=2)
        report.write("\n")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, struct.error) as error:
        sys.exit(f"BILLET-R1 retrieval canary: {error}")
