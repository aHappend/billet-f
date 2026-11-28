"""Verify an independently admitted NETSYS17 CompileOnly publication offline.

This check does not run PowerShell, access a board, or satisfy board_preflight.
The reconciliation is historical context, not evidence of a successful compile.
"""

import argparse
import hashlib
import json
from pathlib import Path
import re
import stat
import sys


RUN = "run-0001"
CONTRACT_SHA256 = "98557fa31b8e1a6f5efa72d34b59339b1d92bdd245bd6a65cfe8762d7e9aecbd"
REPORT = "tests/run-0001/netsys17-compileonly-report.json"
RECONCILIATION = "evidence/netsys17-compileonly-reconciliation-d7aa460.json"
RECONCILIATION_SHA256 = "bb873aec0302742990de90a91b07872f4ae1ba3322a073d21de17e5861ab12dd"
MANIFEST = "fpga/board_hil.json"
MANIFEST_SHA256 = "1cad96a0ed4089ffdd1b7ad00797450e11bc162f8d6baaeb043605e03b76160e"
SCRIPT = "tests/business-test.ps1"
COMPANION = "tests/Workload.cs"
CONFIG = "tests/platform_config.json"
HOST_REFERENCE = "platform-inputs/netsys17/host-board-reference.json"
PRE_FIX_COMPANION_SHA256 = "ae6b0f7c8a0f0f0935724b13ad01c908fbf20e2132ebcfd11488ce0b8186b6b5"
PRODUCER = "Runtime publication of the NETSYS17 Windows PowerShell CompileOnly diagnostic from tests/business-test.ps1"

# No diagnostic path or digest was supplied to this review. A later independent
# admission must bind the producer's actual project-relative path and SHA-256 here.
PUBLICATION: tuple[str, str] | None = None

SHA256 = re.compile(r"[0-9a-f]{64}")
PATH_COMPONENT = re.compile(r"[A-Za-z0-9_][A-Za-z0-9_.-]*")
RESERVED = {".vulcan", ".tooling", ".git", "vulcan"}


class EvidenceError(ValueError):
    pass


def project_path(name):
    path = Path(".")
    for component in name.split("/"):
        if (not PATH_COMPONENT.fullmatch(component) or component.endswith(".")
                or component.casefold() in RESERVED):
            raise EvidenceError(f"Not an allowed project-relative path: {name!r}")
        path /= component
        if path.is_symlink():
            raise EvidenceError(f"Symlink not allowed in evidence path: {path}")
    return path


def read_file(name):
    path = project_path(name)
    if not stat.S_ISREG(path.stat().st_mode):
        raise EvidenceError(f"Not a regular file: {name}")
    return path.read_bytes()


def read_pinned(name, expected):
    if not isinstance(expected, str) or not SHA256.fullmatch(expected):
        raise EvidenceError(f"{name}: invalid SHA-256 pin")
    data = read_file(name)
    actual = hashlib.sha256(data).hexdigest()
    if actual != expected:
        raise EvidenceError(f"{name}: SHA-256 mismatch (expected {expected}, got {actual})")
    return data


def unique_object(pairs):
    obj = {}
    for key, value in pairs:
        if key in obj:
            raise EvidenceError(f"duplicate JSON member: {key!r}")
        obj[key] = value
    return obj


def reject_constant(value):
    raise EvidenceError(f"invalid JSON constant: {value}")


def json_object(data, name):
    try:
        obj = json.loads(data.decode("utf-8"), object_pairs_hook=unique_object,
                         parse_constant=reject_constant)
    except (UnicodeDecodeError, json.JSONDecodeError, EvidenceError) as exc:
        raise EvidenceError(f"{name}: {exc}") from exc
    if not isinstance(obj, dict):
        raise EvidenceError(f"{name}: expected a JSON object")
    return obj


def declared_pin(entry, path):
    if not isinstance(entry, dict) or entry.get("path") != path:
        raise EvidenceError(f"{MANIFEST}: expected a binding for {path}")
    digest = entry.get("sha256")
    if not isinstance(digest, str) or not SHA256.fullmatch(digest):
        raise EvidenceError(f"{MANIFEST}: invalid SHA-256 pin for {path}")
    return digest


