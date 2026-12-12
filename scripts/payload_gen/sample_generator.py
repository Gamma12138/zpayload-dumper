"""Generate a single disk-backed baseline shared by all requested scenarios."""

import argparse
import bz2
import lzma
import random
import secrets
import shutil
import tempfile
from pathlib import Path

from payload_gen.constants import ALL_PARTITIONS, BLOCK_SIZE, FIXED_BLOCKS, SCENARIOS
from payload_gen.format import write_payload
from payload_gen.manifest import add_partition
from payload_gen.models import Extent, Operation, PartitionSpec
from payload_gen.paths import REPO_ROOT, safe_name
from payload_gen.proto.update_metadata_pb2 import DeltaArchiveManifest
from payload_gen.utils import semi_random_bytes, zstd_compress
from payload_gen.writer import check_target, finish_bundle, stage_bundle


def make_partition_spec(name: str, idx: int, rnd: random.Random, blocks: int) -> PartitionSpec:
    if name == "boot":
        a, b = b"A" * BLOCK_SIZE, b"B" * BLOCK_SIZE
        return PartitionSpec(
            name, a + bytes(BLOCK_SIZE) + b, Operation("REPLACE", [Extent(0, 1), Extent(2, 1)], a + b)
        )
    size = blocks * BLOCK_SIZE
    overrides = {"vendor_boot": "REPLACE_XZ", "system_ext": "REPLACE_BZ", "product": "ZSTD", "vbmeta": "ZERO"}
    kind = overrides.get(name, ("REPLACE", "REPLACE_XZ", "REPLACE_BZ", "ZSTD", "ZERO")[idx % 5])
    if kind == "ZERO":
        raw, blob = bytes(size), b""
    elif kind == "ZSTD":
        raw = rnd.randbytes(size)
        blob = zstd_compress(raw)
    else:
        pattern = {"vendor_boot": b"V", "system_ext": b"3"}.get(name)
        raw = pattern * size if pattern else semi_random_bytes(rnd, size)
        if kind == "REPLACE_XZ":
            blob = lzma.compress(raw)
        elif kind == "REPLACE_BZ":
            blob = bz2.compress(raw)
        else:
            blob = raw
    return PartitionSpec(name, raw, Operation(kind, [Extent(0, blocks)], blob))


def build_base(root: Path, seed: int, total_mb: int) -> DeltaArchiveManifest:
    rnd = random.Random(seed)
    remaining = total_mb * 1024**2 // BLOCK_SIZE - sum(FIXED_BLOCKS.values())
    count, extra = divmod(remaining, len(ALL_PARTITIONS) - len(FIXED_BLOCKS))
    if count < 1:
        raise ValueError("--total-mb must be positive")
    manifest = DeltaArchiveManifest(block_size=BLOCK_SIZE, minor_version=9)
    images = root / "extracted"
    images.mkdir()
    with (root / "blobs").open("wb") as blobs:
        for idx, name in enumerate(ALL_PARTITIONS):
            blocks = FIXED_BLOCKS.get(name)
            if blocks is None:
                blocks = count + int(extra > 0)
                if extra:
                    extra -= 1
            spec = make_partition_spec(name, idx, rnd, blocks)
            add_partition(manifest, spec, blobs.tell())
            blobs.write(spec.op.blob)
            (images / f"{safe_name(name)}.img").write_bytes(spec.img)
            del spec
    return manifest


def run(args: argparse.Namespace) -> None:
    if args.list_scenarios:
        for name, definition in SCENARIOS.items():
            print(f"{name:30} {definition.expected_error or 'success':28} {definition.description}")
        return
    name = safe_name(args.name)
    out = (REPO_ROOT / args.out_root).resolve()
    targets = (
        {s: out / f"{name}-{s}" for s in SCENARIOS} if args.scenario == "all" else {args.scenario: out / name}
    )
    for target in targets.values():
        check_target(target, args.force)
    seed = args.seed if args.seed is not None else secrets.randbits(63)
    out.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=out) as tmp:
        base = Path(tmp)
        original = build_base(base, seed, args.total_mb)
        for scenario, target in targets.items():
            manifest = DeltaArchiveManifest()
            manifest.CopyFrom(original)
            if scenario == "invalid_partition_name":
                manifest.partitions[0].partition_name = "../evil_boot"
            elif scenario == "partition_checksum_mismatch":
                manifest.partitions[0].new_partition_info.hash = bytes(32)
            with stage_bundle(target, args.force) as root:
                shutil.copytree(base / "extracted", root / "extracted")
                with (base / "blobs").open("rb") as blobs:
                    metadata = write_payload(root / "payload.bin", manifest, blobs, scenario)
                finish_bundle(
                    root,
                    manifest,
                    metadata,
                    scenario,
                    SCENARIOS[scenario].expected_error,
                    f"seed={seed}\ntotal_mb={args.total_mb}",
                )
            print(f"[OK] {target / 'payload.bin'} (scenario={scenario}, seed={seed})")
