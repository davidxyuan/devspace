"""Real Windows directory/SQLite transactions; no production profile or gateway."""
import contextlib
import ctypes
import importlib.util
import io
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import time
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

spec = importlib.util.spec_from_file_location("manager", Path(__file__).with_name("hermes-gateway-supervisor.py"))
manager = importlib.util.module_from_spec(spec)
spec.loader.exec_module(manager)


def cleanup_fixture(cleanup):
    """Allow pending Windows deletes to settle in this test's temporary directory."""
    for delay in (0.05, 0.1, 0.2, 0.4):
        try:
            return cleanup()
        except OSError as exc:
            if getattr(exc, "winerror", None) != 145:  # ERROR_DIR_NOT_EMPTY
                raise
            time.sleep(delay)
    cleanup()  # Surface a persistent failure to unittest.


class FixtureCleanupTests(unittest.TestCase):
    def test_transient_nonempty_directory_is_retried(self):
        cleanup = Mock(side_effect=[ctypes.WinError(145), None])
        cleanup_fixture(cleanup)
        self.assertEqual(cleanup.call_count, 2)

    def test_persistent_nonempty_directory_still_fails(self):
        cleanup = Mock(side_effect=ctypes.WinError(145))
        with self.assertRaises(OSError) as raised:
            cleanup_fixture(cleanup)
        self.assertEqual(raised.exception.winerror, 145)
        self.assertLessEqual(cleanup.call_count, 5)

    def test_access_denied_is_never_retried(self):
        cleanup = Mock(side_effect=ctypes.WinError(5))
        with self.assertRaises(PermissionError):
            cleanup_fixture(cleanup)
        cleanup.assert_called_once_with()


class ProfileTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="gateway-profile-")
        self.addCleanup(cleanup_fixture, self.temp.cleanup)
        self.base = Path(self.temp.name).resolve()
        self.home = self.base / "profile"
        self.old = self.base / "old-runtime"
        self.new = self.base / "new-runtime"
        self.old.mkdir()
        self.new.mkdir()
        self.runtime = patch.object(manager, "prepared_runtime", return_value=(self.new, Path(sys.executable)))
        self.validate_runtime = self.runtime.start()
        self.addCleanup(self.runtime.stop)
        self.call("init", "--prepared", str(self.old))
        (self.home / "config.yaml").write_text("model: old\n", encoding="utf-8")
        (self.home / "empty").mkdir()
        (self.home / "config.yaml:notes").write_text("alternate stream", encoding="utf-8")
        with contextlib.closing(sqlite3.connect(self.home / "state.db")) as db, db:
            db.execute("create table history(message text)")
            db.execute("insert into history values ('old conversation')")
        self.control = manager.control_directory(self.home)
        self.before = manager.profile_inventory(self.home)

    def call(self, action, *args):
        with patch.object(sys, "argv", ["manager", action, "--home", str(self.home), *args]), contextlib.redirect_stdout(io.StringIO()):
            return manager.main()

    def switch(self):
        self.call("switch", "--prepared", str(self.new))
        return manager.read(self.control / "update.json")

    def test_shared_operator_records_are_rejected_before_profile_creation_or_pairing(self):
        for relative in ("profiles/Alpha", "PrOfIlEs/Beta", "nested/Hermes-Agent"):
            self.home = self.base / relative
            self.home.parent.mkdir(parents=True, exist_ok=True)
            with self.subTest(home=relative), patch.object(manager, "prepared_pair", return_value={}) as pair:
                for action in ("pair-config", "init"):
                    with self.assertRaisesRegex(ValueError, "job-supervisor"):
                        self.call(action, "--prepared", str(self.new))
                pair.assert_not_called()
                self.assertFalse(self.home.exists())
                self.assertFalse(manager.control_directory(self.home).exists())

    def test_shared_job_root_blocks_switch_and_accept_but_keeps_legacy_rollback(self):
        self.home = self.base / "hermes-agent"
        control = manager.control_directory(self.home)
        self.home.mkdir()
        control.mkdir()
        owner = {"home": str(self.home), "profileId": "a" * 32}
        manager.write(control / "profile.json", owner)
        state = {"schema": 2, **owner, "prepared": str(self.old), "phase": "stopped", "starts": []}
        manager.write(self.home / ".devspace-gateway.json", state)
        shared = self.base / "job-supervisor" / "task.json"
        shared.parent.mkdir()
        shared.write_bytes(b"original")
        with self.assertRaisesRegex(ValueError, "job-supervisor"):
            self.call("switch", "--prepared", str(self.new))
        self.assertFalse((control / "update.json").exists())
        # A trial started with an older manager must still be recoverable.
        folder = control / ("b" * 32)
        folder.mkdir()
        manager.write(folder / "before.json", manager.profile_inventory(self.home))
        self.home.rename(folder / "previous")
        self.home.mkdir()
        manager.write(self.home / ".devspace-gateway.json", dict(state, prepared=str(self.new)))
        journal = dict(owner, id=folder.name, phase="trial", oldPrepared=str(self.old), prepared=str(self.new))
        manager.write(control / "update.json", journal)
        with self.assertRaisesRegex(ValueError, "job-supervisor"):
            self.call("accept")
        self.assertEqual(manager.read(control / "update.json"), journal)
        self.call("rollback")
        self.assertEqual(manager.read(self.home / ".devspace-gateway.json"), state)
        self.assertEqual(shared.read_bytes(), b"original")

    def test_standalone_home_below_a_named_profile_is_not_a_shared_root(self):
        self.home = self.base / "profiles" / "group" / "isolated"
        self.home.parent.mkdir(parents=True)
        self.call("init", "--prepared", str(self.old))
        self.call("switch", "--prepared", str(self.new))
        self.call("rollback")
        self.assertEqual(manager.read(self.home / ".devspace-gateway.json")["prepared"], str(self.old))

    def test_init_preserves_a_profile_created_while_claiming_ownership(self):
        self.home = self.base / "other-profile"
        control = manager.control_directory(self.home)
        mkdir = Path.mkdir
        def concurrent_mkdir(path, *args, **kwargs):
            mkdir(path, *args, **kwargs)
            if path == control:
                mkdir(self.home)
                (self.home / "keep").write_text("existing data")
        with patch.object(Path, "mkdir", concurrent_mkdir), self.assertRaises(FileExistsError):
            self.call("init", "--prepared", str(self.new))
        self.assertEqual([p.name for p in self.home.iterdir()], ["keep"])
        self.assertEqual((self.home / "keep").read_text(), "existing data")
        self.assertFalse(control.exists())

    def test_switch_then_full_rollback_restores_sqlite_streams_permissions_and_version(self):
        record = self.switch()
        self.assertEqual(record["phase"], "trial")
        self.assertEqual(manager.read(self.home / ".devspace-gateway.json")["prepared"], str(self.new))
        self.assertEqual((self.home / "config.yaml:notes").read_text(), "alternate stream")
        (self.home / "config.yaml").write_text("model: new\n")
        (self.home / "candidate-only").write_text("must not leak into restored profile")
        with contextlib.closing(sqlite3.connect(self.home / "state.db")) as db, db:
            db.execute("alter table history add column migration integer")
            db.execute("update history set message='changed', migration=1")
        self.assertEqual(self.call("rollback"), 0)
        self.assertEqual(manager.profile_inventory(self.home), self.before)
        self.assertFalse((self.home / "candidate-only").exists())
        with contextlib.closing(sqlite3.connect(self.home / "state.db")) as db:
            self.assertEqual(db.execute("select * from history").fetchall(), [("old conversation",)])
            self.assertEqual(db.execute("pragma integrity_check").fetchone(), ("ok",))
        self.assertTrue((self.control / record["id"] / "failed" / "candidate-only").exists())

    def test_failed_gateway_keeps_trial_open_for_rollback(self):
        self.switch()
        path = self.home / ".devspace-gateway.json"
        for failure in ("fatal_configuration", "retry_exhausted"):
            with self.subTest(failure=failure):
                manager.write(path, dict(manager.read(path), phase=failure))
                with self.assertRaisesRegex(RuntimeError, "failed gateway"):
                    self.call("accept")
                self.assertEqual(manager.read(self.control / "update.json")["phase"], "trial")
        self.call("rollback")
        self.assertEqual(manager.profile_inventory(self.home), self.before)

    @contextlib.contextmanager
    def open_with_sharing(self, path, share):
        kernel = ctypes.WinDLL("kernel32", use_last_error=True)
        create = kernel.CreateFileW
        create.argtypes = [ctypes.c_wchar_p, ctypes.c_ulong, ctypes.c_ulong, ctypes.c_void_p,
                           ctypes.c_ulong, ctypes.c_ulong, ctypes.c_void_p]
        create.restype = ctypes.c_void_p
        kernel.CloseHandle.argtypes = [ctypes.c_void_p]
        handle = create(str(path), 0x80000000, share, None, 3, 0, None)
        self.assertNotEqual(handle, ctypes.c_void_p(-1).value)
        try:
            yield
        finally:
            kernel.CloseHandle(handle)

    def test_unreadable_trial_data_does_not_close_rollback(self):
        self.switch()
        path = self.home / "job-supervisor" / "active.lock"
        path.parent.mkdir()
        path.write_bytes(b"x")
        with self.open_with_sharing(path, 0), self.assertRaises(PermissionError):
            self.call("accept")
        self.assertEqual(manager.read(self.control / "update.json")["phase"], "trial")
        self.call("rollback")
        self.assertEqual(manager.profile_inventory(self.home), self.before)

    def test_invalidated_runtime_keeps_rollback_open(self):
        self.switch()
        self.validate_runtime.side_effect = ValueError("Prepared dependency inputs changed")
        with self.assertRaisesRegex(ValueError, "dependency inputs"):
            self.call("accept")
        self.call("rollback")
        self.assertEqual(manager.profile_inventory(self.home), self.before)

    def test_invalidated_pair_keeps_bound_rollback_open(self):
        self.configuration()
        self.call("switch", "--prepared", str(self.new), "--config", str(self.config))
        manager.prepared_pair.side_effect = ValueError("Prepared runtime changed since verification")
        with self.assertRaisesRegex(ValueError, "runtime changed"):
            self.call("accept")
        self.call("rollback")
        self.assertEqual(self.config.read_bytes(), self.original_config)
        self.assertEqual(manager.profile_inventory(self.home), self.before)

    def test_accept_retains_backup_and_allows_a_later_switch(self):
        record = self.switch()
        self.call("accept")
        self.assertEqual(manager.profile_inventory(self.control / record["id"] / "previous"), self.before)
        self.assertEqual(manager.read(self.control / "update.json")["phase"], "accepted")
        self.call("switch", "--prepared", str(self.old))
        self.call("rollback")
        self.assertEqual(manager.read(self.home / ".devspace-gateway.json")["prepared"], str(self.new))

    def pair_config(self, prepared):
        return {"hermesPython": str(prepared / "python.exe"), "hermesServer": str(prepared / "server.py"),
                "hermesWorkingDirectory": str(prepared), "hermesAgentWorkingDirectory": str(prepared / "agent"),
                "hermesAgentExe": str(prepared / "agent.exe")}

    def configuration(self):
        install = self.base / "installation"
        install.mkdir()
        self.config = install / "devspace-watchdog.config.json"
        self.original_config = json.dumps(dict(self.pair_config(self.old), stateDir=str(install),
                                             hermesHome=str(self.home), custom={"keep": "資料"}), indent=4).encode("utf-8")
        self.config.write_bytes(self.original_config)
        Path(str(self.config) + ":notes").write_text("config stream")
        self.addCleanup(patch.stopall)
        patch.object(manager, "prepared_pair", side_effect=self.pair_config).start()

    def test_configuration_and_profile_switch_and_restore_together(self):
        self.configuration()
        security = manager.profile_inventory(self.config.parent)[self.config.name]["security"]
        self.call("switch", "--prepared", str(self.new), "--config", str(self.config))
        self.assertEqual(manager.read(self.config)["hermesWorkingDirectory"], str(self.new))
        self.assertEqual(manager.read(self.config)["custom"], {"keep": "資料"})
        self.assertEqual(manager.profile_inventory(self.config.parent)[self.config.name]["security"], security)
        self.call("rollback")
        self.assertEqual(self.config.read_bytes(), self.original_config)
        self.assertEqual(Path(str(self.config) + ":notes").read_text(), "config stream")
        self.assertEqual(manager.profile_inventory(self.config)["."]["security"], security)
        self.assertEqual(manager.profile_inventory(self.home), self.before)
        retained = list(self.config.parent.glob("*.previous/" + self.config.name))
        self.assertTrue(any(p.read_bytes() == self.original_config for p in retained))
        # Subsequent updates must retain the recorded configuration binding.
        self.switch()
        self.assertEqual(manager.read(self.config)["hermesWorkingDirectory"], str(self.new))
        self.call("accept")

    def test_configuration_copy_failure_preserves_original_metadata(self):
        self.configuration()
        before = manager.profile_inventory(self.config)
        with patch.object(manager.subprocess, "run", return_value=SimpleNamespace(returncode=8)):
            with self.assertRaisesRegex(RuntimeError, "Configuration copy failed"):
                manager.replace_configuration(self.config, b"candidate", self.original_config)
        self.assertEqual(manager.profile_inventory(self.config), before)

    def test_configuration_rename_failure_retains_original_and_backup(self):
        self.configuration()
        before = manager.profile_inventory(self.config)
        with patch.object(manager.os, "replace", side_effect=OSError("configuration occupied")):
            with self.assertRaisesRegex(OSError, "configuration occupied"):
                manager.replace_configuration(self.config, b"candidate", self.original_config)
        self.assertEqual(manager.profile_inventory(self.config), before)
        retained = list(self.config.parent.glob("*.previous/" + self.config.name))
        self.assertEqual(len(retained), 1)
        self.assertEqual(manager.profile_inventory(retained[0]), before)

    def test_wrong_configuration_is_rejected_before_profile_copy(self):
        self.configuration()
        config = json.loads(self.original_config)
        for key, value in (("hermesHome", str(self.base)), ("hermesPython", "unrelated"), ("stateDir", str(self.base))):
            with self.subTest(key=key):
                self.config.write_text(json.dumps(dict(config, **{key: value})))
                with self.assertRaises(ValueError):
                    self.call("switch", "--prepared", str(self.new), "--config", str(self.config))
                self.assertEqual(manager.profile_inventory(self.home), self.before)
                self.assertFalse((self.control / "update.json").exists())

    def test_configuration_publish_failure_can_restore_both(self):
        self.configuration()
        with patch.object(manager, "replace_configuration", side_effect=OSError("configuration locked")):
            with self.assertRaisesRegex(OSError, "configuration locked"):
                self.call("switch", "--prepared", str(self.new), "--config", str(self.config))
        self.assertEqual(manager.read(self.control / "update.json")["phase"], "exchanging")
        with self.assertRaisesRegex(RuntimeError, "Incomplete profile exchange"):
            self.call("run")
        self.call("rollback")
        self.assertEqual(self.config.read_bytes(), self.original_config)
        self.assertEqual(manager.profile_inventory(self.home), self.before)

    def test_exit_after_configuration_publish_stays_blocked_until_rollback(self):
        self.configuration()
        original = manager.replace_configuration
        def interrupt(path, content, expected_current):
            original(path, content, expected_current)
            raise SystemExit("after configuration publish")
        with patch.object(manager, "replace_configuration", side_effect=interrupt):
            with self.assertRaises(SystemExit):
                self.call("switch", "--prepared", str(self.new), "--config", str(self.config))
        self.assertEqual(manager.read(self.config)["hermesWorkingDirectory"], str(self.new))
        with self.assertRaisesRegex(RuntimeError, "Incomplete profile exchange"):
            self.call("run")
        self.call("rollback")
        self.assertEqual(self.config.read_bytes(), self.original_config)
        self.assertEqual(manager.profile_inventory(self.home), self.before)

    def test_exit_between_profile_moves_restores_bound_configuration(self):
        self.configuration()
        original = Path.rename
        def interrupt(path, target):
            original(path, target)
            raise SystemExit("after profile move")
        with patch.object(Path, "rename", interrupt):
            with self.assertRaises(SystemExit):
                self.call("switch", "--prepared", str(self.new), "--config", str(self.config))
        self.assertFalse(self.home.exists())
        with self.assertRaises(FileExistsError):
            self.call("init", "--prepared", str(self.new))
        self.assertFalse(self.home.exists(), "Initialization must leave the rollback destination free")
        self.call("rollback")
        self.assertEqual(self.config.read_bytes(), self.original_config)
        self.assertEqual(manager.profile_inventory(self.home), self.before)

    def test_configuration_restore_failure_never_releases_launch_barrier(self):
        self.configuration()
        self.call("switch", "--prepared", str(self.new), "--config", str(self.config))
        with patch.object(manager, "replace_configuration", side_effect=OSError("restore locked")):
            with self.assertRaisesRegex(OSError, "restore locked"):
                self.call("rollback")
        self.assertEqual(manager.read(self.control / "update.json")["phase"], "restoring")
        with self.assertRaisesRegex(RuntimeError, "Incomplete profile exchange"):
            self.call("run")
        self.call("rollback")
        self.assertEqual(self.config.read_bytes(), self.original_config)
        self.assertEqual(manager.profile_inventory(self.home), self.before)

    def test_external_configuration_change_blocks_rollback_without_overwriting_it(self):
        self.configuration()
        self.call("switch", "--prepared", str(self.new), "--config", str(self.config))
        self.config.write_text('{"unknown":"preserve"}')
        before = manager.profile_inventory(self.home)
        with self.assertRaisesRegex(ValueError, "changed outside"):
            self.call("rollback")
        self.assertEqual(self.config.read_text(), '{"unknown":"preserve"}')
        self.assertEqual(manager.profile_inventory(self.home), before)

    def test_user_edit_during_profile_scan_stops_both_decisions_before_moving_data(self):
        self.configuration()
        self.call("switch", "--prepared", str(self.new), "--config", str(self.config))
        candidate = self.config.read_bytes()
        inventory = manager.profile_inventory
        snapshot = inventory(self.home)
        def edit_during_scan(path):
            result = inventory(path)
            if path == self.home:
                self.config.write_bytes(b'{"user":"editing"}')
            return result
        for action in ("rollback", "accept"):
            with self.subTest(action=action), patch.object(manager, "profile_inventory", side_effect=edit_during_scan):
                self.config.write_bytes(candidate)
                with self.assertRaisesRegex(ValueError, "Configuration changed"):
                    self.call(action)
                self.assertEqual(self.config.read_bytes(), b'{"user":"editing"}')
                self.assertEqual(manager.read(self.control / "update.json")["phase"], "trial")
                self.assertEqual(inventory(self.home), snapshot)
        self.config.write_bytes(candidate)
        self.call("rollback")
        self.assertEqual(self.config.read_bytes(), self.original_config)

    def test_late_edit_after_profile_move_is_not_overwritten_by_rollback(self):
        self.configuration()
        self.call("switch", "--prepared", str(self.new), "--config", str(self.config))
        candidate = self.config.read_bytes()
        publish = manager.replace_configuration
        def edit_then_publish(*args):
            self.config.write_bytes(b'{"user":"late"}')
            publish(*args)
        with patch.object(manager, "replace_configuration", side_effect=edit_then_publish):
            with self.assertRaisesRegex(ValueError, "Configuration changed"):
                self.call("rollback")
        self.assertEqual(self.config.read_bytes(), b'{"user":"late"}')
        self.assertEqual(manager.read(self.control / "update.json")["phase"], "restoring")
        with self.assertRaisesRegex(RuntimeError, "Incomplete profile exchange"):
            self.call("run")
        self.config.write_bytes(candidate)
        self.call("rollback")
        self.assertEqual(self.config.read_bytes(), self.original_config)

    def test_edit_during_staging_cannot_be_replaced(self):
        self.configuration()
        inventory = manager.profile_inventory
        def edit_after_staging(path):
            result = inventory(path)
            if path.name == self.config.name and path.parent.suffix == ".tmp" and path.read_bytes() == b"candidate":
                self.config.write_bytes(b'{"user":"save"}')
            return result
        with patch.object(manager, "profile_inventory", side_effect=edit_after_staging):
            with self.assertRaisesRegex(RuntimeError, "Configuration changed"):
                manager.replace_configuration(self.config, b"candidate", self.original_config)
        self.assertEqual(self.config.read_bytes(), b'{"user":"save"}')

    def test_configuration_backup_corruption_blocks_profile_restore(self):
        self.configuration()
        self.call("switch", "--prepared", str(self.new), "--config", str(self.config))
        record = manager.read(self.control / "update.json")
        (self.control / record["id"] / "config-original.json").write_text("corrupt")
        before = manager.profile_inventory(self.home)
        with self.assertRaisesRegex(ValueError, "backup changed"):
            self.call("rollback")
        self.assertEqual(manager.profile_inventory(self.home), before)

    def test_configuration_writers_excluded_only_during_commits(self):
        self.configuration()
        publish = manager.write
        seen = []
        def verify_lock(path, record):
            if path == self.control / "update.json" and record["phase"] != "copying":
                seen.append(record["phase"])
                with self.assertRaises(PermissionError):
                    with self.config.open("r+b"):
                        pass
                with self.assertRaises(PermissionError) as blocked:
                    self.config.rename(self.config.with_suffix(".moved"))
                self.assertEqual(blocked.exception.winerror, 32)
                self.assertEqual(manager.read(self.config)["hermesHome"], str(self.home))
            publish(path, record)
        with patch.object(manager, "write", side_effect=verify_lock):
            self.call("switch", "--prepared", str(self.new), "--config", str(self.config))
            self.call("rollback")
            self.switch()
            self.call("accept")
        self.assertEqual(seen, ["exchanging", "trial", "restoring", "rolled_back",
                                "exchanging", "trial", "accepted"])
        with self.config.open("r+b"):
            pass

    def test_trial_configuration_must_match_before_accept_or_start(self):
        self.configuration()
        self.call("switch", "--prepared", str(self.new), "--config", str(self.config))
        self.config.write_bytes(self.original_config)
        with self.assertRaisesRegex(ValueError, "does not select the trial"):
            self.call("accept")
        self.validate_runtime.reset_mock()
        with self.assertRaisesRegex(ValueError, "selected profile disagree"):
            self.call("run")
        self.validate_runtime.assert_not_called()

    def test_bound_configuration_cannot_be_redirected_on_next_switch(self):
        self.configuration()
        self.call("switch", "--prepared", str(self.new), "--config", str(self.config))
        self.call("accept")
        with self.assertRaisesRegex(ValueError, "bound to another"):
            self.call("switch", "--prepared", str(self.old), "--config", str(self.base / "other.json"))
        record = manager.read(self.control / "update.json")
        manager.write(self.control / "update.json", dict(record, id="../outside"))
        with self.assertRaisesRegex(ValueError, "ownership mismatch"):
            self.call("run")

    def test_settled_update_allows_unrelated_settings_but_not_runtime_redirection(self):
        self.configuration()
        for action in ("accept", "rollback"):
            target = self.new if action == "accept" else self.old
            with self.subTest(action=action):
                self.call("switch", "--prepared", str(target), "--config", str(self.config))
                self.call(action)
                record = manager.read(self.control / "update.json")
                folder = self.control / record["id"]
                config = manager.read(self.config)
                manager.write(self.config, dict(config, custom={"changed": True}))
                manager.checked_configuration(record, folder)
                self.assertEqual(manager.read(self.config)["custom"], {"changed": True})
                manager.write(self.config, dict(config, hermesServer="unrelated"))
                with self.assertRaisesRegex(ValueError, "selected profile disagree"):
                    self.call("run")
                manager.write(self.config, config)

    @unittest.skipUnless(os.environ.get('GITHUB_ACTIONS') == 'true' and
                         os.environ.get('RUNNER_ENVIRONMENT') == 'github-hosted',
                         'Distinct file-owner fixture requires the disposable elevated Windows runner')
    def test_nondefault_file_owner_survives_switch_and_rollback(self):
        path = self.home / 'config.yaml'
        original = manager.profile_inventory(self.home)['config.yaml']['security']
        command = "$ErrorActionPreference='Stop'; $a=Get-Acl -LiteralPath $env:DEVSPACE_OWNER_FIXTURE; $a.SetOwner([Security.Principal.WindowsIdentity]::GetCurrent().User); Set-Acl -LiteralPath $env:DEVSPACE_OWNER_FIXTURE -AclObject $a"
        # Windows PowerShell must load its own modules, not pwsh's inherited module path.
        env = {key: value for key, value in os.environ.items() if key.upper() != 'PSMODULEPATH'}
        result = subprocess.run([str(Path(os.environ['SYSTEMROOT']) / 'System32/WindowsPowerShell/v1.0/powershell.exe'),
                                 '-NoLogo', '-NoProfile', '-Command', command], timeout=20,
                                env={**env, 'DEVSPACE_OWNER_FIXTURE': str(path)},
                                creationflags=subprocess.CREATE_NO_WINDOW, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.before = manager.profile_inventory(self.home)
        changed = self.before['config.yaml']['security']
        self.assertNotEqual(changed, original, 'Fixture must use an owner different from new files')
        self.switch()
        self.assertEqual(manager.profile_inventory(self.home)['config.yaml']['security'], changed)
        self.call('rollback')
        self.assertEqual(manager.profile_inventory(self.home), self.before)

    def test_second_switch_is_rejected_without_overwriting_pending_record(self):
        record = self.switch()
        with self.assertRaisesRegex(RuntimeError, "requires accept or rollback"):
            self.call("switch", "--prepared", str(self.old))
        self.assertEqual(manager.read(self.control / "update.json"), record)

    def test_incomplete_job_or_live_owner_blocks_exchange(self):
        path = self.home / ".devspace-gateway.json"
        initial = manager.read(path)
        process = manager.psutil.Process()
        for changes in ({"phase": "running"}, {"runId": "interrupted", "jobActiveProcesses": None},
                        {"supervisor": {"pid": process.pid, "startTime": process.create_time()}}):
            with self.subTest(changes=changes):
                manager.write(path, dict(initial, **changes))
                before = manager.profile_inventory(self.home)
                with self.assertRaises(RuntimeError):
                    self.switch()
                self.assertEqual(manager.profile_inventory(self.home), before)
                self.assertFalse((self.control / "update.json").exists())

    def test_old_profile_schema_is_not_silently_adopted(self):
        path = self.home / ".devspace-gateway.json"
        manager.write(path, dict(manager.read(path), schema=1))
        with self.assertRaisesRegex(ValueError, "ownership mismatch"):
            self.switch()

    def test_code_inside_profile_is_rejected(self):
        nested = self.home / "runtime"
        nested.mkdir()
        with self.assertRaisesRegex(ValueError, "must be separate"):
            self.call("switch", "--prepared", str(nested))
        self.assertFalse((self.control / "update.json").exists())

    def test_hardlinked_data_is_preserved_without_copying(self):
        external = self.base / "external"
        external.write_text("external data")
        os.link(external, self.home / "linked")
        with self.assertRaisesRegex(ValueError, "Linked profile"):
            self.switch()
        self.assertEqual(external.read_text(), "external data")
        self.assertFalse((self.control / "update.json").exists())

    def test_copy_failure_preserves_original_and_can_be_rolled_back(self):
        with patch.object(manager.subprocess, "run", return_value=subprocess.CompletedProcess([], 8)):
            with self.assertRaisesRegex(RuntimeError, "copy failed"):
                self.switch()
        self.assertEqual(manager.profile_inventory(self.home), self.before)
        self.call("rollback")
        self.assertEqual(manager.read(self.control / "update.json")["phase"], "rolled_back")

    def test_interrupted_copy_blocks_run_and_rollback_without_exit_proof(self):
        with patch.object(manager.subprocess, "run", side_effect=SystemExit("copy interrupted")):
            with self.assertRaises(SystemExit):
                self.switch()
        with self.assertRaisesRegex(RuntimeError, "no exit proof"):
            self.call("rollback")
        self.validate_runtime.reset_mock()
        with self.assertRaisesRegex(RuntimeError, "Incomplete profile exchange"):
            self.call("run")
        self.validate_runtime.assert_not_called()
        self.assertEqual(manager.profile_inventory(self.home), self.before)

    def test_real_worker_exit_between_renames_can_restore_the_original(self):
        code = """
import importlib.util, os, pathlib, sys
spec=importlib.util.spec_from_file_location('m', sys.argv[1])
m=importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
m.prepared_runtime=lambda *a, **kw: None
rename=pathlib.Path.rename
def interrupt(path, target):
    rename(path, target)
    os._exit(91)
pathlib.Path.rename=interrupt
m.profile_update(pathlib.Path(sys.argv[2]), 'switch', pathlib.Path(sys.argv[3]))
"""
        child = subprocess.run([sys.executable, "-I", "-B", "-c", code, manager.__file__, str(self.home), str(self.new)],
                               capture_output=True, text=True, timeout=30,
                               creationflags=subprocess.CREATE_NO_WINDOW)
        self.assertEqual(child.returncode, 91, child.stderr)
        self.assertFalse(self.home.exists())
        self.call("rollback")
        self.assertEqual(manager.profile_inventory(self.home), self.before)

    def test_sidecar_lock_remains_held_across_profile_rename(self):
        moved = self.base / "temporarily-moved"
        code = """
import importlib.util, pathlib, sys
spec=importlib.util.spec_from_file_location('m', sys.argv[1])
m=importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
with m.ownership(pathlib.Path(sys.argv[2])): pass
"""
        with manager.ownership(self.home):
            self.home.rename(moved)
            try:
                child = subprocess.run([sys.executable, "-I", "-B", "-c", code, manager.__file__, str(self.home)],
                                       capture_output=True, text=True, timeout=15,
                                       creationflags=subprocess.CREATE_NO_WINDOW)
                self.assertNotEqual(child.returncode, 0)
                self.assertIn("Another supervisor", child.stderr)
            finally:
                moved.rename(self.home)

    def test_interruption_after_each_exchange_move_is_recoverable(self):
        original = Path.rename
        for move_number in (1, 2):
            count = 0
            def crash(path, target):
                nonlocal count
                result = original(path, target)
                count += 1
                if count == move_number:
                    raise SystemExit("simulated interruption after rename")
                return result
            with self.subTest(move_number=move_number), patch.object(Path, "rename", crash):
                with self.assertRaisesRegex(SystemExit, "interruption"):
                    self.switch()
            self.call("rollback")
            self.assertEqual(manager.profile_inventory(self.home), self.before)

    def test_interruption_after_each_rollback_move_is_recoverable(self):
        original = Path.rename
        for move_number in (1, 2):
            self.switch()
            count = 0
            def crash(path, target):
                nonlocal count
                result = original(path, target)
                count += 1
                if count == move_number:
                    raise SystemExit("simulated interruption after rename")
                return result
            with self.subTest(move_number=move_number), patch.object(Path, "rename", crash):
                with self.assertRaises(SystemExit):
                    self.call("rollback")
            self.call("rollback")
            self.assertEqual(manager.profile_inventory(self.home), self.before)

    def test_unknown_or_changed_candidate_blocks_rollback(self):
        self.switch()
        path = self.home / ".devspace-gateway.json"
        manager.write(path, dict(manager.read(path), phase="attention_required"))
        with self.assertRaisesRegex(RuntimeError, "not stopped"):
            self.call("rollback")
        self.assertEqual(manager.read(path)["phase"], "attention_required")

    def test_original_tampering_blocks_rollback(self):
        record = self.switch()
        (self.control / record["id"] / "previous" / "config.yaml:notes").write_text("tampered")
        with self.assertRaisesRegex(ValueError, "Original profile changed"):
            self.call("rollback")
        self.assertEqual(manager.read(self.home / ".devspace-gateway.json")["prepared"], str(self.new))

    def test_ntfs_internal_directory_bit_does_not_change_inventory(self):
        original = Path.lstat

        def ntfs_stat(path, *args, **kwargs):
            info = original(path, *args, **kwargs)
            if not info.st_file_attributes & 16:
                return info
            return SimpleNamespace(st_file_attributes=info.st_file_attributes | 0x10000000,
                                   st_mode=info.st_mode, st_nlink=info.st_nlink,
                                   st_mtime_ns=info.st_mtime_ns)

        with patch.object(Path, "lstat", ntfs_stat):
            self.assertEqual(manager.profile_inventory(self.home), self.before)

    def test_changed_backup_attributes_block_rollback(self):
        record = self.switch()
        kernel = ctypes.WinDLL("kernel32", use_last_error=True)
        get, set_attributes = kernel.GetFileAttributesW, kernel.SetFileAttributesW
        get.argtypes = [ctypes.c_wchar_p]
        get.restype = ctypes.c_ulong
        set_attributes.argtypes = [ctypes.c_wchar_p, ctypes.c_ulong]
        set_attributes.restype = ctypes.c_int
        for name, bit in (("empty", 2), ("config.yaml", 1)):  # Hidden directory and read-only file.
            path = str(self.control / record["id"] / "previous" / name)
            before = get(path)
            with self.subTest(name=name):
                self.assertTrue(set_attributes(path, before | bit))
                try:
                    with self.assertRaisesRegex(ValueError, "Original profile changed"):
                        self.call("rollback")
                finally:
                    self.assertTrue(set_attributes(path, before))
        self.call("rollback")
        self.assertEqual(manager.profile_inventory(self.home), self.before)

    def test_open_nonsharing_file_blocks_exchange_and_preserves_original(self):
        # Share reads/writes but not delete, so copying can finish and rename must fail.
        with self.open_with_sharing(self.home / "config.yaml", 3):
            with self.assertRaises(OSError):
                self.switch()
            self.assertEqual(manager.profile_inventory(self.home), self.before)
        self.call("rollback")


if __name__ == "__main__":
    unittest.main()
