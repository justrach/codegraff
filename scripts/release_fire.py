#!/usr/bin/env python3
"""Prepare a pinned native Fire bundle or test a trusted local kit offline."""
import argparse
import gzip
import hashlib
import io
from pathlib import Path
import stat
import struct
import tarfile
import tempfile
import urllib.parse
import urllib.request
import zipfile


VERSION = "0.0.3.10"
TAG = f"v{VERSION}"
RELEASE_URL = f"https://github.com/justrach/firelang/releases/download/{TAG}/"
CACHE = Path(".zig-cache") / f"fire-kits-{TAG}"
TARGETS = ("aarch64-macos", "x86_64-macos", "x86_64-linux", "aarch64-linux",
           "x86_64-windows", "aarch64-windows")
MAX_ARCHIVE_BYTES = 64 * 1024 * 1024
# Only native kits with authenticated upstream release asset digests belong here.
SHA256 = {
    "aarch64-macos": "40ff031b32fd0146561cea34328f2e43ef9f1ac9c1767534cd580658252ddca5",
}
TOOLS = ("fgrep", "ffd", "fdu", "fjq", "fawk")
MAX_MEMBER_BYTES = 8 * 1024 * 1024


def bundle_path(target):
    if target not in TARGETS:
        raise ValueError(f"Unsupported release target: {target}")
    return CACHE / f"{target}.bundle" if target in SHA256 else None


def _kit_name(target, version=VERSION):
    arch, system = target.split("-")
    cpu = {"aarch64": "arm64", "x86_64": "x64"}[arch]
    return f"fire-tools-{version}-{system}-{cpu}"


def _payloads(source, target, *, pinned):
    """Read the native kit without extracting archive paths to disk."""
    windows = target.endswith("-windows")
    suffix = ".exe" if windows else ""
    tools = [tool + suffix for tool in TOOLS]
    names = tools + ["LICENSE", "VERSION", "SHA256SUMS"]
    found = {}
    prefixes = set()
    archive = zipfile.ZipFile(source) if windows else tarfile.open(fileobj=source, mode="r:gz")
    with archive:
        for member in archive.infolist() if windows else archive:
            path = member.filename if windows else member.name
            prefix, _, name = path.partition("/")
            prefixes.add(prefix)
            if not name and (member.is_dir() if windows else member.isdir()):
                continue
            if name not in names:
                raise RuntimeError(f"Unexpected member in native Fire tools kit: {path}")
            size = member.file_size if windows else member.size
            regular = (stat.S_IFMT(member.external_attr >> 16) in (0, stat.S_IFREG)
                       if windows else member.isfile())
            if name in found or not regular or not 0 < size <= MAX_MEMBER_BYTES:
                raise RuntimeError(f"Invalid or duplicate Fire tools member: {name}")
            with archive.open(member) if windows else archive.extractfile(member) as entry:
                found[name] = entry.read()
            if len(found[name]) != size:
                raise RuntimeError(f"Truncated Fire tools member: {name}")
            if name in tools and b"\xff Go buildinf:" in found[name]:
                raise RuntimeError(f"Expected native Fire, found Go executable: {name}")
    for name in names:
        if name not in found:
            raise RuntimeError(f"Missing Fire tools member: {name}")
    version = found["VERSION"].strip().decode("ascii", errors="replace")
    if not version or (pinned and version != VERSION) or prefixes != {_kit_name(target, version)}:
        raise RuntimeError(f"Wrong Fire tools version or target for {target}")
    # Local checksums detect damage, not provenance. Releases also require the
    # independent archive pin above. Require every file exactly once.
    expected = {hashlib.sha256(found[name]).hexdigest().encode() + b"  " + name.encode()
                for name in names[:-1]}
    lines = found["SHA256SUMS"].splitlines()
    if len(lines) != len(expected) or set(lines) != expected:
        raise RuntimeError("Invalid Fire tools SHA256SUMS")
    return [found[name] for name in names]


class _ReleaseRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        url = urllib.parse.urlsplit(newurl)
        if (url.scheme != "https" or url.hostname not in (
                "github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com",
        ) or url.port not in (None, 443) or url.username is not None or url.password is not None):
            raise RuntimeError("Release download redirected outside GitHub release HTTPS endpoints")
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def _open_download(url):
    opener = urllib.request.build_opener(_ReleaseRedirect())
    request = urllib.request.Request(url, headers={"User-Agent": "codegraff-release/1"})
    return opener.open(request, timeout=30)


