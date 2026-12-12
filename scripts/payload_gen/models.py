"""One partition at a time, including its encoded operation."""

from dataclasses import dataclass


@dataclass
class Extent:
    start_block: int
    num_blocks: int


@dataclass
class Operation:
    op_type: str
    extents: list[Extent]
    blob: bytes


@dataclass
class PartitionSpec:
    name: str
    img: bytes
    op: Operation
