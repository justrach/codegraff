"""Offline tests for the release checks and submission layout."""

import hashlib
import io
import json
import tarfile
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import prepare

ELF = b"\x7fELF\x02\x01" + bytes(12) + b"\x3e\x00"
OPTIONS = (
    b"GRAFF_ROUTER_CONFIG GRAFF_ATIF_PATH GRAFF_REASONING_EFFORT "
    b"context_window max_output_tokens reasoning_effort_only"
)


class TestPrepare(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.archive = self.root / prepare.ASSET
        self.package(ELF + OPTIONS)

    def package(self, contents):
        with tarfile.open(self.archive, "w:gz") as tar:
            member = tarfile.TarInfo(prepare.BINARY)
            member.mode = 0o755
            member.size = len(contents)
            tar.addfile(member, io.BytesIO(contents))
        self.digest = hashlib.sha256(self.archive.read_bytes()).hexdigest()

    def test_template_uses_typed_limits_and_no_credentials(self):
        manifest = prepare.local_manifest()
        config = manifest["files"][0]
        self.assertEqual(config["path"], manifest["env"]["GRAFF_ROUTER_CONFIG"])
        self.assertEqual(config["content"]["env_key"], "<key_env>")
        for key in ("context_window", "max_output_tokens"):
            self.assertEqual(config["content"][key], f"<{key}>")
        self.assertNotIn(manifest["key_env"], manifest["env"])
        self.assertEqual(manifest["license"], "LicenseRef-Codegraff")
        self.assertIn("Covered Companies", " ".join(manifest["notes"]))

    def test_rehearsal_cannot_look_like_an_official_release(self):
        manifest = prepare.local_manifest("v1.2.3", self.archive)
        release = manifest["install"]["release"]
        self.assertEqual(release["sha256"], self.digest)
        self.assertTrue(release["url"].startswith("https://local.invalid/"))
        folder = prepare.stage(manifest, self.root)
        self.assertEqual(folder.name, "codegraff")
        self.assertEqual(
            {p.name for p in folder.iterdir()}, {"manifest.json", "logo.svg"}
        )
        self.assertEqual(json.loads((folder / "manifest.json").read_text()), manifest)
        self.assertTrue(0 < (folder / "logo.svg").stat().st_size <= 100_000)
        with self.assertRaises(FileExistsError):
            prepare.stage(manifest, self.root)

    @patch("prepare.urllib.request.urlopen")
    def test_invalid_and_unsupported_releases_never_download(self, urlopen):
        for tag in (
            "latest",
            "v0.302.74.115",
            "0.302.74",
            "v1.2.3-beta.2",
            "1.2/asset",
        ):
            with self.subTest(tag=tag), self.assertRaises(ValueError):
                prepare.release_manifest(tag)
        urlopen.assert_not_called()

    def release(self, **options):
        meta = dict(
            tag_name="v1.2.3.4",
            draft=False,
            prerelease=False,
            assets=[dict(name=prepare.ASSET, digest="sha256:" + self.digest)],
        )
        return io.BytesIO(json.dumps({**meta, **options}).encode())

    def checksums(self, digest):
        return io.BytesIO(f"{digest}  {prepare.ASSET}\n".encode())

    @patch("prepare.urllib.request.urlopen")
    def test_release_pins_the_archive_that_was_checked(self, urlopen):
        urlopen.side_effect = [
            self.release(),
            self.checksums(self.digest),
            io.BytesIO(self.archive.read_bytes()),
        ]
        manifest = prepare.release_manifest("1.2.3.4")
        self.assertEqual(manifest["version"], "1.2.3.4")
        release = manifest["install"]["release"]
        self.assertEqual(release["sha256"], self.digest)
        self.assertEqual(
            release["url"].replace("<version>", "1.2.3.4"), urlopen.call_args.args[0]
        )

    @patch("prepare.urllib.request.urlopen")
    def test_previews_mismatch_and_tampering_are_refused(self, urlopen):
        for responses in (
            [self.release(prerelease=True)],
            [self.release(draft=True)],
            [self.release(tag_name="v1.2.3.5")],
            [self.release(), self.checksums("a" * 64)],
            [self.release(), self.checksums(self.digest), io.BytesIO(b"bad download")],
        ):
            urlopen.side_effect = responses
            with self.assertRaises(ValueError):
                prepare.release_manifest("v1.2.3.4")

    def test_rejects_wrong_platform_or_missing_features(self):
        for contents in (b"MZ" + OPTIONS, ELF + b"legacy", ELF + OPTIONS[22:]):
            self.package(contents)
            with self.assertRaises(ValueError):
                prepare.local_manifest(archive=self.archive)


if __name__ == "__main__":
    unittest.main()
