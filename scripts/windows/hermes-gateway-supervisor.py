"""Foreground, bounded gateway supervision for a newly created isolated profile.

Run with the prepared Agent's Python. No service/task installation or forced running-child stop.
"""
import argparse
from contextlib import contextmanager
import ctypes
from ctypes import wintypes
from datetime import datetime, timezone
import hashlib
import importlib.util
import json
import msvcrt
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import time
import uuid

import psutil

MAX_STARTS = 4
WINDOW_SECONDS = 900
RETRY_SECONDS = 3
STOP_SECONDS = 180
TERMINAL = {"stopped", "fatal_configuration", "retry_exhausted"}
SETTLED_UPDATES = {"accepted", "rolled_back"}


class _JobAccounting(ctypes.Structure):
    _fields_ = [(name, ctypes.c_longlong) for name in (
        "totalUserTime", "totalKernelTime", "periodUserTime", "periodKernelTime"
    )] + [(name, wintypes.DWORD) for name in (
        "pageFaults", "totalProcesses", "activeProcesses", "terminatedProcesses"
    )]


class ProcessJob:
    """Kernel exit barrier, without kill-on-close or breakaway permissions."""

    def __init__(self):
        kernel = ctypes.WinDLL("kernel32", use_last_error=True)
        self._create = kernel.CreateJobObjectW
        self._create.argtypes = [ctypes.c_void_p, wintypes.LPCWSTR]
        self._create.restype = wintypes.HANDLE
        self._assign = kernel.AssignProcessToJobObject
        self._assign.argtypes = [wintypes.HANDLE, wintypes.HANDLE]
        self._assign.restype = wintypes.BOOL
        self._query = kernel.QueryInformationJobObject
        self._query.argtypes = [wintypes.HANDLE, ctypes.c_int, ctypes.c_void_p,
                               wintypes.DWORD, ctypes.c_void_p]
        self._query.restype = wintypes.BOOL
        self._close = kernel.CloseHandle
        self._close.argtypes = [wintypes.HANDLE]
        self._close.restype = wintypes.BOOL
        self._resume = ctypes.WinDLL("ntdll").NtResumeProcess
        self._resume.argtypes = [wintypes.HANDLE]
        self._resume.restype = wintypes.LONG
        self.handle = self._create(None, None)
        if not self.handle:
            raise ctypes.WinError(ctypes.get_last_error())

    def start(self, command, **kwargs):
        # Bind before any child code can spawn an unobserved descendant.
        child = subprocess.Popen(command, creationflags=subprocess.CREATE_NO_WINDOW | 0x4, **kwargs)
        try:
            if not self._assign(self.handle, int(child._handle)):
                raise ctypes.WinError(ctypes.get_last_error())
            status = self._resume(int(child._handle))
            if status < 0:
                raise OSError(f"NtResumeProcess failed: 0x{status & 0xffffffff:08x}")
        except Exception:
            # Only this never-started suspended child may be discarded; use its original handle.
            child.kill()
            child.wait(timeout=10)
            raise
        return child

    def active_count(self):
        info = _JobAccounting()
        if not self._query(self.handle, 1, ctypes.byref(info), ctypes.sizeof(info), None):
            raise ctypes.WinError(ctypes.get_last_error())
        return info.activeProcesses

    def close(self):
        if self.handle:
            if not self._close(self.handle):
                raise ctypes.WinError(ctypes.get_last_error())
            self.handle = None


@contextmanager
def json_access(path):
    kernel = ctypes.WinDLL("kernel32", use_last_error=True)
    create = kernel.CreateMutexW
    create.argtypes = [ctypes.c_void_p, wintypes.BOOL, wintypes.LPCWSTR]
    create.restype = wintypes.HANDLE
    wait = kernel.WaitForSingleObject
    wait.argtypes = [wintypes.HANDLE, wintypes.DWORD]
    wait.restype = wintypes.DWORD
    release = kernel.ReleaseMutex
    release.argtypes = [wintypes.HANDLE]
    release.restype = wintypes.BOOL
    kernel.CloseHandle.argtypes = [wintypes.HANDLE]
    # Resolving the target opens it on Windows; resolve only its parent before taking the lock.
    name = hashlib.sha256(str(path.parent.resolve() / path.name).casefold().encode("utf-8")).hexdigest()
    handle = create(None, False, "Global\\DevSpaceGatewayJson-" + name)
    if not handle:
        raise ctypes.WinError(ctypes.get_last_error())
    acquired = False
    try:
        result = wait(handle, 5000)
        acquired = result in (0, 0x80)
        if result != 0:
            raise RuntimeError(f"JSON access lock unavailable or abandoned: {result}")
        yield
    finally:
        if acquired:
            release(handle)
        kernel.CloseHandle(handle)


def read(path):
    # Serialize readers and publishers across processes; an open Windows reader can prevent rename.
    with json_access(path):
        return json.loads(path.read_text(encoding="utf-8"))


def write(path, value):
    temp = path.with_name(path.name + "." + uuid.uuid4().hex + ".tmp")
    try:
        with temp.open("x", encoding="utf-8") as f:
            json.dump(value, f, indent=2)
            f.flush()
            os.fsync(f.fileno())
        with json_access(path):
            os.replace(temp, path)
    finally:
        temp.unlink(missing_ok=True)


