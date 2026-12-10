"""Exercise a real install transaction on a fresh GitHub-hosted Windows runner."""
import ctypes
import os
from pathlib import Path
import re
import subprocess
import tempfile

from build import GUIDE, MANIFEST, NAME, VERSIONS, build, guid
from file_state import snapshot


def state(version):
    query = ctypes.windll.msi.MsiQueryProductStateW
    query.argtypes = [ctypes.c_wchar_p]
    return query(guid(version))


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def run_test():
    require(os.environ.get("GITHUB_ACTIONS") == "true" and
            os.environ.get("PILOT_RUNNER_ENVIRONMENT") == "github-hosted",
            "This test installs a product. Run it on the disposable Windows CI runner.")
    first, next_version = VERSIONS
    product_dir = Path(os.environ["ProgramFiles"]) / NAME
    require(not product_dir.exists() and all(state(v) == -1 for v in VERSIONS),
            "The runner already contains a pilot installation.")
    output = Path(tempfile.mkdtemp(prefix="devspace-msi-", dir=os.environ["RUNNER_TEMP"]))
    for version in VERSIONS:
        build(output, version)
    user_file = product_dir / "user-settings.json"
    settings = b'{"profile":"pilot-user"}\n'

    def execute(label, operation, version, *properties, expected=0):
        log = output / f"{label}.log"
        result = subprocess.run(
            ["msiexec.exe", operation, str(output / f"tray-pilot-{version}.msi"),
             "/qn", "/norestart", "/l*v", str(log), *properties], check=False)
        raw = log.read_bytes()
        # Windows Installer can write ANSI or UTF-16 logs.
        encoding = "utf-16-le" if b"\x00" in raw[:100] else "mbcs"
        details = raw.decode(encoding, errors="replace")
        print(f"{label}: exit {result.returncode}", flush=True)
        if result.returncode != expected:
            for line in details.splitlines():
                if "error" in line.lower() or "Return value 3" in line:
                    print(line)
            raise RuntimeError(f"Expected {expected} for {label}")
        return details

    def verify_installed(version):
        for candidate in VERSIONS:
            expected = 5 if candidate == version else -1
            require(state(candidate) == expected, f"Wrong product registration for {candidate}")
        require((product_dir / "version.txt").read_bytes() == (version + "\n").encode(),
                "Installed version marker differs")
        for source in (GUIDE, MANIFEST):
            require((product_dir / source.name).read_bytes() == source.read_bytes(),
                    f"Installed bytes differ for {source.name}")
        require(user_file.read_bytes() == settings, "User settings changed")

    execute("install", "/i", first)
    with user_file.open("xb") as stream:
        stream.write(settings)
    verify_installed(first)
    original = snapshot(product_dir)
    log = execute("abort-upgrade", "/i", next_version, "PILOTTESTFAIL=1", expected=1603)
    abort_at = log.find("Intentional pilot rollback test")
    copy_at = log.find("Executing op: FileCopy(SourceName=version.txt")
    require(re.search(r"InstallExecute\. Return value 1\.", log) and
            0 <= copy_at < abort_at and "Executing op:" in log[abort_at:],
            "Missing evidence of execution followed by the deliberate error and rollback")
    verify_installed(first)
    require(snapshot(product_dir) == original, "Installed file contents or access rules changed on rollback")
    require("Error in rollback skipped." not in log, "Windows Installer reported a skipped rollback operation")
    print("Rollback restored the original product, payload and user settings")
    execute("upgrade", "/i", next_version)
    verify_installed(next_version)
    log = execute("downgrade", "/i", first, expected=1603)
    require("A newer pilot is already installed." in log, "Unexpected downgrade failure")
    verify_installed(next_version)
    execute("uninstall", "/x", next_version)
    require(all(state(v) == -1 for v in VERSIONS), "Pilot remains registered")
    require(set(product_dir.iterdir()) == {user_file} and user_file.read_bytes() == settings,
            "Uninstall failed to remove only the package-owned files")
    print("Upgrade, downgrade prevention and uninstall preserved user settings")


if __name__ == "__main__":
    run_test()
