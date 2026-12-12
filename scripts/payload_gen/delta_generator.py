"""Build a SOURCE_BSDIFF payload from two non-empty images."""

import argparse
import io
import os
import shutil
import subprocess
import tempfile
from pathlib import Path

import bsdiff4

from payload_gen.format import write_payload
from payload_gen.manifest import add_partition
from payload_gen.models import Extent, Operation, PartitionSpec
from payload_gen.paths import safe_name
from payload_gen.proto.update_metadata_pb2 import DeltaArchiveManifest
from payload_gen.utils import pad_block_aligned
from payload_gen.writer import check_target, finish_bundle, stage_bundle


def run(args: argparse.Namespace) -> None:
    name = safe_name(args.partition_name)
    block = args.block_size
    if not 1 <= block <= 1024**2:
        raise ValueError("--block-size must be between 1 and 1048576 bytes")
    output = args.output.parent.resolve() / args.output.name
    bundle = args.bundle_dir.parent.resolve() / args.bundle_dir.name if args.bundle_dir else None
    inputs = (args.old, args.new)
    for path in inputs:
        if not path.is_file() or not path.stat().st_size:
            raise ValueError(f"expected a non-empty image: {path}")
        if bundle and path.resolve().is_relative_to(bundle):
            raise ValueError("input images cannot be inside the output bundle")
    if bundle:
        safe_name(bundle.name)
        check_target(bundle, args.force)
        if output.is_relative_to(bundle) and output != bundle / "payload.bin":
            raise ValueError("inside --bundle-dir, --output must be payload.bin")
    standalone = not bundle or output != bundle / "payload.bin"
    if standalone and (output.exists() or output.is_symlink() or (bundle and bundle.is_relative_to(output))):
        raise ValueError(f"unsafe or existing output: {output}")

    old, new = (pad_block_aligned(path.read_bytes(), block) for path in inputs)
    patch = bsdiff4.diff(old, new)
    manifest = DeltaArchiveManifest(block_size=block, minor_version=4)
    op = Operation("SOURCE_BSDIFF", [Extent(0, len(new) // block)], patch)
    add_partition(manifest, PartitionSpec(name, new, op), 0, old)
    scenario = args.scenario
    error = None
    if scenario == "source_checksum_mismatch":
        manifest.partitions[0].operations[0].src_sha256_hash = bytes(32)
        error = "extract_failed"

    parent = output.parent if standalone else output.parent.parent
    parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=parent) as tmp:
        path = Path(tmp) / "payload.bin"
        metadata = write_payload(path, manifest, io.BytesIO(patch), scenario)
        if args.check_with:
            subprocess.run([args.check_with.resolve(), "-l", path], check=True)
        if bundle:
            with stage_bundle(bundle, args.force) as root:
                for folder, data in (("old", old), ("extracted", new)):
                    (root / folder).mkdir()
                    (root / folder / f"{name}.img").write_bytes(data)
                shutil.copyfile(path, root / "payload.bin")
                finish_bundle(root, manifest, metadata, scenario, error, f"partition_name={name}")
        if standalone:
            os.link(path, output)
    print(f"[OK] payload written to {output}")