def control_directory(home):
    return home.with_name("." + home.name + ".devspace-gateway")


@contextmanager
def ownership(home):
    control = plain_path(control_directory(home))
    # New profiles keep the lock outside the directory that an update exchanges.
    path = control / "owner.lock" if control.exists() else home / ".devspace-gateway.lock"
    with path.open("a+b") as lock:
        lock.seek(0)
        try:
            msvcrt.locking(lock.fileno(), msvcrt.LK_NBLCK, 1)
        except OSError as exc:
            raise RuntimeError("Another supervisor owns this profile") from exc
        try:
            yield
        finally:
            lock.seek(0)
            msvcrt.locking(lock.fileno(), msvcrt.LK_UNLCK, 1)


def prepared_source(root, revision):
    plain_path(root)
    head = subprocess.check_output(["git", "-C", str(root), "rev-parse", "HEAD"],
                                   text=True, creationflags=subprocess.CREATE_NO_WINDOW, timeout=30).strip()
    dirty = subprocess.check_output(["git", "-C", str(root), "status", "--porcelain", "--untracked-files=no"],
                                    text=True, creationflags=subprocess.CREATE_NO_WINDOW, timeout=30).strip()
    if head != revision or dirty:
        raise ValueError("Prepared source changed")


def prepared_runtime(prepared, *, require_interpreter=True):
    prepared = prepared.resolve(strict=True)
    receipt = read(prepared / "preparation.json")
    root = prepared / "payload"
    python = prepared / "runtime" / "Scripts" / "python.exe"
    if receipt["state"] != "prepared" or Path(receipt["python"]).resolve() != python or not python.is_file():
        raise ValueError("A completed PM preparation receipt is required")
    if require_interpreter and not os.path.samefile(sys.executable, python):
        raise ValueError("Use this prepared runtime's Python interpreter")
    for name in ("pyproject.toml", "uv.lock", "pm/lock.json"):
        if hashlib.sha256((root / name).read_bytes()).hexdigest() != receipt["inputHashes"][name]:
            raise ValueError("Prepared dependency inputs changed")
    prepared_source(root, receipt["revision"])
    return root, python


def prepared_pair(prepared):
    """Recheck the prepared pair before supplying paths to Tray; never start a service."""
    prepared = plain_path(prepared).resolve(strict=True)
    root, python = prepared_runtime(prepared, require_interpreter=False)
    receipt = read(prepared / "preparation.json")
    pair = receipt.get("pair", {})
    gpt = plain_path(prepared / "gpt-payload")
    executable = plain_path(prepared / "pair-runtime" / "Scripts" / "python.exe")
    agent_exe = plain_path(python.with_name("hermes.exe"))
    if (pair.get("state") != "verified" or pair.get("root") != str(gpt)
            or pair.get("python") != str(executable)
            or not executable.is_file() or not agent_exe.is_file() or not (gpt / "server.py").is_file()):
        raise ValueError("A verified pair with its original entry points is required")
    for path, expected in ((gpt / "pyproject.toml", pair["pyprojectSha256"]),
                           (prepared / "pair-input.txt", pair["inputSha256"]),
                           (prepared / "pair-requirements.txt", pair["requirementsSha256"])):
        if hashlib.sha256(plain_path(path).read_bytes()).hexdigest() != expected:
            raise ValueError("Paired dependency inputs changed")
    prepared_source(gpt, pair["revision"])
    # Use the preparation's package identity rules, including normalized-name duplicate rejection.
    spec = importlib.util.spec_from_file_location("preparation", Path(__file__).with_name("prepare-hermes-pm-candidate.py"))
    preparation = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(preparation)
    for interpreter, expected in ((python, receipt["runtime"]), (executable, pair["runtime"])):
        actual = json.loads(subprocess.check_output(
            [str(plain_path(interpreter)), "-I", "-B", "-X", "utf8", "-c", preparation.INVENTORY],
            text=True, encoding="utf-8", creationflags=subprocess.CREATE_NO_WINDOW, timeout=30))
        if (actual["python"] != expected["python"]
                or preparation.package_pins(actual) != preparation.package_pins(expected)):
            raise ValueError("Prepared runtime changed since verification")
    return {"hermesPython": str(executable), "hermesServer": str(gpt / "server.py"),
            "hermesWorkingDirectory": str(gpt), "hermesAgentWorkingDirectory": str(root),
            "hermesAgentExe": str(agent_exe)}


def plain_path(path):
    path = path.absolute()
    if path.drive.startswith("\\\\"):
        raise ValueError("Profile transactions require a local volume")
    for part in (path, *path.parents):
        try:
            info = part.lstat()
        except FileNotFoundError:
            continue
        if info.st_file_attributes & stat.FILE_ATTRIBUTE_REPARSE_POINT:
            raise ValueError(f"Reparse point is not supported: {part}")
    return path


def require_standalone_home(home):
    # Hermes GPT's normalize_hermes_data_root moves these layouts up one or
    # two levels. A directory exchange cannot restore the shared job records.
    if home.name.lower() == "hermes-agent" or home.parent.name.lower() == "profiles":
        raise ValueError("Hermes stores job-supervisor outside this profile. "
                         "Choose a standalone data directory before switching versions.")


