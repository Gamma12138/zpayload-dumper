import hashlib
import json
import os
import subprocess
import sys
import tarfile
import zipfile
from pathlib import Path

import pytest

from payload_gen.proto.update_metadata_pb2 import DeltaArchiveManifest
from payload_gen.writer import stage_bundle


def cli(*args: str | Path, ok: bool = True) -> subprocess.CompletedProcess[str]:
    result = subprocess.run(
        [sys.executable, "-m", "payload_gen", *args], capture_output=True, text=True, timeout=60
    )
    assert (result.returncode == 0) == ok, result.stderr or result.stdout
    assert "Traceback" not in result.stderr, result.stderr
    return result


def sample(root: Path, *args: str, ok: bool = True) -> subprocess.CompletedProcess[str]:
    return cli(
        "sample", "--out-root", root, "--name", "case", "--total-mb", "1", "--seed", "42", *args, ok=ok
    )


def test_help() -> None:
    assert "--old" in cli("delta", "--help").stdout
    assert "--scenario" in cli("sample", "--help").stdout


def test_protect_existing_directory(tmp_path: Path) -> None:
    target = tmp_path / "case"
    target.mkdir()
    keep = target / "keep"
    keep.write_bytes(b"original")
    sample(tmp_path, ok=False)
    sample(tmp_path, "--force", ok=False)
    assert keep.read_bytes() == b"original"


def test_sample_size_and_force(tmp_path: Path) -> None:
    sample(tmp_path)
    bundle = tmp_path / "case"
    assert sum(p.stat().st_size for p in (bundle / "extracted").glob("*.img")) == 1024**2
    raw = (bundle / "payload.bin").read_bytes()
    manifest = DeltaArchiveManifest.FromString(raw[24 : 24 + int.from_bytes(raw[12:20])])
    assert len(manifest.partitions) == 24
    for partition in manifest.partitions:
        image = (bundle / "extracted" / f"{partition.partition_name}.img").read_bytes()
        assert partition.new_partition_info.hash == hashlib.sha256(image).digest()
    archives = {p.name: p.read_bytes() for p in bundle.glob("ota_update.*")}
    sample(tmp_path, ok=False)
    sample(tmp_path, "--force")
    assert (bundle / "payload.bin").read_bytes() == raw
    assert all((bundle / name).read_bytes() == data for name, data in archives.items())
    (bundle / "extra").touch()
    sample(tmp_path, "--force", ok=False)
    assert (bundle / "extra").exists()


def test_zip_only_scenarios(tmp_path: Path) -> None:
    for scenario in ("corrupt_zip_payload", "missing_payload_in_zip"):
        sample(tmp_path, "--scenario", scenario, "--name", scenario)
        bundle = tmp_path / scenario
        raw = (bundle / "payload.bin").read_bytes()
        assert raw.startswith(b"CrAU")
        with zipfile.ZipFile(bundle / "ota_update.zip") as archive:
            if scenario == "corrupt_zip_payload":
                assert archive.read("payload.bin").startswith(b"BAD!")
            else:
                assert "payload.bin" not in archive.namelist()
        for suffix in ("tar", "tar.gz"):
            with tarfile.open(bundle / f"ota_update.{suffix}") as tar:
                member = tar.extractfile("payload.bin")
                assert member is not None and member.read() == raw
        expected = json.loads((bundle / "expected_results.json").read_text())
        assert expected["payload.bin"] == "success"
        assert expected["ota_update.zip"].startswith("error[")


def test_concurrent_edits_survive_replacement(tmp_path: Path) -> None:
    target = tmp_path / "bundle"
    with stage_bundle(target, False) as staging:
        (staging / "image").write_bytes(b"initial")
    with pytest.raises(ValueError, match="refusing to replace"):
        with stage_bundle(target, True) as staging:
            (staging / "image").write_bytes(b"new")
            (target / "image").write_bytes(b"edited")
    assert (target / "image").read_bytes() == b"edited"


