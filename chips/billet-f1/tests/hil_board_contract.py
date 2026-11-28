#!/usr/bin/env python3
"""Verify the managed board inputs, exact goldens and expanded campaign envelope offline."""

import argparse
import hashlib
import json
from pathlib import Path
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
from billet_oracle import raw
from hil_campaign import (INPUT_LIMIT, LONG_STREAMS, RETAINED, RUNS, TRACE_LIMIT, cases, decode_inputs,
                          decode_payload, fixture_bindings, stage_payload)
from verify import BOARD, MAGIC, PLATFORM, PROTOCOL, REFERENCE, ROOT, binding, digest, json_at, require, write_json


RETAINED_PINS = {
    "asymmetric": ("24d8a1bf1c4e472fa102faeb313f308927d47b6db26ca8e0097f8e954a444182",
                   "0290fa06daca1e48ef8dc283fc032a9d01fd4167c1e28c628f639fc7e70f9f28"),
    "clipping": ("dea318fafbe98c1ceeb1e5d99951792007ccf79a3e745da72b48933b83e40392",
                 "56d3154d265aeed5c79c8a7486ea7b3fb023559602e3c085b5e9988ceab97c96"),
    "ties": ("637adaa69f85dfeaac76f2b7d673e48d175165e1cf9943a418aa3c016438c807",
             "6b0cda1f1dddd7ff40bbe6fb0d3a21cd02d9c6df9e2a49d1502a5cfbfae1075b"),
    "stream_256": ("09ced5301160b5465a27e4c53226141da7ccc3b80cf0d906e93ea80d5eb2ec6f",
                   "69220b79a7e0b605e10951cf54fb1e9cdb8ee2767dee1f1e105f89a6d693dd1a"),
}
TRACE_SOURCE = {
    "receipt_sha256": "5e2852891de97e98f2f5c77c0f4d2eaf9ab2923a2f4120e93027be476796e697",
    "physical_trace_sha256": "14c90d719e2efb2bee4d6f2bb67dec47ee35015510613c17082ce3b43044cc9d",
    "campaign_result_sha256": "98259aa8d56cedff5a8d2f6ce5da1c37ba6e9c52e0886916281c70d59fcfab1f",
    "attempt": 32,
    "capture_s": 10.704250700073317,
    "worst_wall_s_per_sample": 7.875e-6,
}


def verify_platform(native):
    reference = json_at(ROOT / REFERENCE)
    config = json_at(ROOT / PLATFORM)
    require(config == reference["platform_config_template"], "Platform template differs from NETSYS17 reference")
    for name in ("prior_campaign", "prior_campaign_result", "prior_image"):
        expected = reference["prior_image_sha256"] if name == "prior_image" else config[f"{name}_sha256"]
        require(digest(ROOT / config[name]) == expected, f"Bound recovery prerequisite changed: {name}")
    collector = reference["collector_entrypoint"]
    require((ROOT / collector["path"]).read_text() == collector["exact_python_source"],
            "Collector entrypoint differs from the native reference")
    require(set(native) == {"expected_magic_hex", "runs", "native_collector", "experiment_plan"}
            and native["expected_magic_hex"] == MAGIC and type(native["runs"]) is int and native["runs"] == RUNS,
            "Wrong board magic, run count or top-level contract")
    desired = {
        "argv": ["python3", collector["path"], "--config", PLATFORM],
        "managed_board_owner": True, "timeout_s": 4800, "configuration": binding(PLATFORM),
        "dma_ownership": reference["board_hil_json_contract"]["required_top_level_fields"]
                                 ["native_collector"]["dma_ownership"],
        "api_sources": [binding(REFERENCE)],
        "workload_sources": {"business_script": binding(config["business_script"]),
                             "companion": binding(config["companion"])},
    }
    require(native["native_collector"] == desired, "Native collector paths/hashes do not match bound inputs")
    return config


