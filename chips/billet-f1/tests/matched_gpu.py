#!/usr/bin/env python3
"""Compile, byte-score and measure the device-bound CUDA baseline."""

import argparse
import csv
import hashlib
import json
import os
from pathlib import Path
import statistics
import subprocess
import sys
import tempfile

from billet_workloads import matched_vectors, write_matched


SOURCE_DIR = Path(__file__).resolve().parent
NVCC = Path("/usr/local/cuda-12.8/bin/nvcc")
GPU_UUID = "GPU-72785cc7-7de4-f849-e712-a03528e46823"
WARMUPS, TRIALS, BLOCK_THREADS = 3, 9, 128
# These are inputs from the settled CPU receipt, not a dependency on its mutable report path.
MATCHED_WORKLOAD = {
    "cases": 53,
    "golden_sha256": "850113e64336bc02ae14f652c62ab6dd2853f64fac24c5262f5a4b406b2c4d24",
    "fixture_sha256": "d73a5f7e4d6c1a2bd490f6714f1e5173fcb9147aa997361069be95453fc296b5",
    "expected_sha256": "870fc744b083b2db88996af983a6543985dd22aa6c83f235dfe89dc92c0f34e3",
}
TIMING_FIELDS = (
    "case", "taps", "samples", "blocks", "threads_per_block", "trial", "compute_ns", "copy_inclusive_ns",
)


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def invoke(argv, work, name, timeout, commands):
    stdout, stderr = work / f"{name}.stdout", work / f"{name}.stderr"
    record = {"argv": argv, "stdout": str(stdout), "stderr": str(stderr), "timeout_s": timeout}
    commands.append(record)
    with stdout.open("xb") as out, stderr.open("xb") as err:
        try:
            run = subprocess.run(argv, cwd=work, stdout=out, stderr=err, timeout=timeout, check=False)
        except subprocess.TimeoutExpired as error:
            record["timed_out"] = True
            raise ValueError(f"{name} timed out after {timeout}s; see {stderr}") from error
    record["exit_code"] = run.returncode
    if run.returncode != 0:
        raise ValueError(f"{name} exited {run.returncode}; see {stderr}")
    return stdout


def read_gpu(stream):
    uuid, major, minor, runtime, driver, headers, name = stream.readline().rstrip("\n").split("\t", 6)
    if uuid != GPU_UUID:
        raise ValueError(f"Native CUDA process reported {uuid}, expected {GPU_UUID}")
    major, minor, runtime, driver, headers = map(int, (major, minor, runtime, driver, headers))
    if major <= 0 or minor < 0 or min(runtime, driver, headers) <= 0 or not name:
        raise ValueError("Incomplete native CUDA device/tool identity")
    return {"uuid": uuid, "name": name, "compute_capability": f"{major}.{minor}",
            "runtime_version": runtime, "driver_version": driver, "headers_version": headers,
            "cuda_visible_devices": os.environ.get("CUDA_VISIBLE_DEVICES")}


def read_performance(rows, vectors, expected, observed):
    if tuple(next(rows, ())) != TIMING_FIELDS:
        raise ValueError("Unexpected native CUDA timing fields")
    timings = list(rows)
    if len(timings) != len(vectors) * TRIALS:
        raise ValueError(f"Expected {len(vectors) * TRIALS} timing rows, got {len(timings)}")
    size = 2 * sum(len(case.samples) for case in vectors)
    if len(expected) != size or len(observed) != size:
        raise ValueError(f"Expected {size} output bytes, got oracle={len(expected)}, CUDA={len(observed)}")

    offset = 0
    performance = []
    for index, case in enumerate(vectors):
        samples, taps = len(case.samples), len(case.coefficients)
        end = offset + 2 * samples
        want, got = expected[offset:end], observed[offset:end]
        if want != got:
            byte = next(i for i, (a, b) in enumerate(zip(want, got)) if a != b)
            raise ValueError(f"{case.id}: byte {byte} expected {want[byte]:02x}, observed {got[byte]:02x}")
        offset = end

        blocks = (samples + BLOCK_THREADS - 1) // BLOCK_THREADS
        compute, copy_inclusive = [], []
        for trial, row in enumerate(timings[index * TRIALS:(index + 1) * TRIALS]):
            *key, compute_ns, copy_inclusive_ns = map(int, row)
            if key != [index, taps, samples, blocks, BLOCK_THREADS, trial]:
                raise ValueError(f"Misbound CUDA timing for {case.id}: {row}")
            if min(compute_ns, copy_inclusive_ns) <= 0:
                raise ValueError(f"Non-positive CUDA timing for {case.id}: {row}")
            compute.append(compute_ns)
            copy_inclusive.append(copy_inclusive_ns)
        result = {"id": case.id, "taps": taps, "samples": samples, "blocks": blocks,
                  "threads_per_block": BLOCK_THREADS, "warmups": WARMUPS, "trials": TRIALS,
                  "comparison": {"format": "bytes", "passed": True, "bytes": len(got),
                                 "expected_sha256": hashlib.sha256(want).hexdigest(),
                                 "observed_sha256": hashlib.sha256(got).hexdigest()}}
        for name, times in (("compute", compute), ("copy_inclusive", copy_inclusive)):
            median = statistics.median(times)
            result[name] = {"trial_ns": times, "median_ns": median, "samples_per_s": samples * 1e9 / median}
        performance.append(result)
    return performance


