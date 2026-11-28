"""Deterministic inputs and independent integer scoring for the fixed-32 board campaign."""

import argparse
from dataclasses import dataclass
import hashlib
import json
import math
from pathlib import Path
import random
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
from billet_oracle import Fir, raw, score, signed
from billet_workloads import board_vectors
from verify import BOARD, PROTOCOL, ROOT, binding, json_at, require


RUNS = 3
TAPS = 32
RETAINED = ("asymmetric", "clipping", "ties", "stream_256")
LONG_STREAMS = {"stream_4096": 4096, "stream_16384": 16384}
RELOADS = ("reload_low_to_high", "reload_high_to_band", "reload_band_to_asymmetric")
IDS = (*RETAINED, "impulse_dc", "single_tone_attenuation", "multi_tone_attenuation", *RELOADS, *LONG_STREAMS)
FIXTURES = "tests/run-0001/hil"
ORACLE = "tests/hil_campaign.py"
FROZEN_FIELDS = {*(f"c{i}" for i in range(3)), *(f"x{i}" for i in range(4))}
PHASE_FIELDS = {"coefficients", "samples"}
INPUT_LIMIT = 2 * 1024**2
TRACE_LIMIT = 1024**2


def codes(values):
    return tuple(value & 65535 for value in values)


def bank(*coefficients):
    return codes(coefficients) + (0,) * (TAPS - len(coefficients))


LOW = bank(*([4096] * 8))
HIGH = bank(21504, *([-3072] * 7))
BAND = bank(4096, 0, -4096, 0, 4096, 0, -4096, 0)
ASYMMETRIC = bank(12345, -5432, 2345, -676, 4112, -321)
# A 8192-code cosine at 1/32 cycle/sample, quantized once to keep stimuli portable.
COSINE = (8192, 8035, 7568, 6811, 5793, 4551, 3135, 1598, 0, -1598, -3135, -4551,
          -5793, -6811, -7568, -8035, -8192, -8035, -7568, -6811, -5793, -4551,
          -3135, -1598, 0, 1598, 3135, 4551, 5793, 6811, 7568, 8035)


@dataclass(frozen=True)
class Phase:
    coefficients: tuple[int, ...]
    samples: tuple[int, ...]

    def wire(self):
        return {"coefficients": list(self.coefficients), "samples": list(self.samples)}


@dataclass(frozen=True)
class Case:
    id: str
    phases: tuple[Phase, ...]
    inputs: dict
    expected: tuple[int, ...]
    observations: dict


def score_phases(phases):
    model = Fir(TAPS)
    result = []
    for phase in phases:
        model.commit(phase.coefficients)
        result.extend(map(model.sample, phase.samples))
    return tuple(result)