def profile_inventory(home):
    """Fingerprint all streams and security; never follow links into another profile."""
    class StreamData(ctypes.Structure):
        _fields_ = [("size", ctypes.c_longlong), ("name", wintypes.WCHAR * 296)]

    kernel = ctypes.WinDLL("kernel32", use_last_error=True)
    attributes = kernel.GetFileAttributesW
    attributes.argtypes = [wintypes.LPCWSTR]
    attributes.restype = wintypes.DWORD
    first, following, close = kernel.FindFirstStreamW, kernel.FindNextStreamW, kernel.FindClose
    first.argtypes = [wintypes.LPCWSTR, ctypes.c_int, ctypes.c_void_p, wintypes.DWORD]
    first.restype = wintypes.HANDLE
    following.argtypes = [wintypes.HANDLE, ctypes.c_void_p]
    following.restype = wintypes.BOOL
    close.argtypes = [wintypes.HANDLE]
    close.restype = wintypes.BOOL
    security = ctypes.WinDLL("advapi32", use_last_error=True)
    get = security.GetFileSecurityW
    get.argtypes = [wintypes.LPCWSTR, wintypes.DWORD, ctypes.c_void_p, wintypes.DWORD,
                   ctypes.POINTER(wintypes.DWORD)]
    get.restype = wintypes.BOOL
    convert = security.ConvertSecurityDescriptorToStringSecurityDescriptorW
    convert.argtypes = [ctypes.c_void_p, wintypes.DWORD, wintypes.DWORD,
                       ctypes.POINTER(wintypes.LPWSTR), ctypes.c_void_p]
    convert.restype = wintypes.BOOL
    kernel.LocalFree.argtypes = [ctypes.c_void_p]
    kernel.LocalFree.restype = ctypes.c_void_p

    result = {}
    pending = [plain_path(home)]
    while pending:
        path = pending.pop()
        info = path.lstat()
        # lstat can expose transient NTFS-internal bits (CPython #126253); compare Win32 attributes.
        file_attributes = attributes(str(path))
        if file_attributes == 0xFFFFFFFF:
            raise ctypes.WinError(ctypes.get_last_error())
        if (info.st_file_attributes | file_attributes) & stat.FILE_ATTRIBUTE_REPARSE_POINT or (path.is_file() and info.st_nlink != 1):
            raise ValueError(f"Linked profile entry is not supported: {path}")
        size = wintypes.DWORD()
        get(str(path), 7, None, 0, ctypes.byref(size))
        descriptor = ctypes.create_string_buffer(size.value)
        if not get(str(path), 7, descriptor, size, ctypes.byref(size)):
            raise ctypes.WinError(ctypes.get_last_error())
        sddl = wintypes.LPWSTR()
        if not convert(descriptor, 1, 7, ctypes.byref(sddl), None):
            raise ctypes.WinError(ctypes.get_last_error())
        try:
            entry = {"security": sddl.value, "attributes": file_attributes,
                     "mtime": info.st_mtime_ns, "streams": {}}
        finally:
            kernel.LocalFree(sddl)
        data = StreamData()
        handle = first(str(path), 0, ctypes.byref(data), 0)
        if handle == wintypes.HANDLE(-1).value:
            if ctypes.get_last_error() != 38:  # ERROR_HANDLE_EOF: a directory without streams.
                raise ctypes.WinError(ctypes.get_last_error())
        else:
            try:
                while True:
                    with open(str(path) + data.name, "rb") as stream:
                        entry["streams"][data.name] = hashlib.file_digest(stream, "sha256").hexdigest()
                    if not following(handle, ctypes.byref(data)):
                        if ctypes.get_last_error() != 38:
                            raise ctypes.WinError(ctypes.get_last_error())
                        break
            finally:
                close(handle)
        result[str(path.relative_to(home))] = entry
        if path.is_dir():
            pending.extend(path.iterdir())
    return result


def stopped_profile(home, owner):
    state = read(home / ".devspace-gateway.json")
    if state.get("schema") != 2 or state.get("profileId") != owner["profileId"] or state.get("home") != str(home):
        raise ValueError("Profile transaction ownership mismatch")
    if state["phase"] not in TERMINAL or state.get("survivingChildren"):
        raise RuntimeError("Profile is not stopped; existing processes preserved")
    if state.get("runId") and state.get("jobActiveProcesses") != 0:
        raise RuntimeError("Previous process job has no verified empty exit barrier")
    for key in ("supervisor", "child", "gateway"):
        identity = state.get(key)
        if identity:
            try:
                p = psutil.Process(identity["pid"])
                if p.create_time() == identity["startTime"]:
                    try:
                        p.wait(timeout=0)
                    except psutil.TimeoutExpired as exc:
                        raise RuntimeError("Profile process is still alive; preserved") from exc
            except psutil.NoSuchProcess:
                pass
    if (home / "gateway.pid").exists():
        raise RuntimeError("Gateway PID record remains; no profile exchange authorized")
    return state


