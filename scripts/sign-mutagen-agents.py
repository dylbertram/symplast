#!/usr/bin/env python3
"""Developer ID sign the macOS agents inside a built Mutagen agent archive.

Runs after scripts/fetch-mutagen.sh, so third-party build code never needs the
signing identity. Every other archive entry is copied through unchanged.
"""
import argparse
from pathlib import Path
import subprocess
import tarfile
import tempfile

MACOS_AGENTS = {"darwin_amd64", "darwin_arm64"}


def sign(archive, identity):
    archive = Path(archive)
    # Work beside the archive so the final replacement is atomic.
    with tempfile.TemporaryDirectory(prefix="sign-agents-", dir=archive.parent) as temp:
        temp = Path(temp)
        output = temp / "signed.tar.gz"
        signed = []
        with tarfile.open(archive, "r:gz") as source, tarfile.open(output, "w:gz") as target:
            for entry in source:
                if not entry.isfile():
                    raise ValueError(f"Agent archive entry is not a regular file: {entry.name}")
                if entry.name not in MACOS_AGENTS:
                    target.addfile(entry, source.extractfile(entry))
                    continue
                # codesign derives the identifier from this file name.
                binary = temp / entry.name
                binary.write_bytes(source.extractfile(entry).read())
                binary.chmod(0o755)
                # Notarization requires the hardened runtime and a secure timestamp.
                subprocess.run(["codesign", "--sign", identity, "--force", "--options", "runtime",
                                "--timestamp", str(binary)], check=True)
                entry.size = binary.stat().st_size
                with binary.open("rb") as stream:
                    target.addfile(entry, stream)
                signed.append(entry.name)
        if sorted(signed) != sorted(MACOS_AGENTS):
            raise ValueError(f"Expected one agent for each macOS architecture, found: {signed}")
        output.chmod(archive.stat().st_mode & 0o777)
        output.replace(archive)
    print(f"Signed macOS agents: {', '.join(sorted(signed))}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("--identity", required=True)
    args = parser.parse_args()
    sign(args.archive, args.identity)
