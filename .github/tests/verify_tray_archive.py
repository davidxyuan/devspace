"""Read a OneClick ZIP as data. Never install it or grant release approval."""

import argparse
import hashlib
import io
import json
from pathlib import Path
import re
import stat
import subprocess
import zipfile


ROOT = Path(__file__).resolve().parents[2]
TRAY = (
    "watchdog-control-core.ps1", "stack-operation.ps1", "stack-host-management.ps1",
    "watchdog-install-transaction.ps1", "devspace-watchdog-tray.ps1",
    "devspace-watchdog-tray-ui.ps1", "devspace-watchdog-bootstrap.ps1",
    "devspace-control-center.html", "run-devspace-watchdog-tray-hidden.vbs",
    "uninstall-devspace-watchdog-tray.ps1", "restore-old-watchdog.ps1",
    "devspace-watchdog.ps1", "devspace-watchdog-legacy.ps1", "mcp-router.cjs",
    "update-installed-watchdog-runtime.ps1", "update-installed-watchdog-runtime.cjs",
    "stack-release-manifest.json",
    "install-devspace-stack.ps1", "install-devspace-stack.cmd",
    "devspace-stack-setup.cjs", "devspace-stack-setup.html", "stack-setup-apply.cjs", "stack-apply-parameters.ps1",
    "install-devspace-watchdog.ps1", "install-devspace-watchdog-tray.ps1",
)
MAX_BYTES = 64 * 1024 * 1024


def git(*args):
    return subprocess.check_output(["git", "--no-replace-objects", *args], cwd=ROOT)


def check_archive(data, sha256, commit, source_dir=None):
    if not re.fullmatch(r"[0-9a-f]{40}", commit):
        raise ValueError("Use a full, independently obtained Git commit ID")
    digest = hashlib.sha256(data).hexdigest()
    if digest != sha256.lower():
        raise ValueError("Unexpected ZIP SHA-256")
    if git("cat-file", "-t", commit).strip() != b"commit":
        raise ValueError("Not a Git commit")
    with zipfile.ZipFile(io.BytesIO(data)) as archive:
        files = []
        for entry in archive.infolist():
            name = entry.filename.removesuffix("/")
            if (entry.filename != entry.orig_filename or stat.S_ISLNK(entry.external_attr >> 16)
                    or "\\" in name or ":" in name
                    or any(not p or p.endswith((".", " ")) for p in name.split("/"))):
                raise ValueError("Ambiguous ZIP path or link")
            if not entry.is_dir():
                files.append(entry)
        names = {entry.filename for entry in files}
        if len({name.casefold() for name in names}) != len(files):
            raise ValueError("Duplicate ZIP entry")
        if sum(x.file_size for x in files) > MAX_BYTES:
            raise ValueError("Package too large for this check")
        manifest_bytes = archive.read("package/oneclick-payload.json")
        manifest = json.loads(manifest_bytes.decode("utf-8-sig"))
        if manifest["head"] != commit or manifest["dirty"] is not False:
            raise ValueError("Wrong package revision or dirty source")
        entries = {item["path"]: item["sha256"] for item in manifest["files"]}
        expected = {"package/" + name for name in entries}
        expected.update(("Install-DevSpace.cmd", "README.txt", "package/oneclick-payload.json"))
        if names != expected or len(entries) != len(manifest["files"]):
            raise ValueError("Package inventory differs from the manifest")
        # The builder generates this entry outside the payload manifest.
        if archive.read("Install-DevSpace.cmd") != b'@echo off\r\ncall "%~dp0package\\scripts\\windows\\install-devspace-stack.cmd" %*\r\n':
            raise ValueError("Unexpected installer launcher")
        for name, expected_hash in entries.items():
            actual = hashlib.sha256(archive.read("package/" + name)).hexdigest()
            if actual != expected_hash:
                raise ValueError(f"Package file hash mismatch: {name}")

        # Pin the source list here. A manifest inside the ZIP cannot attest to itself.
        matches = {}
        if source_dir is not None and not stat.S_ISDIR(source_dir.lstat().st_mode):
            raise ValueError("Expected an extracted scripts/windows directory")
        for name in TRAY:
            path = "scripts/windows/" + name
            source = git("cat-file", "blob", commit + ":" + path)
            packaged = archive.read("package/" + path)
            if packaged == source:
                matches[name] = "exact"
            elif b"\r" not in source and packaged == source.replace(b"\n", b"\r\n"):
                matches[name] = "Windows line endings"
            else:
                raise ValueError(f"Git source mismatch: {name}")
            if source_dir is not None:
                file = source_dir / name
                info = file.lstat()
                if not stat.S_ISREG(info.st_mode) or info.st_size != len(packaged):
                    raise ValueError(f"Extracted file mismatch: {name}")
                with file.open("rb") as stream:
                    if stream.read(len(packaged) + 1) != packaged:
                        raise ValueError(f"Extracted file mismatch: {name}")
    return {"commit": commit, "archiveSha256": digest, "manifestFiles": len(entries),
            "manifestSha256": hashlib.sha256(manifest_bytes).hexdigest(),
            "extractedFilesMatch": True if source_dir is not None else None,
            "sourceHashes": {name: entries["scripts/windows/" + name] for name in TRAY},
            "gitSourceMatches": matches, "scope": "content comparison only, no deployment authorization"}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("--commit", required=True, help="Full commit from a trusted checkout")
    parser.add_argument("--sha256", required=True, help="ZIP digest recorded separately at build time")
    parser.add_argument("--source-dir", type=Path, help="Compare extracted scripts/windows files with the ZIP")
    options = parser.parse_args()
    try:
        with options.archive.open("rb") as stream:
            data = stream.read(MAX_BYTES + 1)
        if len(data) > MAX_BYTES:
            raise ValueError("ZIP too large for this check")
        print(json.dumps(check_archive(data, options.sha256, options.commit, options.source_dir), indent=2))
    except (KeyError, ValueError, TypeError, OSError, zipfile.BadZipFile, subprocess.CalledProcessError) as error:
        parser.exit(1, f"Comparison failed: {error}\n")
