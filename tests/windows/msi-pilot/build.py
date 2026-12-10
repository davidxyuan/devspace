"""Build two unsigned, data-only MSIs to exercise Windows Installer transactions.

Use 64-bit CPython 3.10-3.12 on Windows (msilib is a build-time dependency).
The pilot owns only the three explicitly listed files in a separate product.
"""
import argparse
import msilib
from msilib import schema, sequence
from pathlib import Path
from tempfile import TemporaryDirectory
import uuid


ROOT = Path(__file__).resolve().parents[3]
FAMILY = uuid.UUID("68417af8-fa66-4d5a-96f5-0ea8d63eef05")
NAME = "DevSpace Tray MSI Pilot"
VERSIONS = ("1.0.0", "1.1.0")
MANIFEST = ROOT / "scripts/windows/stack-release-manifest.json"
GUIDE = ROOT / "docs/windows-watchdog-tray.md"


def guid(key):
    return "{" + str(uuid.uuid5(FAMILY, key)).upper() + "}"


def build(folder, version):
    path = folder / f"tray-pilot-{version}.msi"
    if path.exists():
        raise FileExistsError(path)
    db = msilib.init_database(str(path), schema, NAME, guid(version), version, "DevSpace")
    family_code = "{" + str(FAMILY).upper() + "}"

    def add(table, *rows):
        msilib.add_data(db, table, rows)

    add("Property", ("ALLUSERS", "1"), ("UpgradeCode", family_code),
        ("SecureCustomProperties", "OLDERPILOT;NEWERPILOT"))
    add("Directory", ("TARGETDIR", None, "SourceDir"),
        ("ProgramFiles64Folder", "TARGETDIR", "."),
        ("PilotDirectory", "ProgramFiles64Folder", "DSPILOT|DevSpace Tray MSI Pilot"))
    add("Feature", ("Pilot", None, NAME, None, 1, 1, "PilotDirectory", 0))
    add("Upgrade", (family_code, None, version, None, 0, None, "OLDERPILOT"),
        (family_code, version, None, None, 2, None, "NEWERPILOT"))
    add("LaunchCondition", ("NOT NEWERPILOT", "A newer pilot is already installed."),
        ("VersionNT64", "The pilot requires 64-bit Windows."))

    actions = {name: (condition, order) for name, condition, order in sequence.InstallExecuteSequence}
    # Remove the old version inside the new transaction so Windows can roll it back.
    actions["RemoveExistingProducts"] = ("OLDERPILOT", 1510)
    actions["LaunchConditions"] = (None, 250)
    actions["InstallExecute"] = (None, 6500)
    required = [
        "FindRelatedProducts", "LaunchConditions", "ValidateProductID", "CostInitialize",
        "FileCost", "CostFinalize", "InstallValidate", "InstallInitialize",
        "RemoveExistingProducts", "ProcessComponents", "UnpublishFeatures", "RemoveFiles",
        "InstallFiles", "RegisterUser", "RegisterProduct", "PublishFeatures", "PublishProduct",
        "InstallExecute", "InstallFinalize",
    ]
    add("InstallExecuteSequence", *((name, *actions[name]) for name in required))
    add("AdminExecuteSequence", *sequence.AdminExecuteSequence)
    # Type 19 displays an error. This test hook executes no script or binary.
    if version == VERSIONS[1]:
        add("CustomAction", ("AbortPilotTest", 19, None, "Intentional pilot rollback test"))
        add("InstallExecuteSequence", ("AbortPilotTest", 'PILOTTESTFAIL="1" AND NOT Installed', 6550))
        add("AdminExecuteSequence", ("InstallExecute", None, 6500),
            ("AbortPilotTest", 'PILOTTESTFAIL="1"', 6550))

    with TemporaryDirectory() as tmp:
        marker = Path(tmp) / "version.txt"
        marker.write_bytes((version + "\n").encode("ascii"))
        files = [("Guide", GUIDE, "TRAY.MD|windows-watchdog-tray.md"),
                 ("ReleaseManifest", MANIFEST, "STACK.JSN|stack-release-manifest.json"),
                 ("Version", marker, "version.txt")]
        for index, (key, source, name) in enumerate(files, start=1):
            add("Component", (key, guid("file:" + key), "PilotDirectory", 256, None, key))
            add("FeatureComponents", ("Pilot", key))
            add("File", (key, key, name, source.stat().st_size, None, None, 512, index))
        cabinet = Path(tmp) / "payload.cab"
        msilib.FCICreate(str(cabinet), [(str(source), key) for key, source, _ in files])
        add("Media", (1, len(files), None, "#payload.cab", None, None))
        msilib.add_stream(db, "payload.cab", str(cabinet))
        db.Commit()
    db.Commit()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path, help="a new evidence directory")
    args = parser.parse_args()
    if not msilib.AMD64:
        parser.error("Use 64-bit x86 CPython.")
    args.output.mkdir(parents=True, exist_ok=False)
    for v in VERSIONS:
        build(args.output, v)
