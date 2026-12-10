"""Offline checks for pinned TUI acquisition and the release task contract."""
import hashlib
import importlib.util
import io
from pathlib import Path
import sys
import tempfile
import unittest
from unittest import mock
import urllib.request

import release_tui

spec = importlib.util.spec_from_file_location("release_build", Path(__file__).with_name("build-release.py"))
build = importlib.util.module_from_spec(spec)
spec.loader.exec_module(build)


class ReleaseTuiTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.target = "aarch64-macos"
        self.relative = release_tui.bundle_path(self.target)
        self.archive = self.root / self.relative
        self.fixture = b"opaque archive bytes"
        self.expected = hashlib.sha256(self.fixture).hexdigest()

    def test_exact_build_matrix_names(self):
        expected = {
            "aarch64-macos": "graff-tui-0.1.0-rebuild.1-macos-aarch64.tar.gz",
            "x86_64-macos": "graff-tui-0.1.0-rebuild.1-macos-x86_64.tar.gz",
            "x86_64-linux": "graff-tui-0.1.0-rebuild.1-linux-x86_64.tar.gz",
            "aarch64-linux": "graff-tui-0.1.0-rebuild.1-linux-aarch64.tar.gz",
        }
        self.assertEqual({target: release_tui.bundle_path(target).name for target in release_tui.SHA256}, expected)
        self.assertEqual(release_tui.RELEASE_URL,
                         "https://github.com/justrach/nanoui/releases/download/graff-tui-v0.1.0-rebuild.1/")

    def test_verified_download_then_cache_hit_and_tamper_rejection(self):
        with mock.patch.dict(release_tui.SHA256, {self.target: self.expected}), \
             mock.patch.object(release_tui, "_open_download", return_value=io.BytesIO(self.fixture)) as download:
            self.assertEqual(release_tui.prepare_bundle(self.root, self.target), self.relative)
            self.assertEqual(self.archive.read_bytes(), self.fixture)
            self.assertEqual(list(self.archive.parent.iterdir()), [self.archive])
            self.assertEqual(release_tui.prepare_bundle(self.root, self.target), self.relative)
            self.archive.write_bytes(self.fixture + b"tampered")
            with self.assertRaisesRegex(RuntimeError, "failed SHA-256 verification"):
                release_tui.prepare_bundle(self.root, self.target)
            download.assert_called_once_with(
                "https://github.com/justrach/nanoui/releases/download/graff-tui-v0.1.0-rebuild.1/"
                "graff-tui-0.1.0-rebuild.1-macos-aarch64.tar.gz")

    def test_invalid_download_leaves_no_archive_or_partial(self):
        for maximum, error in ((1024, "failed SHA-256 verification"), (2, "size limit")):
            with self.subTest(error=error), \
                 mock.patch.dict(release_tui.SHA256, {self.target: self.expected}), \
                 mock.patch.object(release_tui, "MAX_ARCHIVE_BYTES", maximum), \
                 mock.patch.object(release_tui, "_open_download", return_value=io.BytesIO(b"altered")):
                with self.assertRaisesRegex(RuntimeError, error):
                    release_tui.prepare_bundle(self.root, self.target)
                self.assertEqual(list(self.archive.parent.iterdir()), [])

    def test_non_regular_cache_entry_is_not_reused(self):
        self.archive.mkdir(parents=True)
        with mock.patch.object(release_tui, "_open_download", side_effect=AssertionError("network")):
            with self.assertRaisesRegex(RuntimeError, "not a regular file"):
                release_tui.prepare_bundle(self.root, self.target)

    def test_windows_and_invalid_targets_do_not_touch_cache_or_network(self):
        with mock.patch.object(release_tui, "_open_download", side_effect=AssertionError("network")):
            for target in ("x86_64-windows", "aarch64-windows"):
                self.assertIsNone(release_tui.prepare_bundle(self.root, target))
            with self.assertRaisesRegex(ValueError, "Unsupported release target"):
                release_tui.prepare_bundle(self.root, "riscv64-linux")
            self.assertEqual(list(self.root.iterdir()), [])

    def test_only_github_https_release_redirects_are_allowed(self):
        request = urllib.request.Request(release_tui.RELEASE_URL + self.archive.name)
        redirect = release_tui._ReleaseRedirect()
        destination = "https://release-assets.githubusercontent.com/fixture"
        self.assertEqual(redirect.redirect_request(request, None, 302, "Found", {}, destination).full_url, destination)
        for unsafe in ("http://release-assets.githubusercontent.com/fixture", "https://example.invalid/fixture"):
            with self.subTest(unsafe=unsafe), self.assertRaisesRegex(RuntimeError, "outside GitHub"):
                redirect.redirect_request(request, None, 302, "Found", {}, unsafe)

    def task(self, target, **kwargs):
        with mock.patch.object(build, "ROOT", self.root), \
             mock.patch.object(build.sys, "platform", "linux"), \
             mock.patch.object(build.platform, "machine", return_value="x86_64"), \
             mock.patch.object(build.subprocess, "check_output", side_effect=[b"", '.lib_dir = "zig-lib"']), \
             mock.patch.object(release_tui, "prepare_bundle", side_effect=AssertionError("unexpected acquisition")):
            contract, _ = build.contract(target, "0.1.0-fixture", Path("zig"), portable_host=True, **kwargs)
            return contract["tasks"][0]

    def test_opt_in_declares_the_exact_archive_as_a_portable_input(self):
        self.archive.parent.mkdir(parents=True)
        self.archive.write_bytes(self.fixture)
        with mock.patch.dict(release_tui.SHA256, {self.target: self.expected}), \
             mock.patch.object(release_tui, "_open_download", side_effect=AssertionError("network")):
            relative = release_tui.prepare_bundle(self.root, self.target)
        task = self.task(self.target, tui_bundle=relative)
        self.assertEqual(task["host_identity"], "platform")
        self.assertIn(relative.as_posix(), task["inputs"])
        self.assertNotIn(str(self.archive), task["inputs"])
        self.assertIn("-Dtui-bundle=" + relative.as_posix(), task["command"])

    def test_default_contract_is_offline_and_excludes_the_archive(self):
        self.archive.parent.mkdir(parents=True)
        self.archive.write_bytes(self.fixture)
        for target in (self.target, "x86_64-windows"):
            with self.subTest(target=target):
                task = self.task(target)
                self.assertFalse(any(part.startswith("-Dtui-bundle") for part in task["command"]))
                self.assertNotIn(self.relative.as_posix(), task["inputs"])

    def test_driver_rejects_an_unverified_cache_before_building(self):
        self.archive.parent.mkdir(parents=True)
        self.archive.write_bytes(b"wrong archive")
        output = io.StringIO()
        with mock.patch.object(build, "ROOT", self.root), \
             mock.patch.object(sys, "argv", ["build-release.py", "--target", self.target, "--version", "0.1.0-fixture"]), \
             mock.patch.object(sys, "stderr", output), \
             mock.patch.object(release_tui, "_open_download", side_effect=AssertionError("network")), \
             mock.patch.object(build, "fetch_dependencies", side_effect=AssertionError("unexpected build")), \
             self.assertRaises(SystemExit) as exit_state:
            build.main()
        self.assertEqual(exit_state.exception.code, 1)
        self.assertIn("failed SHA-256 verification", output.getvalue())

    def test_contract_refuses_wrong_archive_name_or_target(self):
        for target, path in ((self.target, self.relative.with_name("not-the-pinned-release.tar.gz")),
                             ("x86_64-linux", self.relative), ("x86_64-windows", self.relative)):
            with self.subTest(target=target), self.assertRaisesRegex(ValueError, "Expected the pinned graff-tui"):
                self.task(target, tui_bundle=path)


if __name__ == "__main__":
    unittest.main()
