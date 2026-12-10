"""Verify an administrative image without registering a product on this computer."""
import argparse
import json
import msilib
import subprocess
from pathlib import Path

from build import GUIDE, MANIFEST, NAME, VERSIONS, build, guid
from file_state import digest, snapshot
from verify import require, state


def check_image_package(directory, version):
    package = directory / f"tray-pilot-{version}.msi"
    db = msilib.OpenDatabase(str(package), msilib.MSIDBOPEN_READONLY)
    try:
        view = db.OpenView("SELECT `Property`, `Value` FROM `Property`")
        view.Execute(None)
        properties = {}
        while record := view.Fetch():
            properties[record.GetString(1)] = record.GetString(2)
        view.Close()
    finally:
        db.Close()
    require(properties.get("ProductVersion") == version and properties.get("ProductCode") == guid(version),
            f"Unexpected product or version in {package}")
    return {"file": package.name, "productVersion": properties["ProductVersion"],
            "productCode": properties["ProductCode"]}


def verify_images(output, stage_separately):
    output = output.resolve()
    output.mkdir(parents=True, exist_ok=False)
    image = output / "image"
    first, second = VERSIONS
    before = [state(v) for v in VERSIONS]
    require(before == [-1, -1], "Run in an environment without the pilot product")
    for version in VERSIONS:
        build(output, version)
    result = {}
    for label, version in (("baseline", first), ("interrupt", second), ("retry", second)):
        log = output / f"{label}.log"
        destination = output / label if stage_separately and label != "baseline" else image
        args = ["msiexec.exe", "/a", str(output / f"tray-pilot-{version}.msi"),
                f"TARGETDIR={destination}", "/qn", "/norestart", "/l*v", str(log)]
        if label == "interrupt":
            args.append("PILOTTESTFAIL=1")
        code = subprocess.run(args, check=False).returncode
        actions = log.read_bytes()
        encoding = "utf-16-le" if b"\x00" in actions[:100] else "mbcs"
        details = actions.decode(encoding, errors="replace")
        expected = 1603 if label == "interrupt" else 0
        require(code == expected, f"{label} returned {code}, see {log}")
        payload = image / NAME
        settings = payload / "user-settings.json"
        if label == "baseline":
            with settings.open("xb") as stream:
                stream.write(b'{"profile":"pilot-user"}\n')
        contents, security = snapshot(image)
        phase = result[label] = {"exitCode": code, "imageDirectory": image.name,
                                 "hashes": contents, "securityHashes": security,
                                 "targetDirectory": destination.name}
        if destination != image:
            staged_files, staged_security = snapshot(destination) if destination.exists() else ({}, {})
            phase["stagedImage"] = {"hashes": staged_files, "securityHashes": staged_security}
            require(contents == result["baseline"]["hashes"] and
                    security == result["baseline"]["securityHashes"], "Baseline staging image changed")
        if label == "interrupt":
            fail_at = details.find("Intentional pilot rollback test")
            copied_at = details.find("Executing op: FileCopy(SourceName=version.txt")
            require(0 <= copied_at < fail_at, "No file operation before deliberate failure")
            require("Executing op: FileRemove(" in details[fail_at:], "No rollback cleanup in log")
            if destination != image:
                require(not staged_files, f"Failed stage contains leftover files: {list(staged_files)}")
            require(contents == result["baseline"]["hashes"], "Administrative image was not restored")
            result[label]["securityRestored"] = security == result["baseline"]["securityHashes"]
            result[label]["rollbackWarnings"] = [
                line.strip() for line in details.splitlines() if "Error in rollback skipped." in line]
        marker = first if label == "interrupt" else version
        inspected = destination / NAME if label == "retry" else payload
        phase["verifiedPackage"] = {"directory": inspected.parent.name, **check_image_package(inspected.parent, marker)}
        require((inspected / "version.txt").read_text().strip() == marker, "Wrong version")
        for source in (GUIDE, MANIFEST):
            require(digest(inspected / source.name) == digest(source), f"{source.name} differs")
        require(settings.read_bytes() == b'{"profile":"pilot-user"}\n', "User data changed")
        require([state(v) for v in VERSIONS] == before, "Pilot registration changed")
        print(f"{label}: {code}, verified bytes for {marker}")
    result["registered"] = False
    result["separateStagingDirectories"] = stage_separately
    result["scope"] = "Windows Installer administrative image only"
    interrupted = result["interrupt"]
    result["cleanImageRollback"] = interrupted["securityRestored"] and not interrupted["rollbackWarnings"]
    (output / "image-result.json").write_text(json.dumps(result, indent=2) + "\n", encoding="utf-8")
    print(f'Image security restored: {interrupted["securityRestored"]}')
    print(f'Rollback warnings in MSI log: {len(interrupted["rollbackWarnings"])}')
    return result["cleanImageRollback"]


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path, help="new empty directory for images and logs")
    parser.add_argument("--separate", action="store_true", help="stage each attempt in a fresh directory")
    args = parser.parse_args()
    raise SystemExit(0 if verify_images(args.output, args.separate) else 2)