def replace_configuration(path, content, expected_current):
    """Copy metadata before a same-volume rename; retain the original backup."""
    path = plain_path(path)
    if not path.is_file() or path.stat().st_nlink != 1:
        raise ValueError("Configuration must be an existing unlinked file")
    temporary = path.with_name(path.name + "." + uuid.uuid4().hex + ".tmp")
    backup = temporary.with_suffix(".previous")
    before = profile_inventory(path)
    if path.read_bytes() != expected_current:
        raise ValueError("Configuration changed outside this update; preserved")
    for directory in (backup, temporary):
        directory.mkdir()
        with (directory / "copy.log").open("wb") as log:
            result = subprocess.run([str(Path(os.environ["SYSTEMROOT"]) / "System32" / "robocopy.exe"),
                                     str(path.parent), str(directory), path.name, "/COPY:DATSO",
                                     "/R:0", "/W:0", "/NP"], stdout=log, stderr=subprocess.STDOUT,
                                    creationflags=subprocess.CREATE_NO_WINDOW, timeout=30)
        if result.returncode < 0 or result.returncode >= 8:
            raise RuntimeError(f"Configuration copy failed ({result.returncode}); original retained")
        if profile_inventory(directory / path.name) != before:
            raise RuntimeError("Configuration copy metadata changed; original retained")
    replacement = temporary / path.name
    with replacement.open("r+b") as output:
        output.write(content)
        output.truncate()
        output.flush()
        os.fsync(output.fileno())
    expected = profile_inventory(replacement)
    if profile_inventory(path) != before or path.read_bytes() != expected_current:
        raise RuntimeError("Configuration changed during copy; original retained")
    # ReplaceFileW merges inherited ACEs; a same-volume rename preserves the copied descriptor.
    os.replace(replacement, path)
    if profile_inventory(path) != expected:
        raise RuntimeError("Published configuration metadata changed; launch remains blocked")


def configuration_snapshot(path, home, old_prepared, prepared):
    path = plain_path(path).resolve(strict=True)
    if (path.name != "devspace-watchdog.config.json" or path.stat().st_nlink != 1
            or any(path.is_relative_to(root) for root in (home, control_directory(home), old_prepared, prepared))):
        raise ValueError("Configuration must be separate from profile and prepared code")
    original = path.read_bytes()
    config = json.loads(original.decode("utf-8-sig"))
    if config.get("stateDir") != str(path.parent) or config.get("hermesHome") != str(home):
        raise ValueError("Configuration installation/profile identity mismatch")
    for key, value in prepared_pair(old_prepared).items():
        if config.get(key) != value:
            raise ValueError("Configuration does not select the current prepared pair")
    config.update(prepared_pair(prepared))
    candidate = json.dumps(config, indent=2).encode("utf-8")
    return {"path": str(path), "originalSha256": hashlib.sha256(original).hexdigest(),
            "candidateSha256": hashlib.sha256(candidate).hexdigest()}, original, candidate


def checked_configuration(record, folder):
    config = record.get("configuration")
    if not config:
        return None
    path = plain_path(Path(config["path"]))
    if (path.name != "devspace-watchdog.config.json" or not path.is_file()
            or path.stat().st_nlink != 1
            or any(path.is_relative_to(Path(root)) for root in
                   (record["home"], str(folder.parent), record["oldPrepared"], record["prepared"]))):
        raise ValueError("Configuration journal path is invalid")
    saved = {}
    for name, digest in (("original", "originalSha256"), ("candidate", "candidateSha256")):
        content = plain_path(folder / ("config-" + name + ".json")).read_bytes()
        if hashlib.sha256(content).hexdigest() != config[digest]:
            raise ValueError("Configuration backup changed")
        decoded = json.loads(content.decode("utf-8-sig"))
        if decoded.get("stateDir") != str(path.parent) or decoded.get("hermesHome") != record["home"]:
            raise ValueError("Configuration backup identity mismatch")
        saved[name] = content
    current = path.read_bytes()
    if record["phase"] in SETTLED_UPDATES:
        selected = "original" if record["phase"] == "rolled_back" else "candidate"
        expected = json.loads(saved[selected].decode("utf-8-sig"))
        actual = json.loads(current.decode("utf-8-sig"))
        for key in ("stateDir", "hermesHome", "hermesPython", "hermesServer", "hermesWorkingDirectory",
                    "hermesAgentWorkingDirectory", "hermesAgentExe"):
            if actual.get(key) != expected.get(key):
                raise ValueError("Configuration and selected profile disagree; launch blocked")
    elif current not in saved.values():
        raise ValueError("Configuration changed outside this update; preserved")
    return path, saved


@contextmanager
def configuration_commit(record, folder, selected=None):
    """Recheck after slow scans. Keep writers and renames out of the short commit."""
    if not record.get("configuration"):
        yield
        return
    path = plain_path(Path(record["configuration"]["path"]))
    kernel = ctypes.WinDLL("kernel32", use_last_error=True)
    create = kernel.CreateFileW
    create.argtypes = [wintypes.LPCWSTR, wintypes.DWORD, wintypes.DWORD, ctypes.c_void_p,
                       wintypes.DWORD, wintypes.DWORD, wintypes.HANDLE]
    create.restype = wintypes.HANDLE
    kernel.CloseHandle.argtypes = [wintypes.HANDLE]
    # GENERIC_READ, FILE_SHARE_READ, OPEN_EXISTING. Release before our own rename.
    handle = create(str(path), 0x80000000, 1, None, 3, 0, None)
    if handle == wintypes.HANDLE(-1).value:
        raise ctypes.WinError(ctypes.get_last_error())
    try:
        _, saved = checked_configuration(record, folder)
        if selected and path.read_bytes() != saved[selected]:
            raise ValueError("Configuration changed before committing the selected profile")
        yield
    finally:
        kernel.CloseHandle(handle)