def verify_fixtures(plan, expected, golden):
    require(set(plan) == {"protocol", "workload_protocol", "vectors"}
            and plan["protocol"] == "reviewed-native-v1" and plan["workload_protocol"] == PROTOCOL,
            "Wrong native experiment protocol")
    specs = plan["vectors"]
    require(type(specs) is list and len(specs) == len(expected) == 12, "Expected 12 distinct campaign vectors")
    receipts = []
    for spec, case in zip(specs, expected):
        require(spec == fixture_bindings(case, golden), f"Invalid vector pin or order: {case.id}")
        source, target = (ROOT / spec[key]["path"] for key in ("input", "expected"))
        if case.id in RETAINED_PINS:
            require((spec["input"]["sha256"], spec["expected"]["sha256"]) == RETAINED_PINS[case.id],
                    f"{case.id}: retained fixture identity changed")
        document = json_at(source)
        require(type(document) is dict and set(document) == {"inputs"}
                and decode_inputs(case.id, document["inputs"]) == case.phases and document["inputs"] == case.inputs,
                f"{case.id}: inputs differ from the independent campaign")
        observed = target.read_bytes()
        require(observed == raw(case.expected), f"{case.id}: expected bytes differ from the independent oracle")
        counts = [len(p.samples) for p in case.phases]
        if case.id in LONG_STREAMS:
            require(counts == [LONG_STREAMS[case.id]] and len(observed) == 2 * counts[0],
                    f"{case.id}: stress vector is not one complete continuous job")
        receipts.append({"id": case.id, "phase_samples": counts, "expected_bytes": len(observed),
                         "expected": spec["expected"], "input_bytes": source.stat().st_size,
                         "oracle_observations": case.observations})
    # Compare ordered numeric bank/sample phases, not file names or JSON formatting.
    require(len({case.phases for case in expected}) == 12, "Repeated numeric stimulus is not a distinct vector")
    novelty = [case.id for case in expected if case.id not in RETAINED]
    stress = [row["id"] for row in receipts
              if max(row["phase_samples"]) >= 128 or row["input_bytes"] >= 1024 or row["expected_bytes"] >= 512]
    require(len(novelty) == 8 and len(stress) >= 2 and LONG_STREAMS.keys() <= set(stress),
            "Insufficient generation-novel or sustained stress workloads")
    return receipts, novelty, stress


def budget(rows, staged_bytes, business_timeout_s):
    samples = sum(sum(row["phase_samples"]) for row in rows)
    jobs = sum(len(row["phase_samples"]) for row in rows)
    # Leave space for the envelope, metrics and bounded transaction records (including the summary).
    trace_upper = 32768 + 1024 * len(rows) + 256 * (32 + 64 * len(rows)) + 4 * samples
    require(trace_upper <= TRACE_LIMIT, "Full output_hex plus trace metadata exceeds the transport budget")
    headroom = 2.5
    predicted = headroom * (TRACE_SOURCE["capture_s"] + samples * TRACE_SOURCE["worst_wall_s_per_sample"])
    require(predicted < min(business_timeout_s, 150), "Expanded campaign exceeds the retained business/MMIO time budget")
    return {"instance_samples": samples, "jobs": jobs,
            "staged_bytes": staged_bytes, "staged_limit_bytes": INPUT_LIMIT,
            "trace_upper_bytes": trace_upper, "trace_limit_bytes": TRACE_LIMIT,
            "windows_capture_limit_bytes": 4 * 1024**2, "business_timeout_s": business_timeout_s,
            "mmio_deadline_s": 150, "projected_business_s": predicted, "headroom": headroom,
            "timing_basis_retained_netsys17_softreg": TRACE_SOURCE}


def qualify(golden, report):
    native = json_at(ROOT / BOARD)
    config = verify_platform(native)
    expected = cases(golden)
    vectors, novel, stress = verify_fixtures(native["experiment_plan"], expected, golden)
    with tempfile.TemporaryDirectory(prefix="billet-board-contract-") as folder:
        payload = stage_payload(native, Path(folder) / "vectors.json")
    rows = decode_payload(json.loads(payload), expected)
    report.update({"board_hil": binding(BOARD), "native_runs": RUNS, "vectors": vectors,
                   "decoded_instances": len(rows), "staged_sha256": hashlib.sha256(payload).hexdigest(),
                   "novelty_baseline": "Four retained run-0001 vectors; no bound parent campaign",
                   "novel_vectors": novel, "stress_vectors": stress,
                   "staging_and_timing": budget(rows, len(payload), config["business_timeout_seconds"])})


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--golden", type=Path, required=True)
    parser.add_argument("--report", type=Path, required=True)
    args = parser.parse_args()
    report = {"schema": "billet-f1-verifier/v1", "check": "board_contract", "passed": False,
              "scope": "Offline board contract and byte consistency only", "hardware_access": False,
              "physical_execution": False, "engineering_acceptance": False}
    args.report.parent.mkdir(parents=True, exist_ok=True)
    require(not args.report.exists(), f"Report already exists: {args.report}")
    try:
        golden = args.golden.resolve(strict=True)
        report["golden_sha256"] = digest(golden)
        qualify(golden, report)
        report["passed"] = True
    except (OSError, ValueError, KeyError, TypeError) as error:
        report["error"] = str(error)
        print(f"board_contract: {error}", file=sys.stderr)
    write_json(args.report, report)
    return 0 if report["passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
