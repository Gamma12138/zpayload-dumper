"""Stage bundles beside the destination and replace only intact managed outputs."""

import hashlib
import json
import shutil
import tempfile
from collections.abc import Generator
from contextlib import contextmanager
from pathlib import Path

from google.protobuf.text_format import MessageToString

from payload_gen.constants import GENERATOR_VERSION
from payload_gen.format import write_archives
from payload_gen.proto.update_metadata_pb2 import DeltaArchiveManifest

MARKER = ".payload-gen.json"


def inventory(root: Path) -> str:
    files: dict[str, str] = {}
    for directory, dirs, names in root.walk(on_error=raise_walk_error):
        for name in dirs + names:
            path = directory / name
            if path.is_symlink():
                raise ValueError(f"unexpected symlink: {path}")
            key = str(path.relative_to(root))
            if path.is_dir():
                files[key] = "directory"
            elif not path.is_file():
                raise ValueError(f"unexpected file: {path}")
            elif key != MARKER:
                with path.open("rb") as src:
                    files[key] = hashlib.file_digest(src, "sha256").hexdigest()
    return json.dumps({"payload-gen": GENERATOR_VERSION, "files": files}, sort_keys=True)


def raise_walk_error(error: OSError) -> None:
    raise error


def check_target(target: Path, force: bool) -> None:
    if target.is_symlink() or (target.exists() and not target.is_dir()):
        raise ValueError(f"unsafe bundle destination: {target}")
    if not target.exists() or not any(target.iterdir()):
        return
    marker = target / MARKER
    if not force or marker.is_symlink() or not marker.is_file() or marker.read_text() != inventory(target):
        raise ValueError(f"refusing to replace {target}; --force requires an unmodified payload-gen bundle")


@contextmanager
def stage_bundle(target: Path, force: bool) -> Generator[Path]:
    check_target(target, force)
    target.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=target.parent) as tmp:
        root = Path(tmp) / "bundle"
        root.mkdir()
        yield root
        (root / MARKER).write_text(inventory(root))
        if target.exists():
            # Keep the backup outside the staging tree in case rollback itself fails.
            backup = Path(tempfile.mkdtemp(dir=target.parent))
            target.rename(backup / "previous")
            try:
                check_target(backup / "previous", force)
                root.rename(target)
            except (OSError, ValueError):
                (backup / "previous").rename(target)
                backup.rmdir()
                raise
            shutil.rmtree(backup)
        else:
            root.rename(target)


def finish_bundle(
    root: Path,
    manifest: DeltaArchiveManifest,
    metadata: bytes,
    scenario: str,
    error: str | None,
    details: str,
) -> None:
    write_archives(root, metadata, scenario)
    expected = f"error[{error}]" if error else "success"
    base = "success" if scenario in ("corrupt_zip_payload", "missing_payload_in_zip") else expected
    results = {
        "payload.bin": base,
        "ota_update.zip": expected,
        "ota_update.tar": base,
        "ota_update.tar.gz": base,
    }
    (root / "manifest.textproto").write_text(MessageToString(manifest))
    (root / "scenario.txt").write_text(
        f"scenario={scenario}\ngenerator_version={GENERATOR_VERSION}\n{details}\nexpected={expected}\n"
    )
    (root / "expected_result.txt").write_text(expected + "\n")
    (root / "expected_results.json").write_text(json.dumps(results, indent=2) + "\n")