def profile_update(home, action, prepared, config=None):
    """Offline switch/rollback for new managed profiles; retain every prior directory."""
    plain_path(home)
    if action in ("switch", "accept"):
        require_standalone_home(home)
    control = plain_path(control_directory(home))
    owner = read(control / "profile.json")
    if owner.get("home") != str(home) or not re.fullmatch(r"[0-9a-f]{32}", owner.get("profileId", "")):
        raise ValueError("Profile transaction owner is invalid")
    path = control / "update.json"
    with ownership(home), json_access(home / ".devspace-gateway.json"):
        previous = read(path) if path.exists() else None
        if action == "switch":
            if previous and previous["phase"] not in SETTLED_UPDATES:
                raise RuntimeError("Previous update requires accept or rollback")
            if previous and previous.get("configuration"):
                bound = Path(previous["configuration"]["path"])
                if config and config.resolve() != bound:
                    raise ValueError("Profile is bound to another Tray configuration")
                config = bound
            state = stopped_profile(home, owner)
            if prepared is None:
                raise ValueError("switch requires --prepared")
            prepared = prepared.resolve(strict=True)
            for runtime in (Path(state["prepared"]).resolve(strict=True), prepared):
                if runtime.is_relative_to(home) or home.is_relative_to(runtime):
                    raise ValueError("Prepared code and profile data must be separate")
                prepared_runtime(runtime, require_interpreter=False)
            if prepared == Path(state["prepared"]):
                raise ValueError("Candidate is already selected")
            configuration = configuration_snapshot(config, home, Path(state["prepared"]), prepared) if config else None
            before = profile_inventory(home)
            transaction = uuid.uuid4().hex
            folder = control / transaction
            folder.mkdir()
            record = {"id": transaction, "profileId": owner["profileId"], "home": str(home),
                      "phase": "copying", "oldPrepared": state["prepared"], "prepared": str(prepared)}
            if configuration:
                record["configuration"], original_config, candidate_config = configuration
                (folder / "config-original.json").write_bytes(original_config)
                (folder / "config-candidate.json").write_bytes(candidate_config)
            write(folder / "before.json", before)
            write(path, record)
            next_home = folder / "next"
            with (folder / "copy.log").open("wb") as log:
                result = subprocess.run([str(Path(os.environ["SYSTEMROOT"]) / "System32" / "robocopy.exe"),
                                         str(home), str(next_home), "/E", "/COPY:DATSO", "/DCOPY:DAT",
                                         "/XJ", "/R:0", "/W:0", "/NP"], stdout=log, stderr=subprocess.STDOUT,
                                        creationflags=subprocess.CREATE_NO_WINDOW, timeout=300)
            record["copyExitCode"] = result.returncode
            write(path, record)
            if result.returncode >= 8 or result.returncode < 0:
                raise RuntimeError(f"Profile copy failed ({result.returncode}); original retained")
            if profile_inventory(home) != before or profile_inventory(next_home) != before:
                raise RuntimeError("Profile copy or original metadata changed; original retained")
            next_state = dict(state, prepared=str(prepared))
            write(next_home / ".devspace-gateway.json", next_state)
            with configuration_commit(record, folder, "original"):
                record["phase"] = "exchanging"
                write(path, record)
                home.rename(folder / "previous")
                next_home.rename(home)
            if configuration:
                replace_configuration(Path(record["configuration"]["path"]), candidate_config, original_config)
            with configuration_commit(record, folder, "candidate"):
                record["phase"] = "trial"
                write(path, record)
            return record
        if not previous or previous["phase"] in SETTLED_UPDATES:
            raise RuntimeError("No pending profile update")
        record = previous
        if (record.get("profileId") != owner["profileId"] or record.get("home") != str(home)
                or not re.fullmatch(r"[0-9a-f]{32}", record.get("id", ""))
                or record.get("phase") not in {"copying", "exchanging", "trial", "restoring"}):
            raise ValueError("Update journal ownership mismatch")
        folder = plain_path(control / record["id"])
        backup = folder / "previous"
        before = read(folder / "before.json")
        configuration = checked_configuration(record, folder)
        if action == "accept":
            if record["phase"] != "trial":
                raise RuntimeError("Incomplete exchange cannot be accepted")
            state = stopped_profile(home, owner)
            if state["phase"] != "stopped":
                raise RuntimeError("Cannot accept a failed gateway trial; recover or roll back first")
            if state["prepared"] != record["prepared"] or profile_inventory(backup) != before:
                raise ValueError("Selected candidate or backup changed")
            trial = plain_path(Path(state["prepared"]))
            if configuration:
                if configuration[0].read_bytes() != configuration[1]["candidate"]:
                    raise ValueError("Configuration does not select the trial pair")
                selected = json.loads(configuration[1]["candidate"])
                if any(selected.get(k) != v for k, v in prepared_pair(trial).items()):
                    raise ValueError("Configuration does not select the trial pair")
            else:
                prepared_runtime(trial, require_interpreter=False)
            # Trial writes are expected. Recheck readability and link safety before
            # settling the journal, while an explicit rollback is still possible.
            profile_inventory(home)
            settled = "accepted"
        else:
            if record["phase"] == "copying" and "copyExitCode" not in record:
                raise RuntimeError("Interrupted copy has no exit proof; preserve for inspection")
            if backup.exists():
                if profile_inventory(backup) != before:
                    raise ValueError("Original profile changed; rollback blocked")
                move_trial = home.exists()
                if move_trial:
                    state = stopped_profile(home, owner)
                    if state["prepared"] != record["prepared"]:
                        raise ValueError("Candidate profile changed; rollback blocked")
                    profile_inventory(home)  # Validate links before moving the failed candidate.
                with configuration_commit(record, folder):
                    if move_trial:
                        record["phase"] = "restoring"
                        write(path, record)
                        home.rename(folder / "failed")
                    backup.rename(home)
            elif not home.exists() or profile_inventory(home) != before:
                raise ValueError("Original profile cannot be identified; rollback blocked")
            if configuration and configuration[0].read_bytes() != configuration[1]["original"]:
                replace_configuration(configuration[0], configuration[1]["original"], configuration[1]["candidate"])
            settled = "rolled_back"
        with configuration_commit(record, folder, "candidate" if action == "accept" else "original"):
            record["phase"] = settled
            write(path, record)
        return record