def test_unsafe_targets(tmp_path: Path) -> None:
    root = tmp_path / "samples"
    root.mkdir()
    (root / "case").symlink_to(tmp_path, target_is_directory=True)
    sample(root, "--force", ok=False)
    sample(root, "--name", "../outside", ok=False)
    sample(root, "--name", "negative", "--total-mb", "-1", ok=False)
    assert not (tmp_path / "outside").exists()
    assert (root / "case").is_symlink()


def delta_args(root: Path) -> list[str | Path]:
    (root / "a").write_bytes(b"old")
    (root / "b").write_bytes(b"new" * 201)
    return ["delta", "--old", root / "a", "--new", root / "b", "--block-size", "512"]


def test_delta_failures(tmp_path: Path) -> None:
    args = delta_args(tmp_path)
    output = tmp_path / "delta.bin"
    cli(*args, "-o", tmp_path / "a", "--force", ok=False)
    assert (tmp_path / "a").read_bytes() == b"old"
    for options in (("--block-size", "0"), ("--partition-name", "../escape"), ("--check-with", "/bin/false")):
        cli(*args, "-o", output, *options, ok=False)
    (tmp_path / "a").write_bytes(b"")
    cli(*args, "-o", output, ok=False)
    assert not output.exists()


def test_delta_bundle(tmp_path: Path) -> None:
    bundle = tmp_path / "bundle"
    output = tmp_path / "copy.bin"
    cli(*delta_args(tmp_path), "-o", output, "--bundle-dir", bundle)
    data = output.read_bytes()
    assert data == (bundle / "payload.bin").read_bytes()
    part = DeltaArchiveManifest.FromString(data[24 : 24 + int.from_bytes(data[12:20])]).partitions[0]
    assert part.old_partition_info.hash == hashlib.sha256(b"old".ljust(512, b"\0")).digest()
    assert part.new_partition_info.hash == hashlib.sha256((b"new" * 201).ljust(1024, b"\0")).digest()
    assert part.operations[0].dst_extents[0].num_blocks == 2


@pytest.mark.e2e
def test_zig_extraction(tmp_path: Path) -> None:
    binary = os.getenv("ZPAYLOAD_DUMPER")
    if not binary:
        pytest.skip("run just check_python to build and exercise the Zig dumper")
    sample(tmp_path, "--scenario", "all")
    assert len(list(tmp_path.glob("case-*"))) == 9
    for scenario in ("source_bsdiff_delta", "source_checksum_mismatch"):
        bundle = tmp_path / scenario
        cli(
            *delta_args(tmp_path),
            "-o",
            bundle / "payload.bin",
            "--bundle-dir",
            bundle,
            "--scenario",
            scenario,
            "--check-with",
            binary,
        )
    reports = list(tmp_path.glob("*/expected_results.json"))
    assert len(reports) == 11
    for results in reports:
        bundle = results.parent
        old = ["--old", bundle / "old"] if (bundle / "old").exists() else []
        cases = json.loads(results.read_text())
        assert set(cases) == {"payload.bin", "ota_update.zip", "ota_update.tar", "ota_update.tar.gz"}
        for filename, expected in cases.items():
            out = tmp_path / "out" / bundle.name / filename
            out.mkdir(parents=True)
            result = subprocess.run(
                [binary, *old, "-o", out, bundle / filename], capture_output=True, text=True, timeout=30
            )
            if expected == "success":
                assert result.returncode == 0, result.stderr
                images = list((bundle / "extracted").glob("*.img"))
                assert len(images) == (1 if old else 24)
                for image in images:
                    assert (out / image.name).read_bytes() == image.read_bytes()
            else:
                assert result.returncode != 0 and expected in result.stderr, (bundle, filename, result.stderr)
                if bundle.name in ("case-checksum_mismatch", "source_checksum_mismatch"):
                    assert "ChecksumMismatch" in result.stderr