def run_gpu(golden, work, receipt):
    golden_sha = digest(golden)
    if golden_sha != MATCHED_WORKLOAD["golden_sha256"]:
        raise ValueError(f"Unexpected frozen oracle SHA-256: {golden_sha}")
    vectors = list(matched_vectors(golden))
    fixture, expected, observed = (work / f"{name}.bin" for name in ("input", "expected", "observed"))
    receipt["artifacts"] = {"fixture": str(fixture), "expected": str(expected), "observed": str(observed)}
    write_matched(vectors, fixture, expected)
    workload = {"cases": len(vectors), "golden_sha256": golden_sha,
                "fixture_sha256": digest(fixture), "expected_sha256": digest(expected)}
    receipt["workload"] = workload
    for key, value in MATCHED_WORKLOAD.items():
        if workload[key] != value:
            raise ValueError(f"Retained CPU workload {key} mismatch: expected {value}, got {workload[key]}")

    source = SOURCE_DIR / "matched_gpu.cu"
    receipt["source_hashes"] = {
        name: digest(SOURCE_DIR / name)
        for name in ("matched_gpu.py", "matched_gpu.cu", "billet_workloads.py", "billet_oracle.py")
    }
    receipt["source_sha256"] = receipt["source_hashes"][source.name]
    commands = receipt["commands"]
    version = invoke([str(NVCC), "--version"], work, "tool", 10, commands).read_text().strip()
    if not version:
        raise ValueError("Pinned nvcc emitted no version identity")
    receipt["tool"] = {"path": str(NVCC), "sha256": digest(NVCC), "version": version, "target": "sm_70"}
    executable = work / "matched_gpu"
    invoke([str(NVCC), "-std=c++17", "-O3", "-gencode", "arch=compute_70,code=sm_70",
            str(source), "-o", str(executable)], work, "build", 180, commands)
    receipt["executable_sha256"] = digest(executable)
    timings = invoke([str(executable), str(fixture), str(expected), str(observed), GPU_UUID],
                     work, "run", 490, commands)
    actual = observed.read_bytes()
    receipt["observed_sha256"] = hashlib.sha256(actual).hexdigest()
    with timings.open() as stream:
        receipt["gpu"] = read_gpu(stream)
        receipt["performance"] = read_performance(csv.reader(stream), vectors, expected.read_bytes(), actual)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--golden", type=Path, required=True)
    parser.add_argument("--report", type=Path, required=True)
    args = parser.parse_args(argv)
    report = args.report.resolve()
    report.parent.mkdir(parents=True, exist_ok=True)
    with report.open("x", encoding="utf-8") as output:
        work = Path(tempfile.mkdtemp(prefix="billet-matched-gpu-", dir=report.parent))
        receipt = {"schema": "billet-f1-matched-baseline/v1", "backend": "gpu", "passed": False,
                   "workspace": str(work), "commands": [], "engineering_acceptance": False,
                   "boundaries": {"compute": "CUDA events around the FIR kernel on resident buffers",
                                  "copy_inclusive": "Host wall time from packed coefficient/sample upload "
                                                    "through FIR and synchronized output download"}}
        try:
            run_gpu(args.golden.resolve(strict=True), work, receipt)
            receipt["passed"] = True
        except (OSError, ValueError, subprocess.SubprocessError) as error:
            receipt["error"] = str(error)
            print(error, file=sys.stderr)
        json.dump(receipt, output, indent=2, sort_keys=True)
        output.write("\n")
    return 0 if receipt["passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
