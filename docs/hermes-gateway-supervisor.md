# Isolated Windows gateway supervisor candidate

This foreground manager is a validation candidate for official Hermes Agent's
`gateway run --external-supervisor` contract. It is not installed into Tray,
Task Scheduler or the live user profile. Existing gateway activation protections
remain in place. It requires a completed `prepare-hermes-pm-candidate.py` receipt
and that preparation's Python interpreter; dependency locks and tracked source
are checked before launch.

The preparation command also accepts `--gpt-source <checkout> --gpt-revision <full SHA>`.
It checks the GPT repository against `stack-release-manifest.json`, snapshots only
committed files, and keeps its data separate from the live user profile. It builds
a separate GPT dependency environment through the official PM while retaining all
frozen Agent dependency versions. GPT uses the explicit Agent source; the unrelated
`hermes-agent==0.0.0` index package is never requested.

The disposable Agent version, help and gateway help probes each have a 90-second
deadline inside the Python worker. A stall after the timer starts leaves a
traceback in the probe log and fails preparation. This timer does not cover
interpreter startup or dependency installation. Live services are unaffected.

Preparation resolves GPT additions once, saves every resulting version in
`pair-requirements.txt`, then rebuilds in a new environment and rejects any missing,
additional or changed package or a changed Python version. The rebuilt interpreter
must pass source-import validation and real readonly stdio MCP status/file-read
calls, including transport shutdown and disposable-profile cleanup. Both stdio
and loopback HTTP checks read the same two lines five times in one session.
The verifier changes a local disposable file before each call and checks the
returned lines. An error inside a successful MCP reply or stale contents fail
the check. The report records the number of verified reads. The receipt's
`pair` section and `pair-mcp.json` retain the evidence; failure keeps preparation
failed and activation ineligible. GitHub candidate validation always exercises this
pairing with the pinned GPT component before gateway lifecycle checks.

This verifies a version-pinned rebuild on the current platform, not a portable
offline bundle: package archives are not retained or hash-locked here. GPT runs from
the committed source snapshot rather than an installed wheel. Full PM activation,
profile migration/rollback and TYO deployment remain separate release gates.

Before Tray launches a prepared pair, `pair-config --prepared <directory> --home
<profile>` rechecks both tracked source commits, dependency-input hashes and the
installed Python/package inventories against the preparation receipt. It rejects
missing or redirected entry points and overlapping code/data paths, then returns
the exact GPT/Agent configuration paths. The package comparison uses the same
normalized-name rules as preparation. Inventory errors or timeouts stop the check;
it neither creates the profile nor starts/stops a service. The paired Windows
probe consumes these checked paths before calling Tray's launcher. This catches
changes since preparation, not concurrent tampering or replacement of the receipt,
and does not authorize installation or implement the complete update transaction.

Use a **new, standalone** profile directory such as `D:\HermesTests\trial`.
`init` refuses every existing directory, including empty ones. Avoid a directory
named `hermes-agent` or an immediate child of `profiles`. Hermes GPT stores
`job-supervisor` in a shared parent for those layouts, beyond the directory
saved and restored by the manager. The manager refuses to initialize, pair,
switch or accept them. For a trial already started by an older manager, stop
and rollback remain available. They leave shared records untouched. Verify
those records separately before relying on recovery.

Configure only that new profile's gateway adapters and credentials.
The manager clears inherited credentials and fixes its home paths to this profile.
It disables cross-profile multiplexing and lazy dependency installation.

```powershell
$python = 'D:\hermes-pm-candidate\runtime\Scripts\python.exe'
$manager = '.\scripts\windows\hermes-gateway-supervisor.py'
& $python -I -B $manager init --prepared D:\hermes-pm-candidate --home D:\hermes-gateway-new-test
# Configure the new profile, then run in a foreground terminal:
& $python -I -B $manager run --home D:\hermes-gateway-new-test
# From another terminal, request a graceful stop:
& $python -I -B $manager stop --home D:\hermes-gateway-new-test
& $python -I -B $manager status --home D:\hermes-gateway-new-test
# From the selected preparation's interpreter, check a live readiness snapshot:
& $python -I -B $manager check --prepared D:\hermes-pm-candidate --home D:\hermes-gateway-new-test
```

