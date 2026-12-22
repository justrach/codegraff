"""Acquire the pinned graff-tui release archive as opaque build input."""
import hashlib
from pathlib import Path
import stat
import tempfile
import urllib.parse
import urllib.request

VERSION = "0.1.0-rebuild.1"
TAG = f"graff-tui-v{VERSION}"
RELEASE_URL = f"https://github.com/justrach/nanoui/releases/download/{TAG}/"
SHA256 = {
    "aarch64-macos": "67d0f621875367693a53ed1363e91f8643419dac0007d71ffd351866d74a6dd5",
    "x86_64-macos": "35725fed78e74360bab65c2d38afc35cd40d3ababe20f2675779425fe14ef208",
    "x86_64-linux": "2e7ab0daa9a04686476505577b86b21165b6f2f6a5d06eb97b065d34a06b943a",
    "aarch64-linux": "ed94949764647c0b629dab9a1c22e2ceb2cbdcf42451b0b2bfcfda71e878466a",
}
MANUAL_TARGETS = ("x86_64-windows", "aarch64-windows")
TARGETS = (*SHA256, *MANUAL_TARGETS)
MAX_ARCHIVE_BYTES = 64 * 1024 * 1024


def bundle_path(target):
    """Return the stable, checkout-relative path used in release task keys."""
    if target in MANUAL_TARGETS:
        return None
    if target not in SHA256:
        raise ValueError(f"Unsupported release target: {target}")
    arch, os_name = target.split("-")
    return Path(".zig-cache") / "graff-tui" / TAG / f"graff-tui-{VERSION}-{os_name}-{arch}.tar.gz"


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
    relative = bundle_path(target)
    if relative is not None:
        acquire_archive(root / relative, RELEASE_URL, SHA256[target])
    return relative