def isolated_environment(home):
    env = {k: v for k, v in os.environ.items()
           if k.upper() in {"PATH", "SYSTEMROOT", "WINDIR", "COMSPEC", "PATHEXT"}}
    for key in ("HOME", "USERPROFILE", "LOCALAPPDATA", "APPDATA", "HERMES_HOME",
                "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_CACHE_HOME", "TEMP", "TMP"):
        env[key] = str(home)
    env.update(HERMES_DISABLE_LAZY_INSTALLS="1", HERMES_GATEWAY_EXTERNAL_SUPERVISOR="1",
               GATEWAY_MULTIPLEX_PROFILES="false", PYTHONUTF8="1")
    return env


def process_alive(pid, start):
    try:
        process = psutil.Process(pid)
        if process.create_time() != start:
            return False
        # Windows may retain creation metadata after exit; check the process handle too.
        process.wait(timeout=0)
        return False
    except psutil.NoSuchProcess:
        return False
    except psutil.TimeoutExpired:
        return True


def check_runtime(home, state, gateway, query, revision):
    result = {"ready": False, "checkedAt": datetime.now(timezone.utc).isoformat(),
              "home": str(home), "prepared": state["prepared"], "revision": revision,
              "runId": state.get("runId"), "gateway": state.get("gateway")}
    if state["phase"] != "running" or not state.get("gateway") or not state.get("supervisor"):
        return dict(result, reason="Manager has not identified a running gateway")
    identity = state["gateway"]
    expected = {"pid": identity["pid"], "start_time": round(identity["startTime"] * 100),
                "hermes_home": str(home), "code_sha": revision}

    def same_processes():
        return (all(process_alive(state[k]["pid"], state[k]["startTime"]) for k in ("supervisor", "gateway"))
                and gateway.get_running_pid_identity_strict(home / "gateway.pid")
                == (identity["pid"], identity["startTime"]))

    if not same_processes():
        return dict(result, reason="Recorded process identity is no longer live")
    control = query(home, "identify", timeout=2)
    runtime = query(home, "status", timeout=2)
    if not (control and runtime
            and all(control.get(k) == v and runtime.get(k) == v for k, v in expected.items())
            and runtime.get("gateway_state") == "running"
            and runtime.get("answering_pid") == identity["pid"]):
        return dict(result, reason="Gateway did not confirm the expected fully started runtime")
    # A handoff, stop or version exchange during the queries invalidates the snapshot.
    current = read(home / ".devspace-gateway.json")
    keys = ("schema", "home", "profileId", "prepared", "runId", "phase", "supervisor", "gateway")
    stop = home / ".devspace-gateway-stop.json"
    if (any(current.get(k) != state.get(k) for k in keys) or not same_processes()
            or (stop.exists() and read(stop).get("runId") == state["runId"])):
        return dict(result, reason="Manager identity or lifecycle changed during readiness check")
    return dict(result, ready=True, checkedAt=datetime.now(timezone.utc).isoformat(),
                runtime={k: runtime[k] for k in (*expected, "gateway_state", "answering_pid")})