def board_pins():
    data = read_file(MANIFEST)
    board = json_object(data, MANIFEST)
    try:
        native = board["native_collector"]
        workload = native["workload_sources"]
        pins = {
            SCRIPT: declared_pin(workload["business_script"], SCRIPT),
            COMPANION: declared_pin(workload["companion"], COMPANION),
            CONFIG: declared_pin(native["configuration"], CONFIG),
            HOST_REFERENCE: declared_pin(native["api_sources"][0], HOST_REFERENCE),
        }
    except (KeyError, IndexError, TypeError) as exc:
        raise EvidenceError(f"{MANIFEST}: missing or malformed native collector bindings") from exc

    # Permit the companion-pin refresh alone; preserve every other reviewed byte.
    old = PRE_FIX_COMPANION_SHA256.encode("ascii")
    current = pins[COMPANION].encode("ascii")
    if current != old:
        if data.count(current) != 1:
            raise EvidenceError(f"{MANIFEST}: refreshed companion pin is not unique")
        data = data.replace(current, old, 1)
    if hashlib.sha256(data).hexdigest() != MANIFEST_SHA256:
        raise EvidenceError(f"{MANIFEST}: differs from the reviewed manifest beyond the companion pin")
    return pins


def verify_publication(publication, pins):
    name, digest = publication
    proof = json_object(read_pinned(name, digest), name)
    if proof.get("engine") != "Windows PowerShell" or proof.get("mode") != "CompileOnly":
        raise EvidenceError(f"{name}: expected a Windows PowerShell CompileOnly diagnostic")
    if proof.get("add_type_succeeded") is not True:
        raise EvidenceError(f"{name}: successful Add-Type was not attested")
    if proof.get("hardware_access") is not False:
        raise EvidenceError(f"{name}: hardware_access must be the JSON boolean false")
    for field, path in (("script_sha256", SCRIPT), ("companion_sha256", COMPANION)):
        if path not in pins or proof.get(field) != pins[path]:
            raise EvidenceError(f"{name}: {field} does not match the reviewed binding for {path}")


def collect():
    errors = []
    pins = {}
    try:
        read_pinned(RECONCILIATION, RECONCILIATION_SHA256)
    except (OSError, EvidenceError) as exc:
        errors.append(str(exc))
    try:
        pins = board_pins()
    except (OSError, EvidenceError) as exc:
        errors.append(str(exc))
    else:
        for path, digest in pins.items():
            try:
                read_pinned(path, digest)
            except (OSError, EvidenceError) as exc:
                errors.append(str(exc))
        if pins[COMPANION] == PRE_FIX_COMPANION_SHA256:
            errors.append(f"{MANIFEST}: {COMPANION} still has the pre-fix CS0649 pin")

    publication = None
    if PUBLICATION is None:
        errors.append(f"Missing platform publication: {PRODUCER}; no independently admitted path and SHA-256 were supplied")
    else:
        path, digest = PUBLICATION
        publication = {"path": path, "sha256": digest}
        try:
            verify_publication(PUBLICATION, pins)
        except (OSError, EvidenceError) as exc:
            errors.append(f"{PRODUCER}: {exc}")

    return {
        "schema": "billet-r1-netsys17-compileonly-check/v1",
        "run": RUN,
        "contract_sha256": CONTRACT_SHA256,
        "compile_only_verified": not errors,
        "publication": publication,
        "board_preflight": "separate independent evidence required; not evaluated",
        "errors": errors,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--report", default=REPORT, choices=(REPORT,))
    args = parser.parse_args()
    report = collect()
    for error in report["errors"]:
        print(error, file=sys.stderr)
    try:
        with project_path(args.report).open("x", encoding="utf-8", newline="\n") as stream:
            json.dump(report, stream, indent=2)
            stream.write("\n")
    except (OSError, EvidenceError) as exc:
        print(f"Cannot publish {args.report}: {exc}", file=sys.stderr)
        return 1
    return 0 if report["compile_only_verified"] else 1


if __name__ == "__main__":
    sys.exit(main())