The profile contains `.devspace-gateway.json` and `supervised-gateway.log`.
`status` prints the last persisted record; it is not a live health assertion.
`check` requires the expected preparation and returns JSON with `ready` and exit
code 0 only when the selected source is unchanged, the same supervisor and gateway
PID/creation times are live, and official `identify`/`status` control replies agree
on the profile, code revision and fully started runtime. Each control query has a
two-second timeout. It rechecks ownership/lifecycle after querying and rejects a
pending stop, handoff or version change. An unready runtime returns exit code 1;
invalid ownership/preparation or a control error also fails closed. It never starts
or stops a gateway, accepts an update, or triggers rollback. This is a point-in-time
control-path check, not proof of adapter, HTTP, model or ChatGPT streaming health.
`stop` queues a request for the same supervisor PID and creation time. Completion
requires observing `stopped`, the manager's exit and the gateway's exit.

## Offline profile switch and rollback

New `init` profiles use schema 2 and a sibling `.<profile-name>.devspace-gateway`
control directory. Keep both directories together. Existing schema 1 profiles can
still run and stop, but cannot be switched by this transaction; there is no
automatic adoption or migration of an existing user's profile. Prepared code and
profile data must occupy separate directory trees on a local volume.

After a managed gateway and its supervisor have **both exited**, `switch` can
select another completed PM preparation. It requires a terminal state, no live
recorded process, a verified empty process Job after any run, and no remaining
gateway PID file. It does not stop a running gateway for the caller.

For a paired Tray configuration, `switch --config <installation>/devspace-watchdog.config.json`
also binds that existing file to the profile transaction. Before using this offline
primitive, the caller must quiesce **all** profile/configuration writers, including
GPT, Tray's control host and their launchers; the gateway exit check alone is not
that barrier. This command does not implement that lifecycle orchestration or
enable the production activation entry point.

The configuration must identify its own installation, this separate managed home,
and the currently verified Agent/GPT paths. The transaction verifies both prepared
pairs, saves the exact original configuration bytes, changes only their five path
fields, and publishes the configuration before entering `trial`. Subsequent
switches retain the binding. Rollback uses the recorded path and restores both the
complete profile and the original configuration before releasing the launch
barrier. An unknown configuration edit or damaged backup blocks rollback.
The manager rechecks the configuration after the profile scans. It allows
readers but excludes writers and renames during directory moves and journal
commits. It checks the expected bytes again just before publishing a staged
configuration. The file check and its replacement are separate operations.
Keep other configuration editors and service launchers closed throughout.

If the configuration changes during a scan, preserve the edit and both
profiles. Compare it with the original and candidate snapshots in the
transaction folder. Resolve the conflict before retrying. A failed restore
after the profile moves leaves launch blocked until rollback completes.
After accept/rollback completes, unrelated configuration settings may change;
the selected Agent/GPT paths, installation and profile identity must still agree.

