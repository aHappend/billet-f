#!/usr/bin/env python3
"""Reproduce the App2 startup status in simulation, not on NETSYS17."""

import argparse
import hashlib
import json
import math
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time

SELECTION = "platform-inputs/longspeak/prepared/compiler-selection.json"
SELECTION_SHA = "c46e46ba9083c12df7154b38fadea3a079ebab12ad819e4dcf04be9f8f615dda"
MANIFEST = "rtl/longspeak_sources.json"
ABI = "fpga/longspeak/Types/ShellTypes.sv"
TB = "tests/softregs_startup_tb.sv"
TOP = "softregs_startup_tb"
TARGET = "bedrock-longspeak-arria10"
TOPOLOGY = ("shell.sv", "Common/PCIeGen3/PCIe_Gen3.sv")
BEDROCK = (
    "Common/PCIeGen3/PCIe_Types.sv",
    "Common/BasicComponents/shell_pipemux_prim.v",
    "Common/BasicComponents/shell_pipemux16.v",
    "Common/BasicComponents/shell_pipemux64.v",
    "Common/BasicComponents/shell_pipemux.sv",
    "Common/BasicComponents/shell_fifo.v",
    "Common/BasicComponents/shell_async_fifo.v",
    "Common/PCIeGen3/PCIe_Reg_Access.sv",
    "Common/SoftRegs/SoftRegs.sv",
)
TRIALS = {"read_only", "write_magic", "write_abi", "write_status_early", "write_bad_command"}


def payload(path, pin=None):
    data = path.read_bytes()
    digest = hashlib.sha256(data).hexdigest()
    if pin is not None and digest != pin:
        raise ValueError(f"{path}: expected SHA-256 {pin}, observed {digest}")
    return data


def stage_sources(root, stage):
    selection_bytes = payload(root / SELECTION, SELECTION_SHA)
    selection = json.loads(selection_bytes)
    pins = selection["compiler_file_sha256"]
    fitted, bedrock = Path(selection["project_root"]), Path(selection["bedrock_root"])

    def stage_file(name, data):
        destination = stage / name
        destination.parent.mkdir(parents=True, exist_ok=True)
        destination.write_bytes(data)

    sources = []
    for name in BEDROCK:
        external = bedrock / name
        staged = f"bedrock/{name}"
        stage_file(staged, payload(external, pins[str(external)]))
        sources.append(staged)
    topology_pins = {}
    for name in TOPOLOGY:
        external = bedrock / name
        pin = pins[str(external)]
        payload(external, pin)
        topology_pins[name] = pin

    manifest = payload(root / MANIFEST, pins[str(fitted / MANIFEST)])
    declared = json.loads(manifest)["sources"]
    for name in declared:
        if not re.fullmatch(r"rtl/[A-Za-z0-9_]+\.(sv|sdc)", name):
            raise ValueError(f"Unexpected fitted role source: {name}")
        data = payload(root / name, pins[str(fitted / name)])
        if name.endswith(".sv"):
            stage_file(name, data)
            sources.append(name)
    stage_file(ABI, payload(root / ABI, pins[str(bedrock / "Types/ShellTypes.sv")]))
    shell = ["fpga/longspeak/longspeak_dma_cdc.sv", "fpga/longspeak/SoftShell.sv"]
    for name in shell:
        stage_file(name, payload(root / name, pins[str(fitted / name)]))
    stage_file(TB, payload(root / TB))
    stage_file(MANIFEST, manifest)
    stage_file(SELECTION, selection_bytes)
    return [ABI, *sources, *shell, TB, MANIFEST, SELECTION], topology_pins


def timeout():
    remaining = [240.0]
    if "VULCAN_PATROL_CHECK_TIMEOUT_S" in os.environ:
        remaining.append(float(os.environ["VULCAN_PATROL_CHECK_TIMEOUT_S"]))
    if "VULCAN_EXECUTION_DEADLINE" in os.environ:
        remaining.append(float(os.environ["VULCAN_EXECUTION_DEADLINE"]) - time.time())
    if not all(map(math.isfinite, remaining)) or min(remaining) < 10:
        raise ValueError("Insufficient finite Runtime lease for startup simulation")
    return min(remaining) - 5


