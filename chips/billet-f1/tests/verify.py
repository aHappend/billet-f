#!/usr/bin/env python3
"""Managed Billet-F1 verifier; this CLI never opens or programs a board."""

import argparse
import hashlib
import json
from pathlib import Path
import re
import resource
import shutil
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent))

from billet_oracle import TAPS, raw
from billet_workloads import behavior_rows, board_vectors, shell_vectors


ROOT = Path(__file__).resolve().parents[1]
SHELL = (
    "fpga/longspeak/Types/ShellTypes.sv",
    "fpga/longspeak/longspeak_dma_cdc.sv",
    "fpga/longspeak/SoftShell.sv",
)
MAGIC = "0x42494c4c45544631"
PROTOCOL = "softreg-readback/v1"
REFERENCE = "platform-inputs/netsys17/host-board-reference.json"
PLATFORM = "tests/platform_config.json"
BOARD = "fpga/board_hil.json"
MUTANTS = {
    "reverse_taps": (
        "rtl/billet_f1_mac.sv",
        "assign coeff_addr = busy ? next_tap : '0;",
        "assign coeff_addr = busy ? LAST_TAP - next_tap : LAST_TAP;",
    ),
    "truncation": (
        "rtl/billet_f1_round_sat.sv",
        "result = floor_quotient[15:0] + {15'd0, round_up};",
        "result = floor_quotient[15:0];",
    ),
    "active_bank_corruption": (
        "rtl/billet_f1_coeff_bank.sv",
        "if (active_bank)\n                bank_zero[cfg_addr] <= cfg_data;",
        "if (!active_bank)\n                bank_zero[cfg_addr] <= cfg_data;",
    ),
    "disconnected_ddr_payload": (
        "rtl/vulcan_role.sv",
        "input_beat <= active_ddr ? ddr_rsp_data : {256'd0, dma_rsp_data};",
        "input_beat <= active_ddr ? 512'd0 : {256'd0, dma_rsp_data};",
    ),
}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def digest(path):
    with Path(path).open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def json_at(path):
    return json.loads(Path(path).read_bytes())


def write_json(path, document):
    with path.open("x", encoding="utf-8", newline="\n") as out:
        json.dump(document, out, indent=2, sort_keys=True)
        out.write("\n")


def binding(path):
    return {"path": Path(path).as_posix(), "sha256": digest(ROOT / path)}


def source_manifest():
    manifest = json_at(ROOT / "rtl/longspeak_sources.json")
    require(manifest["schema"] == "vulcan-longspeak-sources/v1", "Unexpected role manifest schema")
    names = manifest["sources"]
    require(len(names) == len(set(names)) and {"rtl/vulcan_role.sv", "rtl/vulcan_role.sdc"} <= set(names)
            and all(re.fullmatch(r"rtl/[a-zA-Z0-9_]+\.(sv|sdc)", s) and (ROOT / s).is_file()
                    for s in names), "Role manifest incomplete or invalid")
    return [s for s in names if s.endswith(".sv")]


def setup_fixture(workspace, golden, mode, full):
    if mode == "tb_behavior":
        coverage = {}
        names = []
        for taps in TAPS:
            rows, summary = behavior_rows(taps, golden, full)
            name = f"vectors_{taps}.mem"
            (workspace / name).write_text("".join("%s %d %d %d\n" % row for row in rows), encoding="ascii")
            names.append(name)
            coverage[taps] = summary
        return names, ["+vectors=vectors"], coverage
    if mode == "tb_shell":
        vectors = list(shell_vectors(golden))
        if not full:
            vectors = vectors[:1]
        with (workspace / "vectors.mem").open("w", encoding="ascii", newline="\n") as out:
            for vec in vectors:
                print(vec.id, len(vec.samples), file=out)
                print(*(f"{v:04x}" for v in vec.coefficients), file=out)
                for x, y in zip(vec.samples, vec.expected):
                    print(f"{x:04x} {y:04x}", file=out)
        return ["vectors.mem"], ["+vectors=vectors.mem", *([] if full else ["+focused"])], vectors
    return [], [], None


