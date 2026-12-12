"""Stream a staged payload into reproducible OTA archives."""

import gzip
import hashlib
import io
import shutil
import struct
import tarfile
import zipfile
from base64 import b64encode
from pathlib import Path
from typing import BinaryIO

from payload_gen.proto.update_metadata_pb2 import DeltaArchiveManifest

OTA_METADATA = b"ota-type=AB\npost-timestamp=0\npost-build=eng.sample\npre-device=sample_device\n"


def write_payload(path: Path, manifest: DeltaArchiveManifest, blobs: BinaryIO, scenario: str) -> bytes:
    data = manifest.SerializeToString()
    magic = b"BAD!" if scenario == "invalid_magic" else b"CrAU"
    version = 3 if scenario == "unsupported_version" else 2
    metadata = struct.pack(">4sQQI", magic, version, len(data), 0) + data
    blobs.seek(0)
    with path.open("wb") as out:
        out.write(metadata)
        if scenario == "checksum_mismatch":
            out.write(bytes([blobs.read(1)[0] ^ 1]))
        shutil.copyfileobj(blobs, out)
        if scenario == "truncated_payload":
            out.truncate(out.tell() - 1)
    return metadata


def properties(path: Path, metadata: bytes) -> bytes:
    with path.open("rb") as src:
        digest = hashlib.file_digest(src, "sha256").digest()
    return (
        f"FILE_HASH={b64encode(digest).decode()}\nFILE_SIZE={path.stat().st_size}\n"
        f"METADATA_HASH={b64encode(hashlib.sha256(metadata).digest()).decode()}\n"
        f"METADATA_SIZE={len(metadata)}\n"
    ).encode()


def write_tar(stream: BinaryIO | gzip.GzipFile, path: Path, props: bytes) -> None:
    with tarfile.open(fileobj=stream, mode="w") as tar, path.open("rb") as src:
        info = tarfile.TarInfo("payload.bin")
        info.size = path.stat().st_size
        tar.addfile(info, src)
        for name, data in (
            ("payload_properties.txt", props),
            ("META-INF/com/android/metadata", OTA_METADATA),
        ):
            info = tarfile.TarInfo(name)
            info.size = len(data)
            tar.addfile(info, io.BytesIO(data))


def write_archives(root: Path, metadata: bytes, scenario: str) -> None:
    path = root / "payload.bin"
    props = properties(path, metadata)
    with (root / "ota_update.tar").open("wb") as out:
        write_tar(out, path, props)
    with gzip.GzipFile(root / "ota_update.tar.gz", "wb", mtime=0) as gz:
        write_tar(gz, path, props)
    with zipfile.ZipFile(root / "ota_update.zip", "w") as archive:
        if scenario != "missing_payload_in_zip":
            info = zipfile.ZipInfo("payload.bin")
            info.file_size = path.stat().st_size
            with archive.open(info, "w") as dst, path.open("rb") as src:
                if scenario == "corrupt_zip_payload":
                    dst.write(b"BAD!")
                    src.seek(4)
                shutil.copyfileobj(src, dst)
        archive.writestr(zipfile.ZipInfo("payload_properties.txt"), props)
        archive.writestr(zipfile.ZipInfo("META-INF/com/android/metadata"), OTA_METADATA)