def supervise(home, state, gateway, command, env):
    """Only own children may receive the official graceful-stop marker."""
    state_path = home / ".devspace-gateway.json"
    control_path = home / ".devspace-gateway-stop.json"
    known = {}
    child = None
    job = None

    def save(phase, **details):
        state.update(phase=phase, updatedAt=datetime.now(timezone.utc).isoformat(), **details)
        write(state_path, state)

    def live_children():
        return [{"pid": pid, "startTime": started} for (pid, started), p in known.items() if p.is_running()]

    def identity():
        return gateway.get_running_pid_identity_strict(home / "gateway.pid")

    def exited_during_probe(child, exc):
        # The official probe checks the lock, then reads the exact process time.
        # Only a previously observed worker can disappear between those reads.
        record = state.get("gateway")
        if not record or (record["pid"], record["startTime"]) not in known:
            return False
        missing = exc.__cause__
        if isinstance(missing, psutil.NoSuchProcess):
            if missing.pid != record["pid"]:
                return False
        elif missing is not None or str(exc) not in {
            "gateway identity is not live", "gateway creation time is unavailable"
        }:
            return False
        try:
            child.wait(timeout=1)
        except subprocess.TimeoutExpired:
            return False
        return not psutil.pid_exists(record["pid"])

    if state["phase"] not in TERMINAL:
        raise RuntimeError("Previous supervisor did not finish; preserve it for inspection")
    if identity() is not None:
        raise RuntimeError("An existing gateway owns this profile")
    state.update(runId=uuid.uuid4().hex, supervisor={"pid": os.getpid(), "startTime": psutil.Process().create_time()})
    try:
        job = ProcessJob()
        control_path.unlink(missing_ok=True)
        while True:
            if control_path.exists() and read(control_path).get("runId") == state["runId"]:
                save("stopped")
                return 0
            state["starts"] = [t for t in state["starts"] if time.time() - t < WINDOW_SECONDS]
            if len(state["starts"]) >= MAX_STARTS:
                save("retry_exhausted")
                return 1
            state["starts"].append(time.time())
            # Persist intent before spawn: a manager crash must never authorize a second owner.
            save("starting", child=None, gateway=None, stopMarkerSent=False, error=None, exitCode=None,
                 survivingChildren=[], jobActiveProcesses=None)
            with (home / "supervised-gateway.log").open("a", encoding="utf-8") as log:
                child = job.start(command, cwd=home, env=env, stdin=subprocess.DEVNULL,
                                  stdout=log, stderr=subprocess.STDOUT)
                process = None
                try:
                    process = psutil.Process(child.pid)
                    known[(process.pid, process.create_time())] = process
                    save("starting", child={"pid": process.pid, "startTime": process.create_time()})
                except psutil.NoSuchProcess:
                    if child.poll() is None:
                        raise
                stopping_at = None
                while child.poll() is None:
                    # Polling supplies identity diagnostics; job accounting proves ordinary descendants exited.
                    try:
                        descendants = process.children(recursive=True)
                    except psutil.NoSuchProcess:
                        if child.poll() is None:
                            raise
                        break
                    for descendant in descendants:
                        try:
                            known[(descendant.pid, descendant.create_time())] = descendant
                        except psutil.NoSuchProcess:
                            pass
                    try:
                        current = identity()
                    except RuntimeError as exc:
                        if not exited_during_probe(child, exc):
                            raise
                        # Continue through the normal Job, lock and exit-code checks.
                        break
                    if current:
                        if current not in known or not known[current].is_running():
                            raise RuntimeError("Gateway identity is outside the owned child tree")
                        phase = "stopping" if stopping_at else "running"
                        record = {"pid": current[0], "startTime": current[1]}
                        if state["phase"] != phase or state.get("gateway") != record:
                            save(phase, gateway=record)
                    if control_path.exists() and read(control_path).get("runId") == state["runId"]:
                        if stopping_at is None:
                            stopping_at = time.monotonic()
                            save("stopping")
                        if current and not state.get("stopMarkerSent"):
                            if not gateway.write_planned_stop_marker(current[0]):
                                raise RuntimeError("Graceful stop marker could not be written")
                            save("stopping", stopMarkerSent=True)
                    if stopping_at and time.monotonic() - stopping_at > STOP_SECONDS:
                        raise RuntimeError("Graceful stop timed out; child preserved")
                    time.sleep(0.5)
                code = child.wait()
            # The venv launcher may have exited while its worker or descendants remain alive.
            survivors = live_children()
            active = job.active_count()
            if survivors or active:
                save("waiting_descendants", exitCode=code, jobActiveProcesses=active)
                remaining = STOP_SECONDS if stopping_at is None else max(
                    0, STOP_SECONDS - (time.monotonic() - stopping_at))
                deadline = time.monotonic() + remaining
                if survivors:
                    psutil.wait_procs([known[(p["pid"], p["startTime"])] for p in survivors], timeout=remaining)
                active = job.active_count()
                while active and time.monotonic() < deadline:
                    time.sleep(min(.1, max(0, deadline - time.monotonic())))
                    active = job.active_count()
                survivors = live_children()
            state["jobActiveProcesses"] = active
            if survivors or active or identity() is not None:
                raise RuntimeError(f"Child exited with surviving processes; preserved: {survivors}; job active: {active}")
            known.clear()
            save("exited", exitCode=code, child=None, gateway=None)
            if stopping_at or code == 0:
                save("stopped")
                return 0
            if code == 78:
                save("fatal_configuration")
                return 78
            # 75 is an explicit handoff; other nonzero exits are crashes. Both consume the budget.
            save("retry_wait")
            deadline = time.monotonic() + RETRY_SECONDS
            while time.monotonic() < deadline:
                if control_path.exists() and read(control_path).get("runId") == state["runId"]:
                    save("stopped")
                    return 0
                time.sleep(0.1)
            if identity() is not None:
                raise RuntimeError("An existing gateway claimed this profile during retry")
    except Exception as exc:
        save("attention_required", error=str(exc), survivingChildren=live_children())
        raise
    finally:
        if job is not None:
            job.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("init", "run", "stop", "status", "check", "switch", "rollback", "accept", "pair-config"))
    parser.add_argument("--home", required=True, type=Path)
    parser.add_argument("--prepared", type=Path)
    parser.add_argument("--config", type=Path, help="Quiesced Tray configuration to switch with the profile")
    args = parser.parse_args()
    home = plain_path(args.home).resolve()
    path = home / ".devspace-gateway.json"
    if args.config and args.action != "switch":
        parser.error("--config is only valid for switch; recovery uses the recorded configuration")
    if args.action in ("init", "pair-config"):
        require_standalone_home(home)
    if args.action == "pair-config":
        if not args.prepared:
            parser.error("pair-config requires --prepared")
        prepared = plain_path(args.prepared).resolve(strict=True)
        if prepared.is_relative_to(home) or home.is_relative_to(prepared):
            raise ValueError("Prepared code and profile data must be separate")
        print(json.dumps(dict(prepared_pair(prepared), hermesHome=str(home)), indent=2))
        return 0
    if args.action == "init":
        if not args.prepared:
            parser.error("init requires --prepared")
        if home.exists():
            raise FileExistsError(f"Profile already exists: {home}")
        prepared_runtime(args.prepared)
        prepared = args.prepared.resolve(strict=True)
        if prepared.is_relative_to(home) or home.is_relative_to(prepared):
            raise ValueError("Prepared code and profile data must be separate")
        control = plain_path(control_directory(home))
        control.mkdir()  # During an exchange the profile can be absent while its owner still exists.
        try:
            home.mkdir()
        except OSError:
            control.rmdir()
            raise
        owner = {"home": str(home), "profileId": uuid.uuid4().hex}
        write(control / "profile.json", owner)
        write(path, {"schema": 2, **owner, "prepared": str(args.prepared.resolve()),
                     "phase": "stopped", "starts": []})
        return 0
    if args.action in ("switch", "rollback", "accept"):
        print(json.dumps(profile_update(home, args.action, args.prepared, args.config), indent=2))
        return 0
    state = read(path)
    if state["schema"] not in (1, 2) or state["home"] != str(home):
        raise ValueError("Profile ownership record mismatch")
    if args.action == "status":
        print(json.dumps(state, indent=2))
        return 0
    if args.action == "check":
        if not args.prepared:
            parser.error("check requires --prepared for the expected runtime")
        if args.prepared.resolve(strict=True) != Path(state["prepared"]).resolve(strict=True):
            raise ValueError("Selected runtime differs from the expected preparation")
        if state["schema"] == 2:
            owner = read(plain_path(control_directory(home)) / "profile.json")
            if owner != {"home": str(home), "profileId": state["profileId"]}:
                raise ValueError("Profile transaction ownership mismatch")
        root, _ = prepared_runtime(args.prepared)
        env = isolated_environment(home)
        os.environ.clear()
        os.environ.update(env)
        sys.path.insert(0, str(root))
        from gateway import status
        from gateway.control_socket import query_gateway_control
        result = check_runtime(home, state, status, query_gateway_control,
                               read(args.prepared / "preparation.json")["revision"])
        print(json.dumps(result, indent=2))
        return 0 if result["ready"] else 1
    if args.action == "stop":
        if state["phase"] in TERMINAL:
            return 0
        owner = state["supervisor"]
        p = psutil.Process(owner["pid"])
        if p.create_time() != owner["startTime"] or not p.is_running():
            raise RuntimeError("Supervisor identity changed; no stop request sent")
        write(home / ".devspace-gateway-stop.json", {"runId": state["runId"]})
        return 0
    with ownership(home):
        # Re-read after obtaining the lock so a racing invocation cannot overwrite another owner.
        if state["schema"] == 2:
            owner = read(control_directory(home) / "profile.json")
            if owner != {"home": str(home), "profileId": state["profileId"]}:
                raise ValueError("Profile transaction ownership mismatch")
            journal = control_directory(home) / "update.json"
            if journal.exists():
                update = read(journal)
                if update["phase"] not in SETTLED_UPDATES | {"trial"}:
                    raise RuntimeError("Incomplete profile exchange; rollback before starting")
                if update.get("configuration"):
                    if (update.get("home") != str(home) or update.get("profileId") != state["profileId"]
                            or not re.fullmatch(r"[0-9a-f]{32}", update.get("id", ""))):
                        raise ValueError("Update journal ownership mismatch")
                    config_path, saved = checked_configuration(update, control_directory(home) / update["id"])
                    selected = "original" if update["phase"] == "rolled_back" else "candidate"
                    selected_prepared = update["oldPrepared"] if selected == "original" else update["prepared"]
                    if (state["prepared"] != selected_prepared
                            or update["phase"] == "trial" and config_path.read_bytes() != saved[selected]):
                        raise ValueError("Configuration and selected profile disagree; launch blocked")
            if read(path)["prepared"] != state["prepared"]:
                raise RuntimeError("Selected runtime changed while waiting for profile lock")
        root, python = prepared_runtime(Path(state["prepared"]))
        env = isolated_environment(home)
        os.environ.clear()
        os.environ.update(env)
        sys.path.insert(0, str(root))
        from gateway import status
        from hermes_cli._launchers import runtime_command
        # The official launcher also supplies the command shape used by strict identity checks.
        command = runtime_command(root, ["gateway", "run", "--external-supervisor"],
                                  python=python, home=home)
        return supervise(home, read(path), status, command, env)


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except Exception as exc:
        print(str(exc), file=sys.stderr)
        raise SystemExit(1)
