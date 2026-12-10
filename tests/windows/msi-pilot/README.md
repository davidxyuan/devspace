# Windows Installer transaction pilot

This pilot uses its own Windows Installer product family and install directory. The two unsigned packages contain the Tray guide, the pinned release manifest and a version marker. The installer owns these three files. The production updater, endpoint protection settings, services, scheduled tasks, authorization and Hermes data stay outside this package.

Build both versions on Windows with 64-bit CPython 3.10 through 3.12 and an unused output directory:

```text
python tests/windows/msi-pilot/build.py path-to-new-output-directory
```

The build uses the Windows-only Python `msilib` module. Python is a build dependency only. CPython 3.13 removed the module.

The **Tray MSI transaction pilot** workflow runs on a fresh Windows Server runner. It installs 1.0, writes an unowned settings file, and requests a controlled failure after 1.1 applies its file operations but before the transaction commits. It verifies the previous product registration, file contents and settings, then retries successfully, checks downgrade rejection and uninstalls. The failure action is a Windows Installer type 19 error message.

A successful run demonstrates Windows Installer file transactions. A production candidate still needs its own payload ownership and migration review, approved signing and deployment route, backups and TYO service-level acceptance.

To check a Windows Installer administrative image on a machine without registering the pilot, run `python tests/windows/msi-pilot/verify_image.py NEW_DIRECTORY --separate`. Each attempt writes to a fresh directory. Omit `--separate` to test an in-place image rollback. The verifier compares all image files, owners, groups and discretionary access rules and records the result in `image-result.json`. Exit code 2 flags changed security information or a skipped rollback operation in the installer log, even when the bytes match.

Each phase names the directory covered by `hashes` and `securityHashes` in `imageDirectory`. When the target is a separate directory, `stagedImage` records its files and security hashes, including any directories left after rollback. `verifiedPackage` identifies the image whose MSI product code and version were read back. On an interrupted upgrade this is the retained 1.0 image. On a successful retry it is the 1.1 image.