def run_sim(folder, golden, mode, *, full=True, mutant=None, activity=False):
    workspace = folder / (mutant or mode)
    workspace.mkdir()
    fixtures, plusargs, coverage = setup_fixture(workspace, golden, mode, full)
    manifest = source_manifest()
    is_shell = mode == "tb_shell"
    sources = [*SHELL, *manifest, "tests/tb_shell.sv"] if is_shell else [*manifest, "tests/tb_behavior.sv"]
    for path in sources:
        dest = workspace / path
        dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(ROOT / path, dest)
    mutation = None
    if mutant:
        path, before, after = MUTANTS[mutant]
        dest = workspace / path
        text = dest.read_text()
        require(text.count(before) == 1, f"{mutant}: mutation anchor must occur exactly once in {path}")
        source_hash = digest(dest)
        dest.write_text(text.replace(before, after, 1))
        mutation = {"id": mutant, "path": path, "before": before, "after": after,
                    "original_sha256": source_hash, "mutant_sha256": digest(dest)}
    if activity:
        plusargs.append("+activity=activity.vcd")
    timeout = 510 if is_shell else 180
    argv = [sys.executable, "-m", "vulcan_agent.vulcan_kit.simulation", "--project", str(workspace),
            "--target", "bedrock-longspeak-arria10", "--top", mode, "--jobs", "2",
            "--timeout-s", str(timeout)]
    if is_shell:
        argv.extend(("--define", "USE_ECC_DDR", "--vendor-lib", "altera_mf.v"))
    for path in (*sources, *fixtures):
        argv.extend(("--input", path))
    for arg in plusargs:
        argv.extend(("--plusarg", arg))
    stdout = workspace / "runner.stdout"
    stderr = workspace / "runner.stderr"
    with stdout.open("xb") as out, stderr.open("xb") as err:
        command = subprocess.run(argv, cwd=ROOT, stdout=out, stderr=err, timeout=timeout + 30, check=False)
    run = {"argv": argv, "exit_code": command.returncode, "runner_stdout": str(stdout),
           "runner_stderr": str(stderr), "mutation": mutation}
    if command.returncode in (0, 1):
        run["simulation"] = json_at(stdout)
    return run, coverage


def observed(run):
    simulation = run.get("simulation", {})
    phase = simulation.get("phases", {}).get("run")
    if not phase:
        return ""
    return Path(phase["stdout"]).read_text(errors="replace") + Path(phase["stderr"]).read_text(errors="replace")


def successful(run):
    return run["exit_code"] == 0 and run.get("simulation", {}).get("status") == "passed"


def failed_at_run(run):
    sim = run.get("simulation", {})
    phases = sim.get("phases", {})
    built = phases.get("build", {}).get("result", {})
    ran = phases.get("run", {}).get("result", {})
    return (run["exit_code"] == 1 and sim.get("inputs_current") is True
            and built.get("status") == "passed" and built.get("process_scope_settled") is True
            and ran.get("status") == "failed" and ran.get("process_scope_settled") is True)


def check_behavior(run, coverage, full):
    require(successful(run), f"Behavior build/run failed: {run['runner_stdout']}")
    text = observed(run)
    rows = [(int(t), int(n)) for t, n in re.findall(r"^BILLET_BEHAVIOR taps=(\d+) samples=(\d+)$", text, re.M)]
    require(sorted(rows) == [(t, coverage[t]["samples"]) for t in TAPS], "Incomplete behavior comparisons")
    cells = [tuple(map(int, row)) for row in re.findall(
        r"^BILLET_CELL taps=(\d+) seed=(\d+) samples=(\d+) random=(\d+)$", text, re.M)]
    require(sorted(cells) == [(t, c["seed"], c["samples"], c["random_samples"])
                              for t in TAPS for c in coverage[t]["cells"]], "Incomplete seeded cell comparisons")
    frequency = [tuple(map(int, row)) for row in re.findall(
        r"^BILLET_FREQUENCY taps=(\d+) harmonic=(\d+) rms=(\d+)$", text, re.M)]
    if full:
        require(sorted((t, h) for t, h, rms in frequency if rms > 0) ==
                [(t, harmonic) for t in TAPS for harmonic in (1, 5)], "Incomplete steady-state comparisons")
    return {"taps": [{**coverage[t], "valid_cycles_from_accept": t, "min_input_interval_cycles": t + 1}
                     for t in TAPS],
            "frequency_reference_rms_q15_after_bit_exact_comparison": sorted(frequency)}


