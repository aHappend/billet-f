"""Deterministic stimulus shared by verification and matched baselines."""

from dataclasses import dataclass
from math import cos, isqrt, pi
import random
import struct

from billet_oracle import Fir, TAPS, frozen, raw, score, signed


SEEDS = (17, 89, 203)
TAILS = (1, 15, 16, 17, 31, 32, 33)
STREAM_SEED = 341781


@dataclass(frozen=True)
class Vector:
    id: str
    coefficients: tuple[int, ...]
    samples: tuple[int, ...]
    expected: tuple[int, ...]


def stream(name, taps, count, seed):
    rng = random.Random(seed)
    coefficients = tuple(rng.randrange(65536) for _ in range(taps))
    samples = tuple(rng.randrange(65536) for _ in range(count))
    return Vector(name, coefficients, samples, score(coefficients, samples))


def board_vectors(golden):
    yield from (Vector(*row) for row in frozen(golden))
    yield stream("stream_256", 32, 256, STREAM_SEED)


def matched_vectors(golden):
    yield from (Vector(*row) for row in frozen(golden))
    for taps in TAPS:
        for size in (*TAILS, 256, 4096, 65536):
            yield stream(f"t{taps}_n{size}", taps, size, STREAM_SEED + 257 * taps + size)


def write_matched(vectors, fixture, expected):
    """CPU/CUDA wire format: magic, u32 count, then {u32 taps, u32 count, Q15 bank, Q15 samples}."""
    with fixture.open("xb") as inputs, expected.open("xb") as oracle:
        inputs.write(struct.pack("<8sI", b"BILLET1\0", len(vectors)))
        for case in vectors:
            inputs.write(struct.pack("<II", len(case.coefficients), len(case.samples)))
            inputs.write(raw(case.coefficients))
            inputs.write(raw(case.samples))
            oracle.write(raw(case.expected))


def shell_vectors(golden):
    yield from board_vectors(golden)
    for count in TAILS:
        yield stream(f"tail_{count}", 32, count, STREAM_SEED + count)


def behavior_rows(taps, golden, full):
    """Return bench operations and per-cell sample/coverage counts."""
    rows = []
    model = Fir(taps)
    staging = [0] * taps
    samples = 0
    cells = []

    def add(op, a=0, b=0, c=0):
        rows.append((op, a, b, c))

    def reset():
        nonlocal model
        add("R")
        model = Fir(taps)

    def stage(coefficients):
        for i in reversed(range(taps)):
            staging[i] = coefficients[i]
            add("W", i, staging[i])

    def commit():
        add("C")
        model.commit(staging)

    def sample(x, stall=0, expected=None):
        nonlocal samples
        result = model.sample(x)
        if expected is not None and expected != result:
            raise ValueError("Directed stimulus disagrees with the independent FIR")
        add("S", x, result if expected is None else expected, stall)
        samples += 1

    # Incomplete and duplicate writes, an uncommitted bank, and a commit with live history.
    reset()
    add("I")
    stage((8192,) * taps)
    add("W", 0, 16384)
    staging[0] = 16384
    sample(30000, 3, 0)
    add("P")
    commit()
    sample(3, 2)
    sample(65533)
    stage((32768,) * taps)
    sample(32768, 4)
    add("P")
    commit()
    sample(32768, 1)
    add("A", 32767)
    model = Fir(taps)
    sample(32767, 2, 0)
    reset()  # Discard a stalled pending value, independently of the in-flight reset above.
    stage((0, 32767, *([0] * (taps - 2))) if taps > 1 else (32767,))
    commit()
    sample(0, expected=0)

    if taps == 32:
        for _, coefficients, xs, ys in frozen(golden):
            reset()
            stage(coefficients)
            commit()
            for x, y in zip(xs, ys):
                sample(x, 0, y)

    if full:
        # Impulse response with distinguishable delays, then a quantized cosine and
        # an exact periodic steady-state convolution independent of streaming state.
        reset()
        coefficients = tuple((1103 - 151 * i) & 65535 for i in range(taps))
        stage(coefficients)
        commit()
        for i in range(2 * taps + 1):
            sample(32768 if i == 0 else 0,
                   expected=(-signed(coefficients[i])) & 65535 if i < taps else 0)
        for harmonic in (1, 5):
            wave = tuple(round(4096 * cos(2 * pi * harmonic * i / 32)) & 65535 for i in range(32))
            reset()
            stage(coefficients)
            commit()
            steady = tuple(score(coefficients, (wave * 4)[i + 1:i + taps + 1])[-1]
                           for i in range(32))
            start = taps % 32
            for i in range(taps + 64):
                expected = steady[(i - start) % 32] if i >= taps else None
                sample(wave[i % 32], expected=expected)
            power = sum(signed(v) ** 2 for v in steady)
            if power == 0:
                raise ValueError(f"Degenerate frequency stimulus for T={taps}, harmonic={harmonic}")
            add("F", harmonic, isqrt(power // 32))
        for seed in SEEDS:
            rng = random.Random(seed)
            reset()
            stage(tuple(rng.randrange(65536) for _ in range(taps)))
            commit()
            add("B")
            # Seeded full-range samples plus deterministic rail/tie stress.
            for i in range(4096):
                if i and i % 1024 == 0:
                    stage(tuple(rng.randrange(65536) for _ in range(taps)))
                    add("P")
                    commit()
                x = rng.randrange(65536) if i % 4 != 0 else (0, 1, 32767, 32768, 65535)[(i // 4) % 5]
                sample(x, rng.randrange(1, 5) if i % 11 == 0 else 0)
            add("K", seed, 4096, 3072)
            cells.append({"seed": seed, "samples": 4096, "random_samples": 3072})
    return rows, {"taps": taps, "samples": samples, "cells": cells}