Configuration publication uses the same metadata-preserving Robocopy operation
as profile copies. It checks streams, attributes, times and owner/group/DACL on
both a backup and a replacement before editing the replacement's main stream.
A same-volume rename publishes it without the inherited-ACL merging performed by
[ReplaceFileW](https://learn.microsoft.com/en-us/windows/win32/api/winbase/nf-winbase-replacefilew).
A `.previous` directory retains the original configuration beside each update,
in addition to the transaction's JSON copies; copy logs and staging directories
also remain. Preserve these private backups. Copy or replacement errors keep
launch blocked and can require manual recovery. This is not a power-loss atomic
transaction, concurrent-writer protection, or a claim to preserve every Windows
metadata field. The disposable four-stage integration probe launches GPT from
this same configuration after each switch and rollback.

```powershell
# Use the candidate preparation's interpreter. The profile must already be stopped.
& $candidatePython -I -B $manager switch --home $profile --prepared $candidatePrepared
& $candidatePython -I -B $manager run --home $profile
# Request stop from another terminal, then wait for the manager and gateway to exit.
& $candidatePython -I -B $manager stop --home $profile
# If validation failed, restore the complete original directory and version:
& $candidatePython -I -B $manager rollback --home $profile
# Or, after independent successful validation, retain the selected candidate:
# & $candidatePython -I -B $manager accept --home $profile
```

The switch copies the stopped profile, checks file streams, directory entries,
attributes, modification times and owner/group/DACL, then moves the original
directory into the transaction before placing the candidate at the original path.
It uses [Robocopy](https://learn.microsoft.com/en-us/windows-server/administration/windows-commands/robocopy)
with no retries and preserves data, attributes, times and security. Unsupported
links or metadata, copy failures and occupied files stop the exchange. Original
and candidate fingerprints must match before any directory is moved. Links into
external data and hard-linked files are rejected, not silently omitted.

Rollback restores the original directory rather than merging files. Candidate
changes, including new files and SQLite schema changes, remain separately in
`failed`, separate from the original profile. Only a stopped trial can be
accepted. A fatal configuration error or an exhausted retry budget leaves the
trial open for recovery or rollback. Before closing the journal, `accept`
rechecks the selected preparation, the configured pair when bound, and whether
all trial files can still be inventoried. Changes to trial data are expected.
If a job file is inaccessible, preserve both directories and the journal.
Restore read access through the normal owner or administrator first, then retry
validation or rollback. Acceptance retains the backup. It does not prove
runtime health or release readiness. No action deletes
the stored directories. Backups contain the profile's data and credentials and
must remain subject to its access permissions.

The sibling ownership lock survives directory exchanges. A durable journal blocks
launch while an exchange is incomplete. Explicit `rollback` can recover after
either directory move, including a terminated worker between moves. If the copy
worker has no recorded exit, recovery remains blocked because an orphaned copy
could still be reading/writing; inspect it rather than assuming it stopped. This
is not power-loss recovery or protection against unrelated external writers.
Callers must keep external applications from writing this isolated profile.

JSON readers and publishers share a short Windows mutex, including across
processes. This prevents a status reader's open handle from denying replacement
of the status file; lock timeouts or abandoned owners fail explicitly. It does
not override locks held by unrelated programs.

`hermes-gateway-profile.test.py` uses real disposable directories, SQLite and
Windows metadata, with prepared-runtime validation stubbed. The supervisor suite
also exercises concurrent status readers. These tests are not two real Hermes
versions performing an upgrade. Tray/GPT integration, automatic lifecycle and
health-based rollback, legacy mixed code/data adoption and TYO deployment remain
unimplemented or unverified; the existing Tray activation gates stay in place.

The ephemeral Windows candidate workflow additionally prepares two pinned official
Agent commits (v0.22.1 as baseline and v0.22.2 as the push candidate), each with the
same reviewed Windows patch and separately verified GPT dependencies/MCP calls.
Its real gateway probe requires the selected commit in both live control replies,
not just a successful HTTP response. It starts the baseline, switches the managed
profile to the candidate, exercises crash recovery and official update handoff,
then restores the entire original profile and starts the baseline again. A second
trial injects startup exit 78 and verifies another rollback and baseline start.
SQLite schema changes and alternate-stream changes are synthetic test mutations.
The probe asserts complete metadata/data restoration and empty process jobs;
per-stage logs and the structured report are retained. Only a completed passing
run is evidence, and its scope remains these new disposable profiles. The test
driver's rollback orchestration is not automatic rollback integrated into Tray.

- One OS-held lock permits one manager per profile. A pre-existing gateway or
  incomplete previous manager run blocks a launch without changing its record.
- Exit 0 stops. Exit 78 stops with a configuration failure. Exit 75 hands off to
  a replacement. Other nonzero exits retry, with at most four starts in 15 minutes;
  the budget persists across manager invocations.
- Stop requests use the official PID-and-start-time-bound planned-stop marker.
  The manager never force-kills running children. A stop exceeding 180 seconds is
  preserved for inspection instead of spawning a replacement.
- Launch uses the official `runtime_command` so the gateway's strict identity
  check recognizes its command line. The launcher is created suspended and bound
  through its original process handle to an unnamed Windows Job before any code
  executes. Assignment or resume failure discards only that never-started child
  and enters `attention_required`; it never launches an uncontained fallback.
- After launcher exit, `waiting_descendants` checks both observed PID/start
  identities and the Job's active-process count within the existing stop budget
  (180 seconds, or the remainder of an ongoing stop). Even a descendant missed
  between process-tree polls blocks success and replacement until it exits.
  A Job accounting failure also blocks success and replacement.
- A known worker can exit between the lock probe and the process creation-time
  lookup. For a missing-process result, the supervisor waits up to one second
  for the original launcher handle and checks that the worker PID is absent.
  The usual descendant, Job, lock and exit-code checks still apply. The
  supervisor checks ownership again after the retry delay. A new launch
  clears the prior exit code so an interrupted probe cannot report stale success.
- A gateway outside the observed child tree, ambiguous ownership or surviving
  descendants causes `attention_required`. That state blocks another run. The
  last record includes observed surviving identities and `jobActiveProcesses`
  (null when not yet measured), which can include children absent from the list.
- The Job does not enable kill-on-close or breakaway flags. Closing its handle
  preserves running children. Its exit accounting covers ordinary CreateProcess
  descendants, including nested Jobs; it is not a security boundary against
  processes launched by an outside broker or WMI. See Microsoft's
  [Job Objects](https://learn.microsoft.com/en-us/windows/win32/procthread/job-objects)
  and [Nested Jobs](https://learn.microsoft.com/en-us/windows/win32/procthread/nested-jobs).
  A crashed manager's anonymous Job cannot be reopened: its nonterminal record
  still blocks automatic adoption. Native manager-crash, login/reboot and
  production ownership validation remain required.

The Windows test script uses harmless real child processes plus a simulated
gateway identity/stop interface. It covers exit semantics, retry limits, locks,
stop races, surviving descendants and preservation of uncertain ownership.
It also forces polling to miss a live descendant and verifies that exit 0 cannot
report success and exit 75 cannot start a replacement. Binding/query failures
fail closed; a breakaway request cannot escape accounting; closing the Job after
an error preserves the running descendant.
These are not real gateway crash recovery, task/login/reboot, upgrade/rollback,
ChatGPT connection or 24-hour stability evidence.

On 2026-10-24, the manager suite passed 17 tests. A separate real Windows
loopback-only probe passed initial startup, an owned child self-exit with code 37,
automatic recovery, official `pause-for-update` acknowledgement and replacement,
and the official graceful-stop marker. Each ready state checked HTTP plus live
control-pipe PID/start/home/source identity. Independent post-run inspection found
all 47 observed process identities gone and port 5320 no longer listening.

This real probe used local Hermes commit
`7bfe8dcfb5ca0ecebbe61ac0f13ae03fd52f119f`, based on official v0.22.2
`d923a5eb487a17c0a68801bba9ef0f56c81040a8`. It is a patched candidate, not the
unmodified official release: the original Windows pipe dispatcher blocked the
gateway event loop while `pause-for-update` waited for that same loop. Dispatching
the handler off-loop fixes the deadlock without extending the client's two-second
timeout. Targeted canonical tests passed 5 tests, with 19 POSIX tests skipped;
all 12 `scripts/check` checks passed. The new prepared runtime retained the same
115 package versions and dependency inputs as the original prepared runtime.

Evidence is under
`C:\Users\david.yuan\Documents\Codex\2026-10-06\d\outputs`:
`hermes-gateway-supervisor-20261024-r6-real.json`, `-r6-cleanup.json`, and
`hermes-gateway-supervisor-20261024-completion.md`. Earlier failures remain saved.
Update handoff does not prove changing versions or rollback; VM, login/reboot,
production adoption, model/chat requests and long-run stability remain unverified.

```powershell
& $python -I -B scripts/windows/hermes-gateway-supervisor.test.py -v
```

The candidate preparation workflow runs this suite using the frozen prepared
runtime. The candidate workflow is published. [Run 40716862013](https://github.com/davidxyuan/devspace/actions/runs/40716862013)
passed on 2026-10-28: preparation, 17 supervisor tests, real gateway crash recovery,
official update handoff, and graceful stop with all 49 observed process identities
exited. This does not validate version switching, interactive login/reboot, or production deployment.

## Carrying the Windows fixes across upstream updates

`scripts/windows/patches/hermes-windows-control-pipe.patch` contains the tested
control-pipe change and its two regression tests. It also carries the changing-read
fix for the 0.22 Agent sources. The consecutive-read counter includes a process-local
hash of the returned text after redaction. This keeps loop detection for identical
reads and leaves file version checks, write baselines and path restrictions intact.
The patch is separate from the pinned 0.21.1 Agent, which already accounts for
changed results. The candidate workflow passes
it explicitly to `prepare-hermes-pm-candidate.py --patch`. Preparation applies it
only inside the new source snapshot, before PM builds dependencies. The input
checkout stays untouched. A conflict or an already applied patch stops the build;
review the upstream change and patch instead of skipping it automatically.

The receipt records `upstreamRevision`, the patched local `revision`, and
`patchSha256`; `candidate.patch` preserves the exact bytes used. The patched commit
is local provenance, not an official release commit. It is not promised to have
the same commit ID on repeated builds. Preparation still sets
`activationEligible=false`, and the current activation entry point also rejects
PM-owned candidate or configured current Agent roots before stopping services.

On 2026-10-25, real Git replay onto the pinned official base produced exactly the
same complete source tree as the 10/24 tested candidate; reapplying was rejected.
Nine preparation tests passed, including patch provenance and conflict rejection.
This is patch replay and fixture evidence, not a second frozen PM build or a
gateway/upgrade/rollback run. The workflow verifies preparation and manager
fixtures; a future upstream candidate still needs its Agent control-pipe tests
and real lifecycle validation before release.
