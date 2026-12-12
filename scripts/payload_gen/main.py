"""Command-line interface for sample and delta generation."""

import argparse
import subprocess
from pathlib import Path

from payload_gen import delta_generator, sample_generator
from payload_gen.constants import BLOCK_SIZE, DEFAULT_SCENARIO, SCENARIOS


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="payload-gen", description=__doc__)
    commands = parser.add_subparsers(required=True)
    sample = commands.add_parser("sample", help="generate OTA fixtures")
    sample.set_defaults(run=sample_generator.run)
    sample.add_argument(
        "--out-root", type=Path, default=Path("tests/data/generated"), help="relative to repo root"
    )
    sample.add_argument("--name", default="sample")
    sample.add_argument("--seed", type=int, help="reproduce sample data")
    sample.add_argument("--total-mb", type=int, default=128, help="raw partition total in MiB (default: 128)")
    sample.add_argument("--scenario", choices=[*SCENARIOS, "all"], default=DEFAULT_SCENARIO)
    sample.add_argument("--list-scenarios", action="store_true")
    delta = commands.add_parser("delta", help="generate SOURCE_BSDIFF fixtures")
    delta.set_defaults(run=delta_generator.run)
    delta.add_argument("--old", type=Path, required=True)
    delta.add_argument("--new", type=Path, required=True)
    delta.add_argument("--partition-name", default="test")
    delta.add_argument("--output", "-o", type=Path, required=True)
    delta.add_argument("--bundle-dir", type=Path)
    delta.add_argument("--block-size", type=int, default=BLOCK_SIZE)
    delta.add_argument("--check-with", type=Path, help="require a successful dumper -l before publishing")
    delta.add_argument(
        "--scenario",
        choices=["source_bsdiff_delta", "source_checksum_mismatch"],
        default="source_bsdiff_delta",
    )
    for cmd in (sample, delta):
        cmd.add_argument("--force", action="store_true", help="replace an intact generated bundle")
    return parser


def main() -> int:
    parser = build_parser()
    args = parser.parse_args()
    try:
        args.run(args)
    except (OSError, ValueError, RuntimeError, subprocess.CalledProcessError) as exc:
        parser.error(str(exc))
    return 0