def tone(*bins):
    return tuple(sum(COSINE[(k * i) % 32] for k in bins) // len(bins) for i in range(128))


def amplitude(window, k):
    require(len(window) > 0 and len(window) % 32 == 0, "Invalid steady-state window")
    values = tuple(map(signed, window))
    return 2 * abs(complex(
        math.fsum(value * math.cos(math.tau * k * i / 32) for i, value in enumerate(values)),
        math.fsum(value * math.sin(math.tau * k * i / 32) for i, value in enumerate(values)),
    )) / len(values)


def frequency_observation(name, inputs, outputs, pass_bins, stop_bins):
    require(all(-32768 < signed(value) < 32767 for value in (*inputs, *outputs)),
            f"{name}: clipped attenuation stimulus or response")
    multiple = len(inputs) == 128
    pass_window = (32, 128)
    stop_window = pass_window if multiple else (160, 256)
    pass_gains = []
    stop_gains = []
    tones = []
    for bins, (start, end), gains in ((pass_bins, pass_window, pass_gains), (stop_bins, stop_window, stop_gains)):
        for k in bins:
            input_level = amplitude(inputs[start:end], k)
            output_level = amplitude(outputs[start:end], k)
            require(input_level > 1000, f"{name}: missing input tone at {k}/32")
            # Use a conservative one-code amplitude floor for a quantized null.
            gains.append(max(output_level, 1.0) / input_level if gains is stop_gains else output_level / input_level)
            tones.append({"bin_per_32_samples": k, "window": [start, end],
                          "input_amplitude_q15": input_level, "output_amplitude_q15": output_level})
    require(min(pass_gains) >= 0.5, f"{name}: passband response missing")
    attenuation = 20 * math.log10(min(pass_gains) / max(stop_gains))
    require(attenuation >= 12, f"{name}: stop-to-pass attenuation below 12 dB")
    return {"minimum_stop_to_pass_attenuation_db": attenuation, "tones": tones}


def stream(count, seed):
    rng = random.Random(seed)
    coefficients = bank(*(rng.randrange(-3800, 3801) for _ in range(TAPS)))
    samples = []
    for i in range(count):
        # Alternate full-range noise with sparse steps and rails, without resetting history.
        if (i // 257) % 4 == 2:
            x = (0, 32767, -32768, 4096)[(i // 17) % 4]
        else:
            x = rng.randrange(-32768, 32768)
        samples.append(x)
    return Phase(coefficients, codes(samples))


def cases(golden):
    result = []
    frozen_inputs = json_at(golden)["cases"]
    for vector in board_vectors(golden):
        phase = Phase(vector.coefficients, vector.samples)
        inputs = frozen_inputs[vector.id]["inputs"] if vector.id in frozen_inputs else phase.wire()
        result.append(Case(vector.id, (phase,), inputs, vector.expected, {}))

    def add(name, *phases, observations=None):
        phases = tuple(phases)
        expected = score_phases(phases)
        inputs = phases[0].wire() if len(phases) == 1 else {"phases": [p.wire() for p in phases]}
        result.append(Case(name, phases, inputs, expected, observations(expected) if observations else {}))

    impulse_bank = bank(*(1792 - 73 * i for i in range(TAPS)))
    impulse_dc = codes((-32768, *((0,) * 63), *((8192,) * 64)))

    def impulse_observation(outputs):
        dc = sum(map(signed, impulse_bank)) // 4
        require(outputs[:32] == codes(-signed(c) for c in impulse_bank)
                and outputs[32:64] == (0,) * 32
                and outputs[95:] == (dc,) * 33 and dc != 0,
                "Impulse/step stimulus does not produce the directed response")
        return {"impulse_sample": 0, "dc_step_sample": 64, "steady_dc_q15": dc}

    add("impulse_dc", Phase(impulse_bank, impulse_dc), observations=impulse_observation)
    single = codes(tone(1) + tone(8))
    multi = codes(tone(1, 2, 8, 12))
    add("single_tone_attenuation", Phase(LOW, single),
        observations=lambda outputs: frequency_observation("single", single, outputs, (1,), (8,)))
    add("multi_tone_attenuation", Phase(LOW, multi),
        observations=lambda outputs: frequency_observation("multi", multi, outputs, (1, 2), (8, 12)))

    for index, (name, old, new) in enumerate(zip(RELOADS, (LOW, HIGH, BAND), (HIGH, BAND, ASYMMETRIC))):
        before = codes(((7919 * i + 2573 * index) % 26003) - 13001 for i in range(41 + index))
        after = codes((0, *(12000 - 613 * i for i in range(34 + index))))

        def distinguish(expected):
            first = expected[len(before)]
            without_reload = score(old, before + after)[len(before)]
            without_history = score(new, after)[0]
            require(first not in (without_reload, without_history),
                    f"{name}: first post-commit code does not distinguish both reload faults")
            return {"first_post_commit_u16": first, "unchanged_bank_u16": without_reload,
                    "cleared_history_u16": without_history}

        add(name, Phase(old, before), Phase(new, after), observations=distinguish)

    for (name, count), seed in zip(LONG_STREAMS.items(), (87031, 190667)):
        add(name, stream(count, seed))
    require(tuple(case.id for case in result) == IDS, "Independent campaign case order differs")
    return tuple(result)


def decode_inputs(name, inputs):
    require(type(inputs) is dict, f"{name}: inputs must be an object")

    def array(values, label, minimum, maximum):
        require(type(values) is list and minimum <= len(values) <= maximum,
                f"{name}: invalid {label} count")
        require(all(type(v) is int and 0 <= v <= 65535 for v in values),
                f"{name}: {label} must be unsigned 16-bit integers")
        return tuple(values)

    def phase(value, minimum, maximum):
        require(type(value) is dict and set(value) == PHASE_FIELDS, f"{name}: invalid phase fields")
        return Phase(array(value["coefficients"], "coefficient", TAPS, TAPS),
                     array(value["samples"], "sample", minimum, maximum))

    if name in RETAINED[:3]:
        require(set(inputs) == FROZEN_FIELDS, f"{name}: invalid frozen input fields")
        coefficients = array([inputs[f"c{i}"] for i in range(3)], "coefficient", 3, 3)
        return (Phase(bank(*coefficients), array([inputs[f"x{i}"] for i in range(4)], "sample", 4, 4)),)
    if name in RELOADS:
        require(set(inputs) == {"phases"} and type(inputs["phases"]) is list and len(inputs["phases"]) == 2,
                f"{name}: reload requires exactly two ordered phases")
        return tuple(phase(value, 1, 256) for value in inputs["phases"])
    if name in LONG_STREAMS:
        return (phase(inputs, LONG_STREAMS[name], LONG_STREAMS[name]),)
    require(name in IDS, f"Unknown vector {name}")
    return (phase(inputs, 1, 256),)


def decode_payload(envelope, expected_cases):
    require(type(envelope) is dict and set(envelope) == {"schema", "workload_protocol", "runs"}
            and type(envelope["schema"]) is int and envelope["schema"] == 1
            and envelope["workload_protocol"] == PROTOCOL, "Invalid staged envelope")
    runs = envelope["runs"]
    require(type(runs) is list and len(runs) == RUNS, "Invalid staged run count")
    rows = []
    for index, run in enumerate(runs, 1):
        require(type(run) is dict and set(run) == {"vectors"}
                and type(run["vectors"]) is list and len(run["vectors"]) == len(expected_cases),
                f"Run {index}: invalid vector count")
        for row, case in zip(run["vectors"], expected_cases):
            require(type(row) is dict and set(row) == {"id", "inputs"} and row["id"] == case.id,
                    f"Run {index}: expected vector {case.id} in this position")
            phases = decode_inputs(case.id, row["inputs"])
            require(phases == case.phases and row["inputs"] == case.inputs,
                    f"Run {index}, {case.id}: decoded payload or phase order differs from independent fixture")
            rows.append({"run": index, "id": case.id, "phase_samples": [len(p.samples) for p in phases],
                         "expected_bytes": 2 * len(case.expected),
                         "expected_sha256": hashlib.sha256(raw(case.expected)).hexdigest()})
    return rows


def stage_payload(native, path):
    from vulcan_agent import board_campaign

    vectors = board_campaign.workload_vectors(ROOT, native, PROTOCOL)
    board_campaign.atomic_json(path, board_campaign.workload_payload(native, PROTOCOL, vectors))
    blob = path.read_bytes()
    require(0 < len(blob) <= INPUT_LIMIT, "Staged workload exceeds the Windows input budget")
    return blob


def fixture_bindings(case, golden):
    folder = "tests/hil" if case.id in RETAINED else FIXTURES
    reference = golden.relative_to(ROOT) if case.id in RETAINED[:3] else (
        "tests/billet_workloads.py" if case.id in RETAINED else ORACLE)
    return {"id": case.id, "input": binding(f"{folder}/{case.id}.json"),
            "expected": binding(f"{folder}/{case.id}.bin"),
            "oracle_source": binding(reference), "comparison": {"format": "bytes"}}


def write_new_fixtures(golden, directory):
    new = cases(golden)[len(RETAINED):]
    directory.mkdir(parents=True, exist_ok=True)
    for case in new:
        with (directory / f"{case.id}.json").open("x", encoding="ascii", newline="\n") as out:
            json.dump({"inputs": case.inputs}, out, separators=(",", ":"), sort_keys=True)
            out.write("\n")
        with (directory / f"{case.id}.bin").open("xb") as out:
            out.write(raw(case.expected))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--golden", type=Path, required=True)
    parser.add_argument("--write-fixtures", type=Path, required=True)
    args = parser.parse_args()
    write_new_fixtures(args.golden, args.write_fixtures)
