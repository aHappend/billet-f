#!/usr/bin/env python3
"""Compile, byte-score and measure the matched native C++ baseline."""

import argparse
import csv
import hashlib
import json
import os
from pathlib import Path
import platform
import shutil
import statistics
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent))

from billet_workloads import matched_vectors, write_matched


ROOT = Path(__file__).resolve().parents[1]
WARMUPS = 3
TRIALS = 9


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def invoke(argv, work, name, timeout, commands):
    stdout, stderr = work / f"{name}.stdout", work / f"{name}.stderr"
    record = {"argv": argv, "stdout": str(stdout), "stderr": str(stderr)}
    commands.append(record)
    with stdout.open("xb") as out, stderr.open("xb") as err:
        run = subprocess.run(argv, cwd=work, stdout=out, stderr=err, timeout=timeout, check=False)
    record["exit_code"] = run.returncode
    if run.returncode != 0:
        raise ValueError(f"{name} exited {run.returncode}; see {stderr}")
    return stdout


def run_cpu(args, work, receipt):
    path = shutil.which("g++")
    if not path:
        raise ValueError("g++ is not installed")
    compiler = str(Path(path).resolve(strict=True))
    commands = receipt["commands"]
    version = invoke([compiler, "--version"], work, "tool", 10, commands)
    receipt["tool"] = {"path": compiler, "sha256": digest(Path(compiler)), "version": version.read_text().strip()}
    allowed = sorted(os.sched_getaffinity(0))
    threads = min(4, len(allowed))
    receipt["cpu"] = {"model": next(line.split(":", 1)[1].strip()
                                    for line in Path("/proc/cpuinfo").read_text().splitlines()
                                    if line.startswith("model name")),
                      "architecture": platform.machine(), "affinity": allowed, "max_workers": threads}
    if platform.machine() != "x86_64":
        raise ValueError("The little-endian optimized CPU baseline is qualified for x86_64")
    vectors = list(matched_vectors(args.golden))
    fixture, expected, actual = (work / f"{name}.bin" for name in ("input", "expected", "observed"))
    write_matched(vectors, fixture, expected)
    receipt["workload"] = {"golden_sha256": digest(args.golden), "fixture_sha256": digest(fixture),
                           "expected_sha256": digest(expected), "cases": len(vectors)}
    executable = work / "matched_cpu"
    source = ROOT / "tests/matched_cpu.cpp"
    invoke([compiler, "-std=c++17", "-O3", "-march=native", "-fopenmp", str(source),
            "-o", str(executable)], work, "build", 120, commands)
    receipt["source_sha256"] = digest(source)
    receipt["executable_sha256"] = digest(executable)
    timings = invoke([str(executable), str(fixture), str(expected), str(actual), str(threads)],
                     work, "run", 490, commands)
    if expected.read_bytes() != actual.read_bytes():
        raise ValueError(f"Native CPU results differ from the independently generated output: {actual}")
    with timings.open() as stream:
        rows = list(csv.DictReader(stream))
    if len(rows) != len(vectors) * TRIALS:
        raise ValueError("Unexpected timing trial count")
    performance = []
    for index, vector in enumerate(vectors):
        samples, taps = len(vector.samples), len(vector.coefficients)
        workers = threads if samples >= 4096 else 1
        group = rows[index * TRIALS:(index + 1) * TRIALS]
        for trial, row in enumerate(group):
            if tuple(int(row[key]) for key in ("case", "taps", "samples", "threads", "trial")) != (
                    index, taps, samples, workers, trial):
                raise ValueError(f"Misbound timing row: {row}")
        result = {"id": vector.id, "taps": taps, "samples": samples, "workers": workers,
                  "warmups": WARMUPS, "trials": TRIALS}
        for name in ("compute", "copy_inclusive"):
            times = [int(row[f"{name}_ns"]) for row in group]
            if min(times) <= 0:
                raise ValueError(f"Non-positive timing for {vector.id}: {times}")
            median = statistics.median(times)
            result[name] = {"trial_ns": times, "median_ns": median, "samples_per_s": samples * 1e9 / median}
        performance.append(result)
    receipt["observed_sha256"] = digest(actual)
    receipt["performance"] = performance


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--golden", type=Path, required=True)
    parser.add_argument("--report", type=Path, required=True)
    args = parser.parse_args(argv)
    args.report = args.report.resolve()
    args.golden = args.golden.resolve(strict=True)
    args.report.parent.mkdir(parents=True, exist_ok=True)
    with args.report.open("x", encoding="utf-8") as output:
        work = Path(tempfile.mkdtemp(prefix="billet-matched-cpu-", dir=args.report.parent))
        receipt = {"schema": "billet-f1-matched-baseline/v1", "backend": "cpu", "passed": False,
                   "workspace": str(work), "commands": [], "engineering_acceptance": False,
                   "boundaries": {"compute": "Native FIR on prepacked host input and coefficients",
                                  "copy_inclusive": "Host packing/copy in, FIR, host copy out; no device I/O"}}
        try:
            run_cpu(args, work, receipt)
            receipt["passed"] = True
        except (OSError, ValueError, subprocess.SubprocessError) as error:
            receipt["error"] = str(error)
            print(error, file=sys.stderr)
        json.dump(receipt, output, indent=2, sort_keys=True)
        output.write("\n")
    return 0 if receipt["passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
