#!/usr/bin/env python3
"""Time a single pinned, independent CPU reference on the frozen board fixtures."""

import argparse
import hashlib
import math
import os
from pathlib import Path
import shutil
import statistics
import struct
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
from board_vectors import load_suite, json_bytes, publish, require
from reference import RESULT_BYTES
from verify import compare, load_anchors

FLAGS = ["-std=c++17", "-O3", "-march=native", "-Wall", "-Wextra", "-Werror"]
WARMUPS = 3
REPETITIONS = 30


def fixture_wire(fixture):
    head = fixture.queries[0]
    parts = [struct.pack("<3I", head.dimensions, len(head.documents), len(fixture.queries)), *fixture.planes]
    for query, patches in zip(fixture.queries, fixture.patches, strict=True):
        parts += [struct.pack("<3I", query.scale, query.mask, len(patches)),
                  query.signature.to_bytes(64, "little"), query.int4.to_bytes(256, "little")]
        for plane, offset, beat in patches:
            parts += [struct.pack("<2I", plane, offset), beat]
    return b"".join(parts)


def compiled_run(argv, stdin=None):
    result = subprocess.run(argv, input=stdin, capture_output=True, check=False)
    if result.returncode:
        raise ValueError(f"{argv[0]} exited {result.returncode}: {result.stderr.decode(errors='replace').strip()}")
    return result.stdout.decode("ascii")


def cpu_record(cpu):
    for section in Path("/proc/cpuinfo").read_text().strip().split("\n\n"):
        fields = dict(tuple(part.strip() for part in line.split(":", 1))
                      for line in section.splitlines() if ":" in line)
        if fields.get("processor") == str(cpu):
            return {"logical_cpu": cpu, "model": fields["model name"], "vendor": fields["vendor_id"],
                    "isa_flags": fields["flags"].split()}
    raise ValueError(f"No processor identity for allocated logical CPU {cpu}")


def distribution(numbers):
    return {"samples_ns": numbers, "min_ns": min(numbers), "median_ns": statistics.median(numbers),
            "p95_ns": sorted(numbers)[math.ceil(0.95*len(numbers))-1]}


def benchmark(executable, fixture):
    wire = fixture_wire(fixture)
    output = compiled_run([str(executable)], stdin=wire).splitlines()
    require(len(output) == WARMUPS + REPETITIONS, f"{fixture.id}: wrong CPU sample count")
    loads, totals = [], []
    timing_keys = ("reload", "query_pack", "scan", "readback")
    step_times = [{key: [] for key in timing_keys} for _ in fixture.queries]
    for rep, line in enumerate(output, start=-WARMUPS):
        fields = line.split()
        require(len(fields) == 3 + 5*len(fixture.queries) and int(fields[0]) == rep,
                f"{fixture.id}: malformed or unordered CPU sample")
        load_ns, total_ns = map(int, fields[1:3])
        steps = fields[3:]
        require(0 <= load_ns <= total_ns, f"{fixture.id}: nonmonotone CPU timings")
        for i, times in enumerate(step_times):
            base = 5*i
            actual = bytes.fromhex(steps[base+4])
            expected = fixture.expected[i*RESULT_BYTES:(i+1)*RESULT_BYTES]
            compare(f"{fixture.id}, CPU sample {rep}, scan {i}", expected, actual)
            durations = list(map(int, steps[base:base+4]))
            require(min(durations) >= 0 and durations[2] > 0, f"{fixture.id}: invalid scan timing")
            if rep >= 0:
                for key, duration in zip(timing_keys, durations, strict=True):
                    times[key].append(duration)
        if rep >= 0:
            loads.append(load_ns)
            totals.append(total_ns)
    return {"input_wire_sha256": hashlib.sha256(wire).hexdigest(),
            "output_hex": "".join(output[WARMUPS].split()[offset] for offset in range(7, len(output[WARMUPS].split()), 5)),
            "dimensions": fixture.queries[0].dimensions, "corpus_rows": len(fixture.queries[0].documents),
            "initial_load": distribution(loads), "host_end_to_end": distribution(totals),
            "steps": [{"scan_index": index, **{key: distribution(values) for key, values in times.items()}}
                      for index, times in enumerate(step_times)]}


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--golden", type=Path, required=True)
    parser.add_argument("--vectors", type=Path, required=True)
    parser.add_argument("--report", type=Path, required=True)
    args = parser.parse_args()
    golden = args.golden.read_bytes()
    anchors = load_anchors(golden)
    oracle_sha, fixtures = load_suite(args.vectors)
    allocation = sorted(os.sched_getaffinity(0))
    require(bool(allocation), "No CPU in the current affinity allocation")
    cpu_id = allocation[0]
    os.sched_setaffinity(0, {cpu_id})
    affinity = sorted(os.sched_getaffinity(0))
    require(affinity == [cpu_id], "Matched benchmark could not bind to one CPU")
    cpu = cpu_record(cpu_id)
    compiler = shutil.which("g++")
    require(compiler is not None, "Required C++ compiler g++ unavailable")
    source = Path(__file__).with_suffix(".cc").resolve()
    with tempfile.TemporaryDirectory(prefix="billet-matched-cpu-", dir="/tmp") as work:
        executable = Path(work) / "matched_cpu"
        compiled_run([compiler, *FLAGS, str(source), "-o", str(executable)])
        cases = {fixture.id: benchmark(executable, fixture) for fixture in fixtures}
    require(args.golden.read_bytes() == golden
            and hashlib.sha256(args.vectors.read_bytes()).hexdigest() == oracle_sha,
            "Frozen input changed during matched CPU check")
    report = {"schema": "billet-r1-matched-cpu/v1", "status": "passed", "physical_execution": False,
              "engineering_acceptance": False, "golden_sha256": hashlib.sha256(golden).hexdigest(),
              "validated_frozen_anchors": [case.id for case in anchors], "physical_oracle_sha256": oracle_sha,
              "cpu": cpu, "affinity": affinity, "initial_allowed_cpus": allocation,
              "compiler": {"path": compiler, "sha256": hashlib.sha256(Path(compiler).read_bytes()).hexdigest(),
                           "version": compiled_run([compiler, "--version"]).splitlines()[0], "flags": FLAGS,
                           "source_sha256": hashlib.sha256(source.read_bytes()).hexdigest()},
              "warmups_per_vector": WARMUPS, "timed_repetitions_per_vector": REPETITIONS,
              "timing_scope": {"scan": "Metadata any-of, signed INT4 dot, Hamming popcount and ordered Top-K",
                               "host_end_to_end": "Initial plane copies, reload, query bitplane packing, scan and result serialization; excludes file I/O, fixture parsing and comparison",
                               "matched_fpga": "Compare scan with cycles / 100 MHz and end-to-end with measured host end-to-end; no FPGA observation in this check"},
              "cases": cases}
    publish(args.report, json_bytes(report))


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError) as error:
        sys.exit(f"BILLET-R1 matched CPU: {error}")
