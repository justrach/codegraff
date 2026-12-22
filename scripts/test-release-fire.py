"""Offline checks for native Fire kits, the GF02 format and release task wiring."""
import gzip
import hashlib
import importlib.util
import io
import json
from pathlib import Path
import stat
import struct
import sys
import tarfile
import tempfile
import unittest
from unittest import mock
import zipfile

import release_fire
import release_tui

spec = importlib.util.spec_from_file_location("release_build", Path(__file__).with_name("build-release.py"))
build = importlib.util.module_from_spec(spec)
spec.loader.exec_module(build)

KITS = {
    "aarch64-macos": "macos-arm64.tar.gz",
    "x86_64-macos": "macos-x64.tar.gz",
    "x86_64-linux": "linux-x64.tar.gz",
    "aarch64-linux": "linux-arm64.tar.gz",
    "x86_64-windows": "windows-x64.zip",
    "aarch64-windows": "windows-arm64.zip",
}


def fixture(target, *, version="0.0.3.11", omit=None, link=False, extra=None, go=False, tamper=False):
    filename = f"fire-tools-{version}-" + KITS[target]
    windows = filename.endswith(".zip")
    prefix = filename.split(".zip" if windows else ".tar.gz")[0]
    suffix = ".exe" if windows else ""
    names = [name + suffix for name in ("fgrep", "ffd", "fdu", "fjq", "fawk")] + ["LICENSE"]
    files = {name: name.encode() for name in names}
    if go:
        files["fgrep" + suffix] += b"\xff Go buildinf:"
    files["VERSION"] = version.encode() + b"\n"
    files["SHA256SUMS"] = b"".join(
        f"{hashlib.sha256(data).hexdigest()}  {name}\n".encode() for name, data in files.items())
    if tamper:
        files["LICENSE"] += b"altered"
    if extra:
        files[extra] = b"unexpected"
    members = [(prefix + "/" + name, files[name]) for name in reversed(files) if name != omit]
    data = io.BytesIO()
    if windows:
        with zipfile.ZipFile(data, "w") as archive:
            for path, content in members:
                info = zipfile.ZipInfo(path)
                if link and content == b"ffd.exe":
                    info.external_attr = (stat.S_IFLNK | 0o777) << 16
                archive.writestr(info, content)
    else:
        with tarfile.open(fileobj=data, mode="w:gz") as archive:
            for path, content in members:
                info = tarfile.TarInfo(path)
                info.size = len(content)
                if link and content == b"ffd":
                    info.type = tarfile.SYMTYPE
                    info.linkname = prefix + "/fgrep"
                    info.size = 0
                archive.addfile(info, io.BytesIO(content))
    return filename, data.getvalue(), list(files.values())


class ReleaseFireTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)

    def assert_bundle(self, data, payloads):
        stream = io.BytesIO(data)
        self.assertEqual(stream.read(4), b"GF02")
        self.assertEqual(len(payloads), 8)
        for payload in payloads:
            length, = struct.unpack("<I", stream.read(4))
            self.assertEqual(stream.read(32), hashlib.sha256(payload).digest())
            self.assertEqual(stream.read(length), gzip.compress(payload, mtime=0))
        self.assertEqual(stream.read(), b"")

    def test_native_release_pins_recheck_cache(self):
        self.assertEqual(set(KITS), set(build.TARGETS))
        self.assertEqual(set(release_fire.SHA256), set(KITS))
        for target in tuple(release_fire.SHA256):
            filename, data, payloads = fixture(target)
            with self.subTest(target=target), \
                 mock.patch.dict(release_fire.SHA256, {target: hashlib.sha256(data).hexdigest()}), \
                 mock.patch.object(release_tui, "_open_download", return_value=io.BytesIO(data)) as download:
                relative = release_fire.prepare_bundle(self.root, target)
                self.assertEqual(relative, Path(".zig-cache/fire-kits-v0.0.3.11") / (target + ".bundle"))
                bundle = self.root / relative
                expected = bundle.read_bytes()
                self.assert_bundle(expected, payloads)
                bundle.write_bytes(b"stale")
                release_fire.prepare_bundle(self.root, target)
                self.assertEqual(bundle.read_bytes(), expected)
                bundle.with_name(filename).write_bytes(data + b"tampered")
                with self.assertRaisesRegex(RuntimeError, "failed SHA-256 verification"):
                    release_fire.prepare_bundle(self.root, target)
                download.assert_called_once_with(
                    "https://github.com/justrach/firelang/releases/download/v0.0.3.11/" + filename)

    @mock.patch.dict(release_fire.SHA256, {}, clear=True)
    def test_unpinned_releases_have_no_kit_or_download(self):
        with mock.patch.object(release_tui, "acquire_archive", side_effect=AssertionError("acquisition")):
            for target in KITS.keys() - release_fire.SHA256.keys():
                self.assertIsNone(release_fire.bundle_path(target))
                self.assertIsNone(release_fire.prepare_bundle(self.root, target))
                with mock.patch.object(sys, "argv", ["release_fire.py", target]), \
                     mock.patch.object(sys, "stderr", io.StringIO()) as err, self.assertRaises(SystemExit):
                    release_fire.main()
                self.assertIn("No pinned native Fire kit", err.getvalue())
            with self.assertRaisesRegex(ValueError, "Unsupported"):
                release_fire.prepare_bundle(self.root, "riscv64-linux")
        self.assertFalse(list(self.root.iterdir()))

    def test_local_cli_accepts_new_native_version_for_all_targets_offline(self):
        for target in KITS:
            filename, data, payloads = fixture(target, version="1.2.3-test")
            archive = self.root / filename
            archive.write_bytes(data)
            argv = ["release_fire.py", target, "--local-archive", str(archive)]
            with self.subTest(target=target), mock.patch.object(sys, "argv", argv), \
                 mock.patch.object(release_fire, "__file__", str(self.root / "scripts/release_fire.py")), \
                 mock.patch.object(release_tui, "acquire_archive", side_effect=AssertionError("acquisition")), \
                 mock.patch.object(sys, "stdout", io.StringIO()) as out:
                release_fire.main()
                relative = Path(out.getvalue().strip())
                self.assertEqual(relative, Path(".zig-cache/fire-kits-local") / (target + ".bundle"))
                self.assert_bundle((self.root / relative).read_bytes(), payloads)
                self.assertFalse((self.root / release_fire.CACHE).exists())

    def test_invalid_or_go_kits_leave_no_partial_bundle(self):
        cases = [({"omit": name}, "Missing.*" + name) for name in ("LICENSE", "VERSION", "SHA256SUMS")]
        cases += [({"extra": "LICENSE-Go.txt"}, "Unexpected.*LICENSE-Go"), ({"go": True}, "Go executable"),
                  ({"link": True}, "Invalid.*ffd"), ({"tamper": True}, "Invalid.*SHA256SUMS"),
                  ({"extra": "../fgrep"}, "Unexpected")]
        for target in ("x86_64-linux", "aarch64-windows"):
            for options, error in cases:
                filename, data, _ = fixture(target, **options)
                archive = self.root / filename
                archive.write_bytes(data)
                with self.subTest(target=target, options=options), self.assertRaisesRegex(RuntimeError, error):
                    release_fire.prepare_local_bundle(self.root, target, archive)
                self.assertFalse(list((self.root / ".zig-cache").rglob("*.*")))
            with self.assertRaisesRegex(RuntimeError, "Wrong Fire tools version or target"):
                filename, data, _ = fixture(target)
                archive.write_bytes(data)
                other = "aarch64-linux" if target.endswith("linux") else "x86_64-windows"
                release_fire.prepare_local_bundle(self.root, other, archive)

    def test_release_driver_declares_only_pinned_kits_for_stable_and_beta(self):
        for target in KITS:
            for version in ("1.2.3", "1.2.3-beta.1.1"):
                argv = ["build-release.py", "--target", target, "--version", version, "--nanocompile", "nano"]
                path = release_fire.bundle_path(target)
                with self.subTest(target=target, version=version), \
                     mock.patch.object(build, "ROOT", self.root), mock.patch.object(sys, "argv", argv), \
                     mock.patch.object(sys, "platform", "linux"), mock.patch.object(build, "fetch_dependencies"), \
                     mock.patch.object(release_tui, "prepare_bundle", return_value=release_tui.bundle_path(target)), \
                     mock.patch.object(release_fire, "prepare_bundle", return_value=path) as prepare, \
                     mock.patch.object(build.subprocess, "check_output", side_effect=[b"", '.lib_dir = "zig-lib"']), \
                     mock.patch.object(build.subprocess, "run") as run:
                    self.assertEqual(build.main(), 0)
                    prepare.assert_called_once_with(self.root, target)
                    task = json.loads(Path(run.call_args.args[0][-1]).read_text())["tasks"][0]
                    found = [arg for arg in task["command"] if arg.startswith("-Dfire-bundle")]
                    if path is None:
                        self.assertEqual(found, [])
                        self.assertFalse(any(p.endswith(".bundle") for p in task["inputs"]))
                    else:
                        self.assertIn(path.as_posix(), task["inputs"])
                        self.assertEqual(found, ["-Dfire-bundle=" + path.as_posix()])

    def test_contract_is_offline_and_rejects_wrong_target(self):
        with mock.patch.object(release_fire, "prepare_bundle", side_effect=AssertionError("acquisition")), \
             mock.patch.object(build, "ROOT", self.root), mock.patch.object(sys, "platform", "linux"), \
             mock.patch.object(build.subprocess, "check_output", side_effect=[b"", '.lib_dir = "zig-lib"']):
            plan, _ = build.contract("aarch64-linux", "test", Path("zig"))
            self.assertFalse(any(arg.startswith("-Dfire-bundle") for arg in plan["tasks"][0]["command"]))
            for target, path in [("x86_64-linux", release_fire.bundle_path("aarch64-macos")),
                                 ("aarch64-macos", Path(".zig-cache/fire-kits-local/aarch64-macos.bundle"))]:
                with self.assertRaisesRegex(ValueError, "Expected the pinned Fire tools"):
                    build.contract(target, "test", Path("zig"), fire_bundle=path)


if __name__ == "__main__":
    unittest.main()