def observations(log):
    traces = {}
    for line in log.splitlines():
        if not line.startswith("STARTUP "):
            continue
        _, name, event, *fields = line.split()
        traces.setdefault(name, []).append({"event": event, **dict(field.split("=", 1) for field in fields)})
    if traces.keys() != TRIALS:
        raise ValueError(f"Missing or unexpected startup trials: {sorted(traces)}\n{log}")
    result = {}
    for name, trace in traces.items():
        transitions = [entry for entry in trace if entry["event"] == "status"]
        faults = [entry for entry in transitions
                  if not (int(entry["before"], 16) & 0xFF00) and (int(entry["after"], 16) & 0xFF00)]
        if (trace[0]["event"] != "reset" or trace[-1]["event"] != "pass" or not transitions
                or len(faults) != int(name != "read_only")):
            raise ValueError(f"Incomplete or inconsistent startup witness: {name}\n{log}")
        result[name] = {
            "first_status_transition": transitions[0],
            "first_error_transition": faults[0] if faults else None,
            "trace": trace,
        }
    return result


def run(root):
    with tempfile.TemporaryDirectory(prefix="billet-softregs-startup-", dir="/tmp") as work:
        stage = Path(work)
        inputs, topology_pins = stage_sources(root, stage)
        argv = [sys.executable, "-B", "-m", "vulcan_agent.vulcan_kit.simulation", "--project", str(stage),
                "--top", TOP, "--target", TARGET, "--define", "USE_ECC_DDR", "--vendor-lib", "altera_mf.v",
                "--jobs", "16", "--timeout-s", str(timeout())]
        argv += [arg for path in inputs for arg in ("--input", path)]
        process = subprocess.run(argv, capture_output=True, text=True, check=False)
        if not process.stdout.strip():
            raise ValueError(f"Simulator runner exited {process.returncode}:\n{process.stderr.strip()}")
        receipt = json.loads(process.stdout)
        phases = receipt["phases"]
        if process.returncode or receipt["status"] != "passed" or not receipt["inputs_current"]:
            phase = phases.get("run") or phases["build"]
            logs = "\n".join(Path(phase[key]).read_text(errors="replace")[-12000:] for key in ("stdout", "stderr"))
            raise ValueError(f"Simulation {phase['result']['status']}, exit {phase['result']['exit_code']}:\n{logs}")
        log = Path(phases["run"]["stdout"]).read_text()
        return {
            "trials": observations(log),
            "topology_sha256": topology_pins,
            "simulator": {"target": receipt["target_profile"], "tool": receipt["tool"],
                          "input_sha256": receipt["input_sha256"],
                          "phases": {name: {"argv": phase["argv"], "process": phase["result"]}
                                     for name, phase in phases.items()}},
        }


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--report", type=Path, required=True)
    args = parser.parse_args()
    result = run(Path.cwd())
    args.report.parent.mkdir(parents=True, exist_ok=True)
    with args.report.open("x", encoding="utf-8") as file:
        json.dump({"schema": "billet-r1-softregs-startup/v1", "status": "passed",
                   "scope": "Native BAR decode, Bedrock SoftRegs and Role RTL; modeled reset and DDR/DMA links. "
                            "No PCIe hard IP, Windows initiator, or physical DDR calibration.",
                   "primitive_models": {"scfifo": "Test-only registered show-ahead model. The pinned vendor model "
                                                   "stored the first entry but left empty asserted under Verilator; "
                                                   "the same isolated enqueue passed under four-state Icarus.",
                                        "dcfifo": "Pinned Quartus altera_mf.v"},
                   "physical_execution": False, "engineering_acceptance": False, **result}, file, indent=2)
        file.write("\n")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError) as error:
        sys.exit(f"BILLET-R1 SoftRegs startup failed: {error}")
