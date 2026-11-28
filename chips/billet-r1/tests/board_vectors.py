#!/usr/bin/env python3
"""Publish and audit the independent BILLET-R1 physical retrieval fixtures."""

import argparse
import base64
from collections import Counter
from dataclasses import dataclass, replace
import hashlib
import json
from pathlib import Path
import random
import struct
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
from reference import Document, Query, RESULT_BYTES, ddr_planes, expected_result
from verify import compare, load_anchors

MAGIC = "0x42494c4c45545231"
PROTOCOL = "softreg-readback/v1"
RUNS = 3
API = Path("platform-inputs/netsys17/host-board-reference.json")
API_SHA = "b75bcce124d1345d4611d2b7e258a1ecb6abc9a1836ff324fb5fd7da04d95333"
CONFIG = Path("tests/platform_config.json")
MANIFEST = Path("fpga/board_hil.json")
COLLECTOR = Path("tests/collector.py")
BUSINESS = Path("tests/business-test.ps1")
COMPANION = Path("tests/Workload.cs")
ORACLE_SCHEMA = "vulcan-black-box-vectors/v1"
PLANE_NAMES = ("signature", "descriptor")
MATRIX = {
    f"r{dim}_{kind}_{n}": (dim, n, kind)
    for dim, cases in (
        (256, (("dense", 2049), ("ties", 3073), ("selective", 4095), ("no_match", 4096),
               ("any_of", 4097), ("reload", 8193))),
        (512, (("dense", 2048), ("ties", 3072), ("extrema", 4095), ("any_of", 4097),
               ("selective", 6145), ("reload", 8193))))
    for kind, n in cases
}
PARENT = {
    "project": "billet_f1_v3_0",
    "input_binding_sha256": "d25784452bcfeefe97940254bcdbace4d3a266a2366b1ccfa009b4e1e6494c19",
    "manifest_sha256": "81d023564ef723c0a9bb66bf0942c77c66d0b00db8645a14cd3bfaea1b8b821a",
    "input_shapes": {"c0,c1,c2,x0,x1,x2,x3": 3, "coefficients,samples": 6, "phases": 3},
    "operation": "FIR coefficient filtering and reload of 16-bit sample streams",
}


@dataclass(frozen=True)
class Fixture:
    id: str
    inputs: dict
    planes: tuple[bytes, bytes]
    queries: tuple[Query, ...]
    patches: tuple[tuple[tuple[int, int, bytes], ...], ...]
    expected: bytes
    audit: dict


def require(condition, message):
    if not condition:
        raise ValueError(message)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def json_bytes(value):
    return (json.dumps(value, separators=(",", ":"), ensure_ascii=True) + "\n").encode("ascii")


def read_json(raw):
    def unique(pairs):
        result = dict(pairs)
        require(len(result) == len(pairs), "Duplicate JSON object key")
        return result
    return json.loads(raw, object_pairs_hook=unique)


