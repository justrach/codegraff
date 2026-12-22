#!/usr/bin/env python3
"""Stage a CodeGraff community bundle for review without submitting anything.

--release vX.Y.Z.W downloads and checks the official Linux release.
--local ARCHIVE creates an offline rehearsal with an intentionally unusable URL.
Use --space PATH to run the upstream checks from a trusted Space checkout.
The custom license needs maintainer review even if all technical checks pass.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import re
import shutil
import sys
import tarfile
import tempfile
import urllib.request
from pathlib import Path

SOURCE = Path(__file__).resolve().parents[2] / "community" / "codegraff"
ASSET = "graff-x86_64-linux.tar.gz"
BINARY = "graff-x86_64-linux/graff"
# The release before native trajectory export and per-route limits were added.
BASELINE = (0, 302, 74, 115)
BUFFER = 1024 * 1024


def version_number(tag: str) -> str:
    if not re.fullmatch(r"v?\d+(?:\.\d+){1,3}", tag, re.ASCII):
        raise ValueError("an exact stable numeric release is required")
    return tag.removeprefix("v")


def render(version: str, sha256: str) -> dict:
    manifest = json.loads((SOURCE / "manifest.template.json").read_text())
    manifest["version"] = version_number(version)
    manifest["install"]["release"]["sha256"] = sha256
    return manifest


def local_manifest(version: str = "0.0.0", archive: Path | None = None) -> dict:
    """The smoke test mounts a binary directly and needs no real artifact."""
    manifest = render(version, verify_binary(archive) if archive else "0" * 64)
    manifest["install"]["release"]["url"] = "https://local.invalid/v<version>/" + ASSET
    manifest["notes"].insert(
        0, "Local rehearsal only. This artifact has no release URL."
    )
    return manifest


def verify_binary(archive: Path, expected: str | None = None) -> str:
    digest = hashlib.sha256()
    with archive.open("rb") as f:
        while chunk := f.read(BUFFER):
            digest.update(chunk)
    actual = digest.hexdigest()
    if expected is not None and actual != expected:
        raise ValueError(f"{ASSET} does not match the published SHA-256")

    # Catch a release from a branch missing the new flags without executing it.
    markers = {
        b"GRAFF_ROUTER_CONFIG",
        b"GRAFF_ATIF_PATH",
        b"GRAFF_REASONING_EFFORT",
        b"reasoning_effort_only",
        b"context_window",
        b"max_output_tokens",
    }
    with tarfile.open(archive, "r:gz") as tar:
        member = tar.getmember(BINARY)
        if not member.isfile() or not (member.mode & 0o111):
            raise ValueError(f"{BINARY} must be an executable regular file")
        with tar.extractfile(member) as stream:
            tail = stream.read(20)
            if not tail.startswith(b"\x7fELF\x02\x01") or tail[18:20] != b"\x3e\x00":
                raise ValueError("expected an x86_64 Linux ELF binary")
            while markers and (chunk := stream.read(BUFFER)):
                data = tail + chunk
                markers = {key for key in markers if key not in data}
                tail = data[-64:]
    if markers:
        raise ValueError(
            "binary lacks leaderboard support: "
            + ", ".join(sorted(key.decode() for key in markers))
        )
    return actual


def release_manifest(tag: str) -> dict:
    version = version_number(tag)
    if tuple(map(int, version.split("."))) <= BASELINE:
        raise ValueError("v0.302.74.115 and earlier lack the leaderboard features")
    tag = "v" + version
    url = f"https://api.github.com/repos/justrach/codegraff/releases/tags/{tag}"
    with urllib.request.urlopen(url, timeout=30) as response:
        release = json.load(response)
    if release["tag_name"] != tag or release["draft"] or release["prerelease"]:
        raise ValueError("a public stable release is required")
    assets = {item["name"]: item for item in release["assets"]}
    base = f"https://github.com/justrach/codegraff/releases/download/{tag}/"
    with urllib.request.urlopen(base + "SHA256SUMS", timeout=30) as response:
        sums = response.read().decode("utf-8")
    entries = [line.split() for line in sums.splitlines()]
    matches = [parts[0] for parts in entries if len(parts) == 2 and parts[1] == ASSET]
    if len(matches) != 1 or not re.fullmatch(r"[0-9a-f]{64}", matches[0]):
        raise ValueError(f"expected one SHA256SUMS entry for {ASSET}")
    expected = matches[0]
    digest = assets[ASSET].get("digest")
    if digest and digest != "sha256:" + expected:
        raise ValueError("GitHub release digest differs from SHA256SUMS")
    with tempfile.TemporaryDirectory() as tmp:
        archive = Path(tmp) / ASSET
        with (
            urllib.request.urlopen(base + ASSET, timeout=120) as response,
            archive.open("wb") as f,
        ):
            shutil.copyfileobj(response, f, BUFFER)
        return render(version, verify_binary(archive, expected))


def stage(manifest: dict, out: Path) -> Path:
    folder = out / manifest["id"]
    folder.mkdir(parents=True, exist_ok=False)
    shutil.copyfile(SOURCE / manifest["logo"], folder / manifest["logo"])
    (folder / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
    return folder


def check_space(space: Path, folder: Path) -> int:
    sys.path.insert(0, str(space.resolve(strict=True)))
    from hlb import community

    bundle = community.bundle(folder)
    problems = community.check_schema(bundle["manifest"], folder)
    conformity = community.conformity_problems(bundle)
    for problem in problems:
        print(f"{problem.level}: {problem.message}", file=sys.stderr)
    for problem in conformity:
        print(f"error: {problem}", file=sys.stderr)
    return int(any(p.level == "error" for p in problems) or bool(conformity))


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    src = parser.add_mutually_exclusive_group(required=True)
    src.add_argument("--release", metavar="TAG")
    src.add_argument("--local", type=Path, metavar="ARCHIVE")
    parser.add_argument(
        "--version", help="version for an offline rehearsal (default 0.0.0)"
    )
    parser.add_argument(
        "--out", type=Path, required=True, help="parent of a new codegraff folder"
    )
    parser.add_argument(
        "--space", type=Path, help="trusted Harness Leaderboard checkout"
    )
    args = parser.parse_args()
    if args.release is not None and args.version is not None:
        parser.error("--version applies only to --local")
    try:
        manifest = (
            local_manifest(args.version or "0.0.0", args.local)
            if args.local
            else release_manifest(args.release)
        )
        folder = stage(manifest, args.out)
    except (OSError, KeyError, ValueError, tarfile.TarError) as exc:
        parser.error(str(exc))
    print(f"Staged {folder} for {'local rehearsal' if args.local else 'review'}.")
    print("The modified license needs maintainer review and clearance for covered use.")
    return check_space(args.space, folder) if args.space else 0


if __name__ == "__main__":
    raise SystemExit(main())
