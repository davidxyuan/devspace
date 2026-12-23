"""Exercise the content check against Git objects and small in-memory ZIPs."""

import hashlib
import io
import json
from pathlib import Path
import tempfile
import unittest
import zipfile

from verify_tray_archive import TRAY, check_archive, git


class ArchiveCheck(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.commit = git("rev-parse", "HEAD").decode().strip()
        cls.source = {"scripts/windows/" + name: git("cat-file", "blob", cls.commit + ":scripts/windows/" + name)
                      for name in TRAY}

    def package(self, changes=None, extra=None,
                launcher=b'@echo off\r\ncall "%~dp0package\\scripts\\windows\\install-devspace-stack.cmd" %*\r\n'):
        files = {**self.source, **(changes or {})}
        manifest = {"head": self.commit, "dirty": False,
                    "files": [{"path": path, "sha256": hashlib.sha256(data).hexdigest()}
                              for path, data in files.items()]}
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w") as archive:
            archive.writestr("Install-DevSpace.cmd", launcher)
            archive.writestr("README.txt", "")
            archive.writestr("package/oneclick-payload.json", json.dumps(manifest))
            for path, data in files.items():
                archive.writestr("package/" + path, data)
            if extra:
                archive.writestr(extra, "unexpected")
        data = buf.getvalue()
        return data, hashlib.sha256(data).hexdigest(), self.commit

    def test_consistent(self):
        package = self.package()
        review = check_archive(*package)
        self.assertEqual(len(review["gitSourceMatches"]), 25)
        self.assertIn("devspace-stack-setup.html", review["gitSourceMatches"])
        with zipfile.ZipFile(io.BytesIO(package[0])) as archive:
            self.assertEqual(review["manifestSha256"], hashlib.sha256(archive.read("package/oneclick-payload.json")).hexdigest())

    def test_bootstrap_must_match_git_even_if_manifest_was_updated(self):
        with self.assertRaisesRegex(ValueError, "Git source mismatch"):
            check_archive(*self.package({"scripts/windows/install-devspace-stack.ps1": b"edited"}))

    def test_setup_form_must_match_git_even_if_manifest_was_updated(self):
        with self.assertRaisesRegex(ValueError, "Git source mismatch: devspace-stack-setup.html"):
            check_archive(*self.package({"scripts/windows/devspace-stack-setup.html": b"edited"}))

    def test_generated_launcher_must_match_even_with_fresh_zip_digest(self):
        with self.assertRaisesRegex(ValueError, "Unexpected installer launcher"):
            check_archive(*self.package(launcher=b"@echo off\r\n"))

    def test_verified_zip_must_also_match_extracted_files(self):
        package = self.package()
        with tempfile.TemporaryDirectory() as temp:
            source = Path(temp)
            for name, data in self.source.items():
                (source / Path(name).name).write_bytes(data)
            self.assertTrue(check_archive(*package, source)["extractedFilesMatch"])
            page = source / "devspace-stack-setup.html"
            page.write_bytes(b"edited after extraction")
            with self.assertRaisesRegex(ValueError, "Extracted file mismatch: devspace-stack-setup.html"):
                check_archive(*package, source)
            page.write_bytes(self.source["scripts/windows/devspace-stack-setup.html"])
            (source / "devspace-watchdog-tray.ps1").write_bytes(b"changed")
            with self.assertRaisesRegex(ValueError, "Extracted file mismatch"):
                check_archive(*package, source)

    def test_changed_file_and_updated_manifest(self):
        with self.assertRaisesRegex(ValueError, "Git source mismatch"):
            check_archive(*self.package({"scripts/windows/devspace-control-center.html": b"edited"}))

    def test_unlisted_file(self):
        with self.assertRaisesRegex(ValueError, "inventory"):
            check_archive(*self.package(extra="package/extra.txt"))

    def test_wrong_digest(self):
        data, digest, commit = self.package()
        with self.assertRaisesRegex(ValueError, "ZIP SHA-256"):
            check_archive(data + b"x", digest, commit)

    def test_ambiguous_path(self):
        with self.assertRaisesRegex(ValueError, "Ambiguous ZIP path"):
            check_archive(*self.package(extra="package/../README.txt"))

    def test_windows_zip_separators(self):
        data, _, commit = self.package()
        # Reproduce the raw entry names from Windows PowerShell 5.1 before zipfile normalizes them.
        data = data.replace(b"package/oneclick-payload.json", b"package\\oneclick-payload.json")
        with self.assertRaisesRegex(ValueError, "Ambiguous ZIP path"):
            check_archive(data, hashlib.sha256(data).hexdigest(), commit)

    def test_duplicate_case(self):
        with self.assertRaisesRegex(ValueError, "Duplicate ZIP entry"):
            check_archive(*self.package(extra="readme.txt"))


if __name__ == "__main__":
    unittest.main()