def _verify(source, filename, expected, *outputs):
    digest = hashlib.sha256()
    size = 0
    while chunk := source.read1(min(1024 * 1024, MAX_ARCHIVE_BYTES - size + 1)):
        size += len(chunk)
        if size > MAX_ARCHIVE_BYTES:
            raise RuntimeError(f"{filename} exceeds the release archive size limit")
        digest.update(chunk)
        for output in outputs:
            output.write(chunk)
    if digest.hexdigest() != expected:
        raise RuntimeError(f"{filename} failed SHA-256 verification")


def acquire_archive(archive, release_url, expected, *outputs):
    """Verify or atomically fetch a pinned archive. Use any copies only on success."""
    try:
        metadata = archive.lstat()
    except FileNotFoundError:
        pass
    else:
        if not stat.S_ISREG(metadata.st_mode):
            raise RuntimeError(f"{archive.name} cache entry is not a regular file")
        with archive.open("rb") as source:
            _verify(source, archive.name, expected, *outputs)
        return

    archive.parent.mkdir(parents=True, exist_ok=True)
    pending = None
    try:
        with tempfile.NamedTemporaryFile(dir=archive.parent, suffix=".download", delete=False) as output:
            pending = Path(output.name)
            with _open_download(release_url + archive.name) as source:
                _verify(source, archive.name, expected, output, *outputs)
        pending.replace(archive)
    finally:
        if pending is not None:
            pending.unlink(missing_ok=True)


def prepare_bundle(root, target):
    """Reverify the pinned archive on every release build, or keep host tools."""
    relative = bundle_path(target)
    if relative is None:
        return None
    extension = ".zip" if target.endswith("-windows") else ".tar.gz"
    archive = (root / relative).with_name(_kit_name(target) + extension)
    # Parse precisely the bytes that passed verification, not a reopened path.
    source = io.BytesIO()
    acquire_archive(archive, RELEASE_URL, SHA256[target], source)
    source.seek(0)
    _write_bundle(root / relative, target, source, pinned=True)
    return relative


def prepare_local_bundle(root, target, archive):
    """For testing only: never populate a release cache or use the network."""
    if target not in TARGETS:
        raise ValueError(f"Unsupported release target: {target}")
    relative = Path(".zig-cache/fire-kits-local") / f"{target}.bundle"
    with archive.open("rb") as source:
        data = source.read(MAX_ARCHIVE_BYTES + 1)
    if len(data) > MAX_ARCHIVE_BYTES:
        raise RuntimeError("Local Fire tools archive exceeds the size limit")
    _write_bundle(root / relative, target, io.BytesIO(data), pinned=False)
    return relative


def _write_bundle(destination, target, source, *, pinned):
    destination.parent.mkdir(parents=True, exist_ok=True)
    pending = None
    try:
        with tempfile.NamedTemporaryFile(dir=destination.parent, suffix=".tmp", delete=False) as output:
            pending = Path(output.name)
            output.write(b"GF02")
            for payload in _payloads(source, target, pinned=pinned):
                compressed = gzip.compress(payload, mtime=0)
                output.write(struct.pack("<I", len(compressed)))
                output.write(hashlib.sha256(payload).digest())
                output.write(compressed)
        pending.replace(destination)
    except (tarfile.TarError, zipfile.BadZipFile, EOFError) as err:
        raise RuntimeError(f"Invalid Fire tools archive for {target}: {err}") from err
    finally:
        if pending is not None:
            pending.unlink(missing_ok=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("target", choices=TARGETS)
    parser.add_argument("--local-archive", type=Path, metavar="PATH",
                        help="test a trusted local native kit without downloading or updating release inputs")
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[1]
    try:
        if args.local_archive is not None:
            path = prepare_local_bundle(root, args.target, args.local_archive)
        else:
            path = prepare_bundle(root, args.target)
            if path is None:
                parser.error(f"No pinned native Fire kit for {args.target}; use --local-archive for testing")
    except (OSError, RuntimeError) as err:
        parser.exit(1, f"Could not prepare the native Fire tools bundle: {err}\n")
    print(path.as_posix())


if __name__ == "__main__":
    main()