def check_shell(run, vectors, full):
    require(successful(run), f"SoftShell build/run failed: {run['runner_stdout']}")
    text = observed(run)
    rows = re.findall(r"^BILLET_SHELL case=([\w-]+) samples=(\d+) ddr_reads=(\d+) ddr_writes=(\d+)"
                      r" pcie_reads=(\d+) pcie_writes=(\d+)$", text, re.M)
    expected = []
    for v in vectors:
        n = len(v.samples)
        expected.append((v.id, n, (n + 31) // 32, (n + 31) // 32, (n + 15) // 16, (n + 15) // 16))
    actual = [(row[0], *map(int, row[1:])) for row in rows]
    require(actual == expected, "Incomplete SoftShell payload or handshake comparisons")
    if full:
        require("BILLET_SHELL_FAULTS descriptor_abort_resets_native_faults=passed" in text,
                "Missing descriptor, reset, abort, and native fault witness")
    jobs = re.findall(r"^BILLET_JOB path=(\w+) case=([\w-]+) cycles=(\d+)$", text, re.M)
    nominal = [(path, ident, int(cycles)) for path, ident, cycles in jobs if ident != "reset_and_abort"]
    require([(path, ident) for path, ident, _ in nominal] ==
            [(path, v.id) for v in vectors for path in ("softreg", "ddr", "pcie")],
            "Missing per-path job-cycle observations")
    keys = ("id", "samples_per_path", "ddr_reads", "ddr_writes", "pcie_reads", "pcie_writes")
    return [{**dict(zip(keys, row)),
             "simulated_job_cycles_clk100": {path: cycles for path, ident, cycles in nominal if ident == row[0]}}
            for row in actual]


def behavior(args, scratch, report):
    run, coverage = run_sim(scratch, args.golden, "tb_behavior")
    report["runs"].append(run)
    report["coverage"] = check_behavior(run, coverage, True)
    rejected, _ = run_sim(scratch, args.golden, "tb_unsupported")
    report["runs"].append(rejected)
    require(failed_at_run(rejected) and "TAP_COUNT must be 1, 8, 16, 32 or 64" in observed(rejected),
            "Unsupported T=3 did not fail with the explicit parameter diagnostic")


def shell(args, scratch, report):
    run, vectors = run_sim(scratch, args.golden, "tb_shell", activity=True)
    report["runs"].append(run)
    report["coverage"] = check_shell(run, vectors, True)
    trace = Path(run["simulation"]["workspace"]) / "activity.vcd"
    periods_ps = {b"a": 10_000, b"b": 14_000, b"c": 22_000}
    edges = dict.fromkeys(periods_ps, 0)
    last_rise = {}
    initialized = set()
    with trace.open("rb") as stream:
        require(0 < trace.stat().st_size <= 64 * 1024**2, "Activity VCD outside bound")
        header = stream.read(4096)
        require(b"$enddefinitions $end" in header and b"$scope module SoftShell $end" in header
                and b"$timescale 1 ps $end" in header,
                "Malformed activity VCD")
        stream.seek(0)
        previous_time = -1
        mac_changes = 0
        for line in stream:
            if line.startswith(b"#"):
                time = int(line[1:])
                require(time > previous_time, "Non-increasing activity timestamps")
                previous_time = time
            elif line[:3] in (b"b0 ", b"b1 ") and line[-2:-1] in periods_ps:
                clock = line[-2:-1]
                if clock not in initialized:
                    initialized.add(clock)  # Initial value is not a transition.
                elif line[1] == ord("1"):
                    if clock in last_rise:
                        require(time - last_rise[clock] == periods_ps[clock], "Wrong VCD clock period")
                    last_rise[clock] = time
                    edges[clock] += 1
            elif line.endswith(b" o\n"):
                mac_changes += 1
        require(min(edges.values()) >= 1000 and mac_changes >= 1000,
                "Incomplete three-clock or accumulator switching activity")
    require(not args.activity.exists(), f"Activity output already exists: {args.activity}")
    args.activity.parent.mkdir(parents=True, exist_ok=True)
    with trace.open("rb") as src, args.activity.open("xb") as dst:
        shutil.copyfileobj(src, dst)
    report["activity"] = {
        "path": str(args.activity), "sha256": digest(args.activity), "bytes": args.activity.stat().st_size,
        "kind": "selected RTL signal transitions (not a post-fit netlist or measured board power)",
        "hierarchy": "SoftShell.role.u_billet_f1_top.g_supported.u_mac",
        "workload": "stream_256 on SoftReg, DDR A and PCIe A including programming and stalls",
        "fixture_sha256": run["simulation"]["input_sha256"]["vectors.mem"],
        "clock_rises": dict(zip(("clk_100", "ammA_clk", "pcieA_clk"), edges.values())),
        "accumulator_changes": mac_changes,
    }


def negative(args, scratch, report):
    for top, check in (("tb_behavior", check_behavior), ("tb_shell", check_shell)):
        run, coverage = run_sim(scratch, args.golden, top, full=False)
        report["runs"].append(run)
        check(run, coverage, False)
    for mutant in MUTANTS:
        top = "tb_shell" if mutant == "disconnected_ddr_payload" else "tb_behavior"
        run, _ = run_sim(scratch, args.golden, top, full=False, mutant=mutant)
        report["runs"].append(run)
        lines = [line for line in observed(run).splitlines() if "BILLET_MISMATCH " in line]
        require(failed_at_run(run) and len(lines) == 1 and (top != "tb_shell" or "path=ddr" in lines[0]),
                f"{mutant}: missing observed data mismatch after successful build; {run['runner_stdout']}")
        run["observed_mismatch"] = lines[0]


def board_contract(args, _scratch, report):
    # Verify the same files the native owner stages; this does not contact the platform.
    from vulcan_agent import board_campaign

    reference = json_at(ROOT / REFERENCE)
    config = json_at(ROOT / PLATFORM)
    require(config == reference["platform_config_template"], "Platform template differs from NETSYS17 reference")
    for name in ("prior_campaign", "prior_campaign_result", "prior_image"):
        expected = reference["prior_image_sha256"] if name == "prior_image" else config[f"{name}_sha256"]
        require(digest(ROOT / config[name]) == expected, f"Bound recovery prerequisite changed: {name}")
    collector = reference["collector_entrypoint"]
    require((ROOT / collector["path"]).read_text() == collector["exact_python_source"],
            "Collector entrypoint differs from the native reference")
    native = json_at(ROOT / BOARD)
    require(set(native) == {"expected_magic_hex", "runs", "native_collector", "experiment_plan"}
            and native["expected_magic_hex"] == MAGIC and native["runs"] == 3,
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
    plan = native["experiment_plan"]
    require(set(plan) == {"protocol", "workload_protocol", "vectors"}
            and plan["protocol"] == "reviewed-native-v1" and plan["workload_protocol"] == PROTOCOL,
            "Wrong native experiment protocol")
    cases = list(board_vectors(args.golden))
    specs = plan["vectors"]
    require(len(specs) == len(cases) >= 3 and [s["id"] for s in specs] == [v.id for v in cases],
            "Board vectors missing, duplicated or out of order")
    frozen_cases = json_at(args.golden)["cases"]
    receipt = []
    for spec, vector in zip(specs, cases):
        name = vector.id
        expected_input = (frozen_cases[name]["inputs"] if name in frozen_cases else
                          {"coefficients": list(vector.coefficients), "samples": list(vector.samples)})
        oracle = args.golden.relative_to(ROOT) if name in frozen_cases else Path("tests/billet_workloads.py")
        require(set(spec) == {"id", "input", "expected", "oracle_source", "comparison"}
                and spec["comparison"] == {"format": "bytes"}
                and spec["input"] == binding(f"tests/hil/{name}.json")
                and spec["expected"] == binding(f"tests/hil/{name}.bin")
                and spec["oracle_source"] == binding(oracle), f"Invalid vector pin: {name}")
        require(json_at(ROOT / spec["input"]["path"]) == {"inputs": expected_input}
                and (ROOT / spec["expected"]["path"]).read_bytes() == raw(vector.expected),
                f"Vector input or expected bytes differ from independent oracle: {name}")
        receipt.append({"id": name, "samples": len(vector.samples), "expected": spec["expected"]})
    workload = board_campaign.workload_vectors(ROOT, native, PROTOCOL)
    envelope = board_campaign.workload_payload(native, PROTOCOL, workload)
    require(envelope["schema"] == 1 and envelope["workload_protocol"] == PROTOCOL
            and all(row["vectors"] == workload for row in envelope["runs"]) and len(envelope["runs"]) == 3,
            "Runtime staging envelope differs from the Windows contract")
    report.update({"scope": "Offline board contract and byte consistency only", "hardware_access": False,
                   "vectors": receipt, "board_hil": binding(BOARD), "native_runs": len(envelope["runs"])})


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    subcommands = parser.add_subparsers(dest="check", required=True)
    implementations = {"behavior": behavior, "shell": shell, "negative": negative,
                       "board_contract": board_contract}
    for mode in implementations:
        sub = subcommands.add_parser(mode, allow_abbrev=False)
        sub.add_argument("--golden", type=Path, required=True)
        sub.add_argument("--report", type=Path, required=True)
        if mode == "shell":
            sub.add_argument("--activity", type=Path, required=True)
    args = parser.parse_args(argv)
    args.golden = args.golden.resolve(strict=True)
    args.report = args.report.resolve()
    args.report.parent.mkdir(parents=True, exist_ok=True)
    require(not args.report.exists(), f"Report already exists: {args.report}")
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    scratch = Path(tempfile.mkdtemp(prefix=f"billet-{args.check}-", dir=args.report.parent))
    report = {"schema": "billet-f1-verifier/v1", "check": args.check, "passed": False,
              "golden_sha256": digest(args.golden), "workspace": str(scratch), "runs": [],
              "physical_execution": False, "engineering_acceptance": False}
    try:
        implementations[args.check](args, scratch, report)
        report["passed"] = True
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        report["error"] = str(error)
        print(f"{args.check}: {error}", file=sys.stderr)
    write_json(args.report, report)
    return 0 if report["passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
