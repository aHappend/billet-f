#!/usr/bin/env python3
"""Decode the staged HIL campaign and retain the real focused SoftShell witness."""

import argparse
from copy import deepcopy
import hashlib
import json
from pathlib import Path
import resource
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
from hil_campaign import IDS, cases, decode_payload, stage_payload
from verify import BOARD, ROOT, check_shell, digest, json_at, require, run_sim, write_json


def rejected_payloads(envelope, expected):
    def vector(payload, ident):
        return payload["runs"][0]["vectors"][IDS.index(ident)]["inputs"]

    def incomplete_bank(payload):
        vector(payload, "impulse_dc")["coefficients"].pop()

    def short_stream(payload):
        vector(payload, "stream_16384")["samples"].pop()

    def wrong_run_count(payload):
        payload["runs"].pop()

    def wrong_vector_count(payload):
        payload["runs"][0]["vectors"].pop()

    def reversed_phases(payload):
        vector(payload, "reload_low_to_high")["phases"].reverse()

    def missing_phase(payload):
        vector(payload, "reload_low_to_high")["phases"].pop()

    controls = [
        ("run_count", wrong_run_count, "invalid staged run count"),
        ("vector_count", wrong_vector_count, "invalid vector count"),
        ("coefficient_count", incomplete_bank, "invalid coefficient count"),
        ("stream_count", short_stream, "invalid sample count"),
        ("phase_count", missing_phase, "exactly two ordered phases"),
        ("phase_order", reversed_phases, "payload or phase order differs"),
    ]
    for value in (True, 1.0, "1", -1, 65536):
        controls.append((f"invalid_sample:{value!r}",
                         lambda p, x=value: vector(p, "impulse_dc")["samples"].__setitem__(0, x),
                         "must be unsigned 16-bit integers"))
    result = []
    for name, mutate, reason in controls:
        modified = deepcopy(envelope)
        mutate(modified)
        try:
            decode_payload(modified, expected)
        except ValueError as error:
            require(reason in str(error).lower(), f"{name}: unexpected rejection: {error}")
            result.append({"control": name, "observed_rejection": str(error)})
        else:
            raise ValueError(f"{name}: accepted malformed staged payload")
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--golden", type=Path, required=True)
    parser.add_argument("--report", type=Path, required=True)
    args = parser.parse_args()
    out = args.report.resolve()
    out.parent.mkdir(parents=True, exist_ok=True)
    require(not out.exists(), f"Report already exists: {out}")
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    report = {"schema": "billet-f1-hil-vector-decode-shell-witness/v1", "passed": False,
              "scope": "Linux reference decode and focused SoftShell simulation, not Windows CompileOnly",
              "physical_execution": False, "engineering_acceptance": False}
    try:
        golden = args.golden.resolve(strict=True)
        report["golden_sha256"] = digest(golden)
        expected = cases(golden)
        staged = out.parent / "vectors.json"
        require(not staged.exists(), f"Staging artifact already exists: {staged}")
        blob = stage_payload(json_at(ROOT / BOARD), staged)
        envelope = json.loads(blob)
        decoded = decode_payload(envelope, expected)
        report.update({"payload_sha256": hashlib.sha256(blob).hexdigest(), "payload_bytes": len(blob),
                       "decoded_instances": len(decoded), "decoded": decoded,
                       "rejected_payloads": rejected_payloads(envelope, expected)})
        run, vectors = run_sim(out.parent, golden, "tb_shell", full=False)
        report["simulation"] = run
        require([v.id for v in vectors] == ["asymmetric"], "Focused shell witness must use the frozen asymmetric case")
        report["coverage"] = check_shell(run, vectors, False)
        report["passed"] = True
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as error:
        report["error"] = str(error)
        print(f"hil_vector_decode_shell_witness: {error}", file=sys.stderr)
    write_json(out, report)
    return 0 if report["passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
