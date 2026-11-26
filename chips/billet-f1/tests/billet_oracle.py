"""Independent integer reference for the public Billet-F1 sample contract."""

import json
import struct
from pathlib import Path


TAPS = (1, 8, 16, 32, 64)


def signed(code):
    if type(code) is not int or not 0 <= code <= 65535:
        raise ValueError(f"Not an unsigned 16-bit code: {code!r}")
    return code if code < 32768 else code - 65536


class Fir:
    def __init__(self, taps):
        if taps not in TAPS:
            raise ValueError(f"Unsupported tap count: {taps}")
        self.history = [0] * taps
        self.coefficients = [0] * taps

    def commit(self, coefficients):
        if len(coefficients) != len(self.history):
            raise ValueError("Commit must provide a complete coefficient bank")
        self.coefficients = list(map(signed, coefficients))

    def sample(self, code):
        self.history = [signed(code), *self.history[:-1]]
        total = sum(x * c for x, c in zip(self.history, self.coefficients))
        integer, fraction = divmod(abs(total), 32768)
        integer += fraction > 16384 or (fraction == 16384 and integer % 2 == 1)
        integer = -integer if total < 0 else integer
        return min(32767, max(-32768, integer)) & 65535


def score(coefficients, samples):
    model = Fir(len(coefficients))
    model.commit(coefficients)
    return tuple(map(model.sample, samples))


def raw(codes):
    codes = tuple(codes)
    return struct.pack(f"<{len(codes)}H", *codes)


def frozen(path):
    document = json.loads(Path(path).read_text())
    if document["schema"] != "vulcan-black-box-vectors/v1":
        raise ValueError("Unrecognized frozen oracle schema")
    cases = document["cases"]
    if not cases:
        raise ValueError("Frozen oracle has no cases")
    for name, row in cases.items():
        if set(row["inputs"]) != {*(f"c{i}" for i in range(3)), *(f"x{i}" for i in range(4))}:
            raise ValueError(f"{name}: unexpected frozen inputs")
        if set(row["expected"]) != {f"y{i}" for i in range(4)}:
            raise ValueError(f"{name}: unexpected frozen outputs")
        coefficients = tuple(row["inputs"][f"c{i}"] for i in range(3)) + (0,) * 29
        samples = tuple(row["inputs"][f"x{i}"] for i in range(4))
        expected = tuple(row["expected"][f"y{i}"] for i in range(4))
        if score(coefficients, samples) != expected:
            raise ValueError(f"{name}: independent scorer disagrees with the immutable oracle")
        yield name, coefficients, samples, expected
