"""Independent scalar reference for the BILLET-R1 wire format."""

import random
import struct
from dataclasses import dataclass

RESULT_WORDS = ("header0", "header1", *(f"r{i}_{field}" for i in range(8)
                                       for field in ("key", "score")))
RESULT_BYTES = 144


@dataclass(frozen=True)
class Document:
    signature: int
    id: int
    metadata: int
    scale: int


@dataclass(frozen=True)
class Query:
    dimensions: int
    signature: int
    int4: int
    scale: int
    mask: int
    documents: tuple[Document, ...]


def frozen_query(inputs):
    d = 512 if inputs["mode512"] else 256
    documents = []
    for i in range(inputs["n"]):
        if inputs["pattern"] == 0:
            sig, meta, scale = 0xA55A, 1, 4096
        elif inputs["pattern"] == 1:
            sig = ((i + 1) * 0x9E37 & 0xFFFF) | ((i % 2) << (d - 1))
            meta, scale = 1 << (i % 4), (4096, 65535, 0, 2048)[i % 4]
        else:
            raise ValueError(f"Unknown frozen signature pattern: {inputs['pattern']}")
        documents.append(Document(sig, inputs["first_id"] + inputs["n"] - 1 - i, meta, scale))
    return Query(d, inputs["q_sig_lo"] | (inputs["q_sig_tail"] << (d - 1)),
                 inputs["q_int4_lo"] | (inputs["q_int4_tail"] << (4 * (d - 1))),
                 inputs["q_scale"], inputs["mask"], tuple(documents))


def expected_result(query):
    weights = []
    for i in range(query.dimensions):
        nibble = (query.int4 >> (4 * i)) & 15
        weights.append(nibble - 16 if nibble >= 8 else nibble)
    active = (1 << query.dimensions) - 1
    rows = []
    for ordinal, doc in enumerate(query.documents):
        if query.mask and not (query.mask & doc.metadata):
            continue
        dot = sum(weight if (doc.signature >> i) & 1 else -weight
                  for i, weight in enumerate(weights))
        score = dot * query.scale * doc.scale
        distance = ((query.signature ^ doc.signature) & active).bit_count()
        rows.append((-score, doc.id, ordinal, distance))
    rows.sort()
    kept = rows[:8]
    header = struct.pack("<IIII", len(kept), len(query.documents), len(rows), 0)
    return (header + b"".join(struct.pack("<IHHq", doc_id, distance, 0, -neg_score)
                               for neg_score, doc_id, _, distance in kept)).ljust(RESULT_BYTES, b"\0")


def ddr_planes(query):
    signatures = b"".join(doc.signature.to_bytes(query.dimensions // 8, "little")
                          for doc in query.documents)
    descriptors = b"".join(struct.pack("<IIH6x", doc.id, doc.metadata, doc.scale)
                           for doc in query.documents)
    # Padding is deliberately nonzero; the last partial beat must not qualify a phantom row.
    return tuple(data + b"\xA5" * (-len(data) % 64) for data in (signatures, descriptors))


def replacement_query(dimensions, count):
    # All positive scores tie, but decreasing unsigned IDs force adjacent replacements.
    # The final two records share an ID and score but have different Hamming distances.
    documents = tuple(Document((i << 8) | 1, 0x80000000 + count - 1 - min(i, count - 2),
                               1 << (i % 4), 65535)
                      for i in range(count))
    return Query(dimensions, (1 << 8) | (1 << (dimensions - 1)), 7, 65535, 0, documents)


def extrema_query(dimensions):
    ones = (1 << dimensions) - 1
    weights = int.from_bytes(b"\x88" * (dimensions // 2), "little")
    signature = ones
    if dimensions == 256:
        weights |= ((1 << 1024) - 1) << 1024
        signature |= ones << 256
    return Query(dimensions, signature, weights, 65535, 0b1010, (
        Document(ones, 3, 0b1000, 65535),
        Document(0, 4, 0b0010, 65535),
        Document(ones, 2, 0b1010, 0),
        Document(0, 1, 0b0001, 65535),
        Document(ones >> 1, 5, 0b0010, 65535),
    ))


def mixed_query(dimensions, count):
    rng = random.Random(0xB111E7 + dimensions * 256 + count)
    signature = rng.getrandbits(512)
    weights = rng.getrandbits(2048)
    documents = tuple(Document(rng.getrandbits(dimensions), rng.getrandbits(32),
                               1 << (i % 5), (0, 1, 4096, 32768, 65535)[(i // 5) % 5])
                      for i in range(count))
    return Query(dimensions, signature, weights, 0xA7B3, 0b1010, documents)