def publish(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("xb") as file:
        file.write(data)


def encode(data):
    return base64.b64encode(data).decode("ascii")


def decode(value, size=None):
    require(isinstance(value, str), "Base64 field is not a string")
    data = base64.b64decode(value, validate=True)
    require(encode(data) == value and (size is None or len(data) == size),
            "Noncanonical or incorrectly sized Base64 field")
    return data


def unsigned(value, limit, field):
    require(type(value) is int and 0 <= value < limit, f"Invalid {field}: {value!r}")
    return value


def binding(root, path):
    path = root / path
    require(path.is_file() and not path.is_symlink() and path.resolve().is_relative_to(root),
            f"Missing or invalid source: {path}")
    return {"path": path.relative_to(root).as_posix(), "sha256": digest(path.read_bytes())}


def verify_parent(root):
    raw = (root / MANIFEST).read_bytes()
    require(digest(raw) == PARENT["manifest_sha256"], "Billet-F1 manifest pin differs")
    inputs = Counter()
    for row in read_json(raw)["experiment_plan"]["vectors"]:
        origin = row["input"]
        require(binding(root, origin["path"]) == origin, f"Billet-F1 input pin differs: {row['id']}")
        values = read_json((root / origin["path"]).read_bytes())["inputs"]
        inputs[",".join(sorted(values))] += 1
    require(inputs == PARENT["input_shapes"], "Billet-F1 semantic inventory differs")


def make_queries(dim, n, kind, seed):
    rng = random.Random(0xB111E700 + seed)
    q_sig, weights = rng.getrandbits(dim), rng.getrandbits(dim * 4)
    scale, mask = 0xA7B3, 0
    docs = [Document(rng.getrandbits(dim), (n-i)*0x10001, 1 << (i % 5),
                     (0, 1, 4096, 32768, 65535)[(i // 5) % 5]) for i in range(n)]
    if kind == "ties":
        q_sig, weights, scale = 0, 7, 65535
        docs = [Document(doc.signature | 1, 0x90000000 + n-i, doc.metadata, 65535)
                for i, doc in enumerate(docs)]
        docs[-9] = Document((1 << dim) - 1, 0x80000007, 1, 65535)
        docs[-8] = Document(1, 0x80000007, 1, 65535)
        for i in range(6):
            docs[n-7+i] = replace(docs[n-7+i], id=0x80000006-i)
        docs[-1] = replace(docs[-1], id=0x7FFFFFFF)
    elif kind in {"selective", "any_of", "no_match"}:
        weights, scale = 7, 65535
        mask = 0x80000004 if kind == "any_of" else 0x80000000
        few = {3, n//4, n//2, n-64, n-1}
        for i, doc in enumerate(docs):
            meta = ((0, 4, 0x80000000, 0x80000004)[i % 4] if kind == "any_of"
                    else (mask if kind == "selective" and i in few else 1))
            docs[i] = Document(doc.signature & ~1 | int(not (meta & mask)), doc.id, meta, 65535)
    elif kind == "extrema":
        ones = (1 << dim) - 1
        q_sig, weights = ones, int.from_bytes(b"\x88" * (dim//2), "little")
        scale, mask = 65535, 0x81
        docs[-6:] = [Document(sig, docs[n-6+i].id, meta, doc_scale)
                     for i, (sig, meta, doc_scale) in enumerate((
                         (0, 1, 65535), (ones, 128, 65535), (ones, 129, 0),
                         (0, 128, 1), (ones ^ (1 << (dim-1)), 1, 65535), (0, 129, 4096)))]
        for i in range(n-6):
            docs[i] = replace(docs[i], metadata=2)
    first = Query(dim, q_sig, weights, scale, mask, tuple(docs))
    if kind != "reload":
        return (first,)
    new_mask = 0x80000000
    for i in range(n-12, n):
        doc = docs[i]
        docs[i] = Document(doc.signature ^ ((1 << dim) - 1), 0xC0000000 + i, new_mask, 65535)
    second = Query(dim, q_sig ^ ((1 << dim) - 1), weights ^ 0xFF, 0xF123, new_mask, tuple(docs))
    return first, second


def reloads(before, after):
    patches = []
    for plane, old, new in zip(PLANE_NAMES, before, after, strict=True):
        for offset in range(0, len(new), 64):
            if old[offset:offset+64] != new[offset:offset+64]:
                patches.append({"plane": plane, "offset": offset, "data_b64": encode(new[offset:offset+64])})
    return patches


def make_inputs(queries, index):
    first = queries[0]
    planes = ddr_planes(first)
    prior = planes
    steps = []
    for query in queries:
        current = ddr_planes(query)
        steps.append({"query_signature_b64": encode(query.signature.to_bytes(64, "little")),
                      "query_int4_b64": encode(query.int4.to_bytes(256, "little")),
                      "query_scale": query.scale, "mask": query.mask, "reload": reloads(prior, current)})
        prior = current
    base = 0x200000 * (index+1)
    return {"dimensions": first.dimensions, "rows": len(first.documents),
            "signature_base": base, "descriptor_base": base + 0x100000,
            "signature_b64": encode(planes[0]), "descriptor_b64": encode(planes[1]), "steps": steps}


def parse_fixture(name, inputs, expected):
    dim, n, kind = MATRIX[name]
    require(isinstance(inputs, dict) and set(inputs) ==
            {"dimensions", "rows", "signature_base", "descriptor_base", "signature_b64", "descriptor_b64", "steps"},
            f"{name}: wrong input fields")
    require(type(inputs["dimensions"]) is int and type(inputs["rows"]) is int
            and (inputs["dimensions"], inputs["rows"]) == (dim, n), f"{name}: wrong physical scale or mode")
    step_count = 2 if kind == "reload" else 1
    require(isinstance(inputs["steps"], list) and len(inputs["steps"]) == step_count
            and len(expected) == RESULT_BYTES * step_count, f"{name}: wrong scan or readback count")
    sig_width = dim // 8
    used = (n * sig_width, n * 16)
    sizes = tuple((length+63)//64*64 for length in used)
    originals = tuple(decode(inputs[f"{plane}_b64"], size) for plane, size in zip(PLANE_NAMES, sizes, strict=True))
    bases = [unsigned(inputs[f"{plane}_base"], 0x76000000, f"{name} {plane} base") for plane in PLANE_NAMES]
    ranges = [(base, base+size) for base, size in zip(bases, sizes, strict=True)]
    require(all(base and base % 64 == 0 and end <= 0x76000000 for base, end in ranges)
            and ranges[0][1] <= ranges[1][0], f"{name}: aliased, unaligned or out-of-range DDR planes")

    planes = [bytearray(content) for content in originals]
    queries, all_patches, step_audits = [], [], []
    for index, step in enumerate(inputs["steps"]):
        label = f"{name} step {index+1}"
        require(isinstance(step, dict) and set(step) ==
                {"query_signature_b64", "query_int4_b64", "query_scale", "mask", "reload"},
                f"{label}: wrong query fields")
        require(isinstance(step["reload"], list) and bool(step["reload"]) == bool(index),
                f"{label}: wrong reload ordering")
        patches = []
        prior_plane, prior_end = -1, 0
        for patch in step["reload"]:
            require(isinstance(patch, dict) and set(patch) == {"plane", "offset", "data_b64"},
                    f"{label}: malformed patch")
            plane = PLANE_NAMES.index(patch["plane"])
            offset = unsigned(patch["offset"], sizes[plane], f"{label} patch offset")
            data = decode(patch["data_b64"], 64)
            require(offset % 64 == 0 and (plane > prior_plane or (plane == prior_plane and offset >= prior_end))
                    and planes[plane][offset:offset+64] != data, f"{label}: unordered or ineffective reload")
            planes[plane][offset:offset+64] = data
            prior_plane, prior_end = plane, offset+64
            patches.append((plane, offset, data))
        require(not index or {plane for plane, _, _ in patches} == {0, 1},
                f"{label}: reload must actually update both planes")
        for content, length in zip(planes, used, strict=True):
            require(content[length:] == b"\xA5" * (-length % 64), f"{label}: missing adversarial tail padding")
        docs = []
        for i in range(n):
            id_, meta, scale = struct.unpack_from("<IIH", planes[1], i*16)
            require(planes[1][i*16+10:i*16+16] == b"\0"*6, f"{label}: reserved descriptor bits at row {i}")
            docs.append(Document(int.from_bytes(planes[0][i*sig_width:(i+1)*sig_width], "little"), id_, meta, scale))
        query = Query(dim, int.from_bytes(decode(step["query_signature_b64"], 64), "little"),
                      int.from_bytes(decode(step["query_int4_b64"], 256), "little"),
                      unsigned(step["query_scale"], 2**16, f"{label} scale"),
                      unsigned(step["mask"], 2**32, f"{label} mask"), tuple(docs))
        require(any((query.signature ^ doc.signature) >> (dim-8) for doc in docs),
                f"{label}: high signature bits not exercised")
        own = expected_result(query)
        compare(label, own, expected[index*RESULT_BYTES:(index+1)*RESULT_BYTES])
        step_audits.append({"scan_index": index, "query_sha256": digest(json_bytes({k: v for k, v in step.items()
                                                                                    if k != "reload"})),
                            "plane_sha256": dict(zip(PLANE_NAMES, map(digest, planes), strict=True)),
                            "reloaded_beats": len(patches), "result_sha256": digest(own),
                            "eligible": struct.unpack_from("<I", own, 8)[0]})
        queries.append(query)
        all_patches.append(tuple(patches))

    audit_coverage(name, kind, queries, expected)
    return Fixture(name, inputs, originals, tuple(queries), tuple(all_patches), expected,
                   {"dimensions": dim, "corpus_rows": n, "placement": ranges, "profile": kind,
                    "decoded_plane_bytes": dict(zip(PLANE_NAMES, sizes, strict=True)),
                    "decoded_initial_bytes": sum(sizes), "expected_bytes": len(expected), "steps": step_audits,
                    "novelty": f"{dim}-dim RaBitQ signed score and binary Hamming; ordered masked Top-K readback"})


def audit_coverage(name, kind, queries, expected):
    q = queries[0]
    kept, scanned, eligible, _ = struct.unpack_from("<4I", expected)
    rows = [struct.unpack_from("<IHHq", expected, 16+16*i) for i in range(kept)]
    if kind == "dense":
        require(q.mask == 0 and eligible == scanned and kept == 8, f"{name}: missing dense full-corpus coverage")
    elif kind == "ties":
        cutoff_id, first_distance, _, _ = rows[-1]
        dupes = [doc for doc in q.documents if doc.id == cutoff_id]
        distinct = {row[0] for row in rows}
        require(kept == 8 and eligible == scanned and len(distinct) == 8 and len(dupes) == 2
                and len({row[3] for row in rows}) == 1 and min(distinct) < 2**31 <= max(distinct)
                and any(doc.id != cutoff_id and doc.id > cutoff_id for doc in q.documents[:scanned//2]),
                f"{name}: missing late unsigned equal-score cutoff")
        tied = expected_result(replace(q, documents=tuple(dupes)))
        first, second = (struct.unpack_from("<IHHq", tied, offset) for offset in (16, 32))
        require(first[1] == first_distance > second[1] and first[3] == second[3],
                f"{name}: duplicate-ordinal cutoff or independent Hamming not observable")
    elif kind == "no_match":
        require(q.mask != 0 and eligible == kept == 0, f"{name}: missing no-match coverage")
    elif kind in {"selective", "any_of"}:
        require(0 < eligible < scanned and kept == min(8, eligible)
                and struct.unpack_from("<q", expected_result(replace(q, mask=0)), 24)[0] > rows[0][3],
                f"{name}: rejected high scorers not observable")
        if kind == "selective":
            require(kept < 8, f"{name}: missing partial zero-filled result")
        else:
            metadata = {doc.id: doc.metadata & q.mask for doc in q.documents}
            require({metadata[row[0]] for row in rows} == {4, 0x80000000, 0x80000004},
                    f"{name}: missing distinct and joint any-of mask hits in Top-K")
    elif kind == "extrema":
        bound = 8 * q.dimensions * 65535**2
        require({-bound, 0, bound}.issubset({row[3] for row in rows})
                and {0, q.dimensions}.issubset({row[1] for row in rows}),
                f"{name}: positive, negative, zero scale or full Hamming extrema absent")
    elif kind == "reload":
        second = queries[1]
        new = expected[RESULT_BYTES:]
        require(q.mask != second.mask and q.int4 != second.int4
                and new != expected[:RESULT_BYTES]
                and new != expected_result(replace(second, documents=q.documents)),
                f"{name}: stale corpus or stale output is not distinguishable")


def load_suite(oracle_path):
    raw = oracle_path.read_bytes()
    oracle = read_json(raw)
    require(isinstance(oracle, dict) and set(oracle) == {"schema", "parent", "cases"}
            and oracle["schema"] == ORACLE_SCHEMA and oracle["parent"] == PARENT
            and tuple(oracle["cases"]) == tuple(MATRIX), "Wrong corpus oracle, parent or vector matrix")
    directory = oracle_path.parent
    filenames = {"oracle.json", *(f"{name}-{suffix}" for name in MATRIX
                                  for suffix in ("input.json", "expected.bin"))}
    require({path.name for path in directory.iterdir()} == filenames
            and all(path.is_file() and not path.is_symlink() for path in directory.iterdir()),
            "Physical fixture directory contains missing, extra or nonregular files")
    fixtures, occupied = [], []
    for name in MATRIX:
        row = oracle["cases"][name]
        require(isinstance(row, dict) and set(row) == {"inputs", "output_hex"}, f"{name}: wrong oracle row")
        actual = read_json((directory / f"{name}-input.json").read_bytes())
        require(isinstance(actual, dict) and set(actual) == {"inputs"}
                and json.dumps(actual["inputs"], sort_keys=True) == json.dumps(row["inputs"], sort_keys=True),
                f"{name}: staged input object differs from frozen oracle")
        expected = (directory / f"{name}-expected.bin").read_bytes()
        require(row["output_hex"] == expected.hex(), f"{name}: expected file differs from frozen oracle")
        fixture = parse_fixture(name, actual["inputs"], expected)
        for begin, end in fixture.audit["placement"]:
            require(not any(begin < other_end and other < end for other, other_end in occupied),
                    f"{name}: physical fixture bases overlap across vectors")
            occupied.append((begin, end))
        fixtures.append(fixture)
    return digest(raw), fixtures


def read_reference(root):
    ref = binding(root, API)
    require(ref["sha256"] == API_SHA, "NETSYS17 reference differs from the admitted pin")
    values = read_json((root / API).read_bytes())
    require((root / COLLECTOR).read_text() == values["collector_entrypoint"]["exact_python_source"],
            "Collector shim differs from NETSYS17 reference")
    return values


def make_manifest(root, oracle, reference):
    oracle = oracle.relative_to(root)
    require(read_json((root / CONFIG).read_bytes()) == reference["platform_config_template"],
            "NETSYS17 config differs from the reference template")
    collector = reference["board_hil_json_contract"]["required_top_level_fields"]["native_collector"]
    vectors = [{"id": name, "input": binding(root, oracle.parent / f"{name}-input.json"),
                "expected": binding(root, oracle.parent / f"{name}-expected.bin"),
                "oracle_source": binding(root, oracle), "comparison": {"format": "bytes"}}
               for name in MATRIX]
    return {"expected_magic_hex": MAGIC, "runs": RUNS, "native_collector": {
        "argv": collector["argv"], "managed_board_owner": True, "timeout_s": collector["timeout_s"],
        "configuration": binding(root, CONFIG), "dma_ownership": collector["dma_ownership"],
        "api_sources": [binding(root, API)],
        "workload_sources": {"business_script": binding(root, BUSINESS), "companion": binding(root, COMPANION)}},
        "experiment_plan": {"protocol": "reviewed-native-v1", "workload_protocol": PROTOCOL, "vectors": vectors}}


def generate(root, directory, parent):
    verify_parent(parent.resolve())
    reference = read_reference(root)
    require(not directory.exists() and not (root / MANIFEST).exists(), "Refusing to overwrite frozen board fixtures")
    rows = {}
    for index, (name, spec) in enumerate(MATRIX.items()):
        queries = make_queries(*spec, seed=index)
        inputs = make_inputs(queries, index)
        expected = b"".join(expected_result(query) for query in queries)
        parse_fixture(name, inputs, expected)
        rows[name] = {"inputs": inputs, "output_hex": expected.hex()}
    for name, row in rows.items():
        publish(directory / f"{name}-input.json", json_bytes({"inputs": row["inputs"]}))
        publish(directory / f"{name}-expected.bin", bytes.fromhex(row["output_hex"]))
    oracle = directory / "oracle.json"
    publish(oracle, json_bytes({"schema": ORACLE_SCHEMA, "parent": PARENT, "cases": rows}))
    manifest = make_manifest(root, oracle, reference)
    publish(root / MANIFEST, (json.dumps(manifest, indent=2) + "\n").encode("ascii"))


def preflight(root, manifest, golden):
    raw = manifest.read_bytes()
    board = read_json(raw)
    entries = board["experiment_plan"]["vectors"]
    require([entry["id"] for entry in entries] == list(MATRIX), "Manifest must list the exact 12-vector matrix")
    oracle = root / entries[0]["oracle_source"]["path"]
    require(oracle.relative_to(root).match("tests/run-[0-9][0-9][0-9][0-9]/board_vectors/oracle.json")
            and oracle.resolve() == oracle, "Unbound run-local board oracle path")
    reference = read_reference(root)
    wanted = make_manifest(root, oracle, reference)
    require(json.dumps(board, sort_keys=True) == json.dumps(wanted, sort_keys=True),
            "Board manifest, bindings, or workload/reference digests differ")
    oracle_sha, fixtures = load_suite(oracle)
    anchor_data = golden.read_bytes()
    anchors = load_anchors(anchor_data)
    novel = [item.id for item in fixtures if item.audit["novelty"] and
             ",".join(sorted(item.inputs)) not in PARENT["input_shapes"]]
    require(len(novel) * 2 >= len(fixtures) and all(item.audit["decoded_initial_bytes"] >= 1024 for item in fixtures),
            "Insufficient generation-novel or decoded multi-KiB workloads")
    staged = {"schema": 1, "workload_protocol": PROTOCOL,
              "runs": [{"vectors": [{"id": item.id, "inputs": item.inputs} for item in fixtures]}] * RUNS}
    staged_bytes = len(json.dumps(staged, indent=2).encode("ascii")) + 1
    require(staged_bytes <= 16*1024**2, "Complete staged NETSYS17 JSON exceeds managed owner size bound")
    return {"schema": "billet-r1-board-preflight/v1", "status": "passed", "physical_execution": False,
            "engineering_acceptance": False, "manifest_sha256": digest(raw), "oracle_sha256": oracle_sha,
            "golden_sha256": digest(anchor_data), "validated_frozen_anchors": [case.id for case in anchors],
            "parent": PARENT, "novel_vectors": novel, "runs": RUNS, "vectors_per_run": len(fixtures),
            "scans_per_run": sum(len(item.queries) for item in fixtures), "staged_json_bytes": staged_bytes,
            "vectors": {item.id: item.audit for item in fixtures}}


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--generate", type=Path)
    parser.add_argument("--parent", type=Path)
    parser.add_argument("--manifest", type=Path)
    parser.add_argument("--golden", type=Path)
    parser.add_argument("--report", type=Path)
    args = parser.parse_args()
    root = Path.cwd()
    if args.generate and args.parent and not (args.manifest or args.golden or args.report):
        directory = (root / args.generate).resolve()
        if not directory.relative_to(root).match("tests/run-[0-9][0-9][0-9][0-9]/board_vectors"):
            parser.error("--generate requires tests/run-NNNN/board_vectors")
        generate(root, directory, args.parent)
    elif args.manifest and args.golden and args.report and not (args.generate or args.parent):
        publish(args.report, json_bytes(preflight(root, root / args.manifest, args.golden)))
    else:
        parser.error("use --manifest --golden --report, or --generate --parent for initial fixture publication")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, TypeError, struct.error) as error:
        sys.exit(f"BILLET-R1 board fixtures: {error}")
