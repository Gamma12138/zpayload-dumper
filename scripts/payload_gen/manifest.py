"""Construct typed OTA manifests, hashing the exact bytes used by the extractor."""

from hashlib import sha256

from payload_gen.models import PartitionSpec
from payload_gen.proto.update_metadata_pb2 import DeltaArchiveManifest, InstallOperation


def add_partition(
    manifest: DeltaArchiveManifest, spec: PartitionSpec, offset: int, old: bytes | None = None
) -> None:
    part = manifest.partitions.add()
    part.partition_name = spec.name
    part.new_partition_info.size = len(spec.img)
    part.new_partition_info.hash = sha256(spec.img).digest()
    operation = spec.op
    op = InstallOperation(type=operation.op_type, data_offset=offset, data_length=len(operation.blob))
    if operation.blob:
        op.data_sha256_hash = sha256(operation.blob).digest()
    for extent in operation.extents:
        dst = op.dst_extents.add()
        dst.start_block = extent.start_block
        dst.num_blocks = extent.num_blocks
        op.dst_length += extent.num_blocks * manifest.block_size
    if old is not None:
        part.old_partition_info.size = op.src_length = len(old)
        part.old_partition_info.hash = op.src_sha256_hash = sha256(old).digest()
        src = op.src_extents.add()
        src.start_block = 0
        src.num_blocks = len(old) // manifest.block_size
    part.operations.append(op)
