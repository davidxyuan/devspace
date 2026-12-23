# Windows Watchdog Setup

> The persistent notification-area Watchdog and local Control Center are an
> opt-in successor to the every-minute poller. See
> [DevSpace Watchdog Tray and Control Center](windows-watchdog-tray.md). Existing
> installers keep the Scheduled Task unless `-InstallWatchdogTray` is supplied,
> and the Tray installer disables the old task only after readiness is proven.

Stack Setup and `install-devspace-watchdog.ps1 -InstallWatchdogTray` default to
the current Windows account and skip creating a legacy poller. Keep the default
`%USERPROFILE%\.devspace` directory. Setup stages packages under
`%LOCALAPPDATA%\DevSpaceStack` and uses an interactive, limited task for the
Tray supervisor. Each Windows account needs its own setup.

Setup reuses a compatible Node.js installation. For missing tools it requests
[WinGet user scope](https://learn.microsoft.com/en-us/windows/package-manager/winget/install)
and stops if that fails. It does not retry with a machine-wide install. If no
user package is available, use a compatible Node.js LTS (>=22.19, <27) on your
user PATH or in `%LOCALAPPDATA%\Programs\nodejs` before reopening Setup.
Existing update signature, device approval and rollback checks still apply.
An account that cannot register its own task or manage a previous system-wide
installation may be unable to finish setup.

Stack Setup shows **Checking Tray heartbeat** until two recent timestamps
advance for the same reported PID, start time and Windows session. A live PID
alone is insufficient. The local dashboard address must match the configured
loopback port. A stale, future or invalid heartbeat hides the address. If Setup
loses contact with its server, the page clears the last observation.
**Tray heartbeat active** describes the writer only. Verify the executable,
command line, start time, dashboard response and services separately before
release or recovery. The Setup indicator never authorizes a process change.

DevSpace includes Windows scripts that can deploy a hidden Scheduled Task
watchdog. The watchdog checks every minute that:

- `devspace serve` is listening on the configured local port
- optional `hermes-gpt` is listening and responds on its `/mcp` endpoint
- optional MCP router is listening when DevSpace and Hermes share one public URL
- the configured ngrok tunnel points at that local port
- duplicate, stopped, or unresponsive DevSpace and Hermes processes are cleaned up and restarted

The Scheduled Task launcher is selectable. See the illustrated
[Task Launcher Guide](windows-watchdog-task-launcher.md) or the
[繁體中文說明](windows-watchdog-task-launcher.zh-TW.md).

For a personal machine where you can grant administrator rights, this installs
both DevSpace and Hermes GPT behind one ngrok URL:

```powershell
powershell.exe -ExecutionPolicy Bypass -File .\scripts\windows\install-devspace-watchdog.ps1 `
  -Components DevSpace,Hermes `
  -AllowedRoots "D:\projects" `
  -PublicBaseUrl "https://your-stable-domain.ngrok-free.dev" `
  -InstallTools
```

Add `-FullAccess` only when you want this MCP stack to expose the whole
machine: DevSpace allows every visible filesystem drive root, and Hermes GPT
enables write, patch, terminal, session search, and memory write tools.

The resulting ChatGPT MCP URLs are:

```text
https://your-stable-domain.ngrok-free.dev/<machine>/devspace_chatgpt/mcp
https://your-stable-domain.ngrok-free.dev/<machine>/hermes_chatgpt/mcp
```

`<machine>` defaults to the Windows hostname, lowercased and URL-safe. Override
it with `-MachineName david` when the hostname is not the name you want to see
inside ChatGPT.

## New computer quick install

For a Traditional Chinese interactive command generator, open
[`windows-new-pc-install.zh-TW.html`](windows-new-pc-install.zh-TW.html) in a
browser. It generates the clone, install, verification, Cloud Endpoint policy,
and ChatGPT MCP values from the machine name and public URL you enter.

If Git is not installed yet, download this repository as a ZIP from GitHub,
extract it, open PowerShell in the extracted folder, and run one of these
commands. `-InstallTools` uses winget for missing Git, Node.js/npm, and Python.
ngrok is downloaded separately from the official latest-stable Windows x64
distribution and checked for the required `--url` and `--binding` flags.

For a direct ngrok Agent Endpoint:

```powershell
$env:NGROK_AUTHTOKEN = "paste-your-ngrok-token-here"

powershell.exe -ExecutionPolicy Bypass -File .\scripts\windows\install-devspace-watchdog.ps1 `
  -UserMode `
  -Components DevSpace,Hermes `
  -PublicBaseUrl "https://your-agent-endpoint.ngrok-free.dev" `
  -NgrokEndpointMode AgentEndpoint `
  -MachineName "$env:COMPUTERNAME" `
  -McpNameSuffix "$env:COMPUTERNAME" `
  -FullAccess `
  -InstallTools
```

For a shared public ngrok Cloud Endpoint with one internal endpoint per
computer:

```powershell
$env:NGROK_AUTHTOKEN = "paste-your-ngrok-token-here"

powershell.exe -ExecutionPolicy Bypass -File .\scripts\windows\install-devspace-watchdog.ps1 `
  -UserMode `
  -Components DevSpace,Hermes `
  -PublicBaseUrl "https://your-cloud-endpoint.ngrok-free.dev" `
  -NgrokEndpointMode CloudEndpoint `
  -NgrokAgentBaseUrl "https://${env:COMPUTERNAME}-devspace.internal" `
  -MachineName "$env:COMPUTERNAME" `
  -McpNameSuffix "$env:COMPUTERNAME" `
  -FullAccess `
  -InstallTools
```

Remove `-FullAccess` and pass `-AllowedRoots "D:\projects;C:\Users\you\code"`
when you want a narrow filesystem allowlist. Omit `-UserMode` when you want the
installer to request administrator permission and register the watchdog with the
highest run level.

Cloud Endpoint mode also writes a Traffic Policy file and a merge-rule file
under `%USERPROFILE%\.devspace`. Paste the full policy when this is the only
computer on the Cloud Endpoint, or merge the rule into the existing
`on_http_request:` list when several computers share one public URL.

For this TYO machine, the shortest Agent Endpoint install is:

```powershell
powershell.exe -ExecutionPolicy Bypass -File .\scripts\windows\install-devspace-chatgpt-tyo-agent.ps1
```

It installs the public URLs:

```text
https://shush-underuse-obnoxious.ngrok-free.dev/tyo/devspace_chatgpt/mcp
https://shush-underuse-obnoxious.ngrok-free.dev/tyo/hermes_chatgpt/mcp
```

Name the ChatGPT connectors `devspace_chatgpt_tyo` and
`hermes_chatgpt_tyo`.

The TYO Agent helper also keeps `/c02250073/...` as a route alias for existing
connector entries that were created before the machine was renamed to `tyo`.
For a different legacy hostname, pass:

```powershell
-RouteAliasMachineNames "old-machine-slug"
```

## ngrok endpoint modes

The installer supports two ngrok modes. `AgentEndpoint` is the default and is
the simpler mode to test first after corporate TLS/proxy restrictions are
removed.

### Mode 1: direct public Agent Endpoint

Use this when the public URL is created directly by the ngrok agent.

```powershell
powershell.exe -ExecutionPolicy Bypass -File .\scripts\windows\install-devspace-watchdog.ps1 `
  -UserMode `
  -Components DevSpace,Hermes `
  -AllowedRoots "$env:USERPROFILE\projects" `
  -PublicBaseUrl "https://your-agent-endpoint.ngrok-free.dev" `
  -NgrokEndpointMode AgentEndpoint
```

The watchdog starts ngrok like this:

```text
ngrok http http://127.0.0.1:8765 --url https://your-agent-endpoint.ngrok-free.dev --log stdout
```

The public MCP URLs are:

```text
https://your-agent-endpoint.ngrok-free.dev/<machine>/devspace_chatgpt/mcp
https://your-agent-endpoint.ngrok-free.dev/<machine>/hermes_chatgpt/mcp
```

For routed installs, the installer stores DevSpace's `publicBaseUrl` as the
DevSpace route base:

```text
https://your-agent-endpoint.ngrok-free.dev/<machine>/devspace_chatgpt
```

The ngrok agent still uses only the public origin as its `--url`:

```text
https://your-agent-endpoint.ngrok-free.dev
```

This split is required so DevSpace OAuth metadata points at the routed MCP URL
while ngrok registers a valid agent endpoint URL.

Before switching a routed DevSpace runtime, the updater starts the candidate on
loopback with a disposable profile and checks its OAuth challenge and protected
resource document using the configured path. If the candidate drops that path,
the update stops before shutting down the installed services.

### Mode 2: public Cloud Endpoint forwarded to internal Agent Endpoints

Use this when the public URL is a Cloud Endpoint managed in the ngrok dashboard.
Each local ngrok agent exposes only an internal endpoint, and the Cloud Endpoint
Traffic Policy forwards each machine path to the matching internal endpoint.
This is the mode to use when several computers must share one public Cloud
Endpoint at the same time.

For TYO, run:

```powershell
powershell.exe -ExecutionPolicy Bypass -File .\scripts\windows\install-devspace-chatgpt-tyo-cloud.ps1 `
  -PublicBaseUrl "https://your-cloud-endpoint.ngrok-free.dev"
```

The installer writes two Cloud Endpoint policy files:

```text
%USERPROFILE%\.devspace\ngrok-cloud-endpoint-tyo.policy.yml
%USERPROFILE%\.devspace\ngrok-cloud-endpoint-tyo.rule.yml
```

Use the `.policy.yml` file as the full Traffic Policy when this is the only
machine on the Cloud Endpoint. It looks like:

```yaml
on_http_request:
  - name: DevSpace tyo router
    expressions:
      - req.url.path.startsWith("/tyo/") || req.url.path.startsWith("/.well-known/oauth-authorization-server/tyo/") || req.url.path.startsWith("/.well-known/oauth-protected-resource/tyo/")
    actions:
      - type: forward-internal
        config:
          url: https://tyo-devspace.internal
          binding: internal
```

For another machine, run the same installer with a different `-MachineName`, then
copy that machine's `.rule.yml` content under the same `on_http_request:` list
in the Cloud Endpoint Traffic Policy. Do not paste a second `on_http_request:`
top-level key. Each machine keeps its own internal endpoint, so they can coexist.

To install or switch manually to Cloud Endpoint mode:

```powershell
powershell.exe -ExecutionPolicy Bypass -File .\scripts\windows\install-devspace-watchdog.ps1 `
  -UserMode `
  -Components DevSpace,Hermes `
  -AllowedRoots "$env:USERPROFILE\projects" `
  -PublicBaseUrl "https://your-cloud-endpoint.ngrok-free.dev" `
  -NgrokEndpointMode CloudEndpoint `
  -NgrokAgentBaseUrl "https://<machine>-devspace.internal" `
  -MachineName "<machine>" `
  -McpNameSuffix "<machine>"
```

The watchdog starts ngrok like this:

```text
ngrok http http://127.0.0.1:8765 --url https://<machine>-devspace.internal --binding internal --log stdout
```

The public MCP URLs still use the Cloud Endpoint:

```text
https://your-cloud-endpoint.ngrok-free.dev/<machine>/devspace_chatgpt/mcp
https://your-cloud-endpoint.ngrok-free.dev/<machine>/hermes_chatgpt/mcp
```

### Switching modes after install

When reusing Hermes GPT, Setup selects an explicit `-PythonPath` first, then
the interpreter configured for that checkout. It looks for an adjacent
`.venv` only when neither path is specified. Selecting a different checkout
does not inherit the earlier interpreter. A fresh install still creates
its own virtual environment using a compatible base Python.

Before upgrading, check `hermesWorkingDirectory`, `hermesServer` and
`hermesPython` in the installed watchdog configuration. Preserve any separate
Python environment with its source, settings and profile data. The legacy
tested-stack upgrader restores only the selected checkout's local `.venv`
and expects its `server.py`. It rejects a different pairing before probing
Python or stopping services. Keep the existing paths intact until you have
verified the replacement and its rollback in isolation.

To switch back to a direct public Agent Endpoint:

```powershell
powershell.exe -ExecutionPolicy Bypass -File .\scripts\windows\install-devspace-watchdog.ps1 `
  -UserMode `
  -Components DevSpace,Hermes `
  -PublicBaseUrl "https://your-agent-endpoint.ngrok-free.dev" `
  -NgrokEndpointMode AgentEndpoint `
  -MachineName "tyo" `
  -McpNameSuffix "tyo" `
  -SkipNpmInstall `
  -SkipHermesInstall `
  -SkipHermesAgentInstall
```

It is also safe to rerun this command after `config.json` already contains a
routed DevSpace URL such as
`https://host/<machine>/devspace_chatgpt`; the installer derives the ngrok
Agent Endpoint URL from the origin and will not pass the path to `ngrok --url`.

To switch to a Cloud Endpoint plus internal endpoint:

```powershell
powershell.exe -ExecutionPolicy Bypass -File .\scripts\windows\install-devspace-watchdog.ps1 `
  -UserMode `
  -Components DevSpace,Hermes `
  -PublicBaseUrl "https://your-cloud-endpoint.ngrok-free.dev" `
  -NgrokEndpointMode CloudEndpoint `
  -NgrokAgentBaseUrl "https://<machine>-devspace.internal" `
  -MachineName "<machine>" `
  -McpNameSuffix "<machine>" `
  -SkipNpmInstall `
  -SkipHermesInstall `
  -SkipHermesAgentInstall
```

After switching, force one watchdog run:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass `
  -File "$env:USERPROFILE\.devspace\devspace-watchdog.ps1" `
  -Once `
  -ConfigPath "$env:USERPROFILE\.devspace\devspace-watchdog.config.json"
```

### Manual verification

Check the local router:

```powershell
Invoke-RestMethod http://127.0.0.1:8765/__router/status
```

Check the local ngrok agent API:

```powershell
Invoke-RestMethod http://127.0.0.1:4040/api/tunnels
```

Check public routing after ngrok connects:

```powershell
Invoke-WebRequest `
  -Method Post `
  -ContentType "application/json" `
  -Body "{}" `
  "https://<public-base-url>/<machine>/devspace_chatgpt/mcp"
```

A `401` response from `devspace_chatgpt` means the request reached DevSpace but
did not include the owner token. A `406` response from `hermes_chatgpt` usually
means the request reached Hermes without the MCP headers it expects.

For a real MCP initialize check against Hermes, include MCP-compatible headers:

```powershell
$body = @{
  jsonrpc = "2.0"
  id = 1
  method = "initialize"
  params = @{
    protocolVersion = "2025-06-18"
    capabilities = @{}
    clientInfo = @{ name = "manual-check"; version = "1.0" }
  }
} | ConvertTo-Json -Depth 8

Invoke-WebRequest `
  -Method Post `
  -Headers @{ Accept = "application/json, text/event-stream"; "Content-Type" = "application/json" } `
  -Body $body `
  "https://<public-base-url>/<machine>/hermes_chatgpt/mcp"
```

### Corporate security allowlist notes

Both ngrok modes require `ngrok.exe` to establish a TLS control connection to
ngrok. By default, the agent connects to `connect.ngrok-agent.com:443`. If a
corporate TLS inspection product such as Kaspersky Endpoint Security replaces
that certificate and the agent cannot validate it, both modes will fail before
any DevSpace or Hermes traffic can reach this machine.

Ask IT to allow one of these, in order of preference:

- mark `ngrok.exe` as a trusted application whose encrypted traffic is not
  scanned
- exclude `connect.ngrok-agent.com` from encrypted connection scanning
- allow the chosen public endpoint hostname, the `.internal` endpoint hostname
  for Cloud Endpoint mode, and `dashboard.ngrok.com` for manual dashboard setup

Runtime does not require Bash. The installer accepts `-TaskLauncher Vbs` or
`-TaskLauncher PowerShell`. `Vbs` is the generic default and uses `wscript.exe`
with `run-devspace-watchdog-hidden.vbs` to avoid a visible console window.
`PowerShell` starts `devspace-watchdog.ps1` directly and is recommended when an
endpoint policy blocks VBScript from starting PowerShell. The watchdog then
launches Node.js, Python, and ngrok in hidden/background mode.
`run-hermes-gpt.cmd` remains for legacy fallback; current installs start Hermes
GPT directly through Python when the virtual environment is present.

For a locked-down company machine where you do not have administrator rights,
use standard-user mode. This mode does not request elevation and registers a
limited scheduled task for the current Windows user:

```powershell
powershell.exe -ExecutionPolicy Bypass -File .\scripts\windows\install-devspace-watchdog.ps1 `
  -UserMode `
  -TaskLauncher PowerShell `
  -Components DevSpace,Hermes `
  -AllowedRoots "$env:USERPROFILE\projects" `
  -PublicBaseUrl "https://your-stable-domain.ngrok-free.dev"
```

Install only one MCP by changing `-Components`:

```powershell
-Components DevSpace
-Components Hermes
```

`-InstallTools` uses `winget` to install Git, Node.js/npm, and Python when they
are missing. ngrok is handled separately: the installer downloads the official
latest stable Windows x64 agent directly from ngrok's distribution URL, stores
it under `%USERPROFILE%\.devspace\tools\ngrok\<version>\ngrok.exe`, and verifies
that the binary supports the required `--url` and `--binding` flags before the
watchdog configuration is written. This avoids stale package-manager builds that
can fail with `unknown flag: --url`.

The installer builds this checkout by default. In administrator mode it registers
`DevSpaceNgrokWatchdogPoller` with `RunLevel: Highest`; in standard-user mode it
registers `DevSpaceNgrokWatchdogUserPoller` with `RunLevel: Limited`. It deploys:

```text
%USERPROFILE%\.devspace\devspace-watchdog.ps1
%USERPROFILE%\.devspace\run-devspace-watchdog-hidden.vbs
%USERPROFILE%\.devspace\devspace-watchdog.config.json
%USERPROFILE%\.devspace\mcp-router.cjs
%USERPROFILE%\.devspace\run-hermes-gpt.cmd
```

When Hermes is selected, Setup checks the selected Agent with the actual
Hermes GPT Python environment before stopping services. The check stores one
user message in a disposable database and reads it back with compacted history
included, as the web UI does. If this fails, preserve the running installation.
Check that the staged Agent includes its matching dependencies or that the
paired Python environment supplies them. An Agent source archive alone does
not include its virtual environment. Configure Hermes credentials separately.

In standard-user mode, the task is registered through `schtasks.exe` and runs
the action selected by `-TaskLauncher` every minute. `Vbs` runs
`wscript.exe "%USERPROFILE%\.devspace\run-devspace-watchdog-hidden.vbs" -Once`;
`PowerShell` runs `devspace-watchdog.ps1` directly with its config path. The
launcher choice does not change `RunLevel: Limited`. When ngrok cannot connect,
the watchdog leaves the existing ngrok process running so the agent can
reconnect instead of killing and restarting it every minute.

If you use a non-ngrok tunnel, pass `-SkipNgrok` and manage the tunnel
separately. A stable public base URL is still required for ChatGPT or another
remote MCP client to reconnect after restarts.

Standard-user mode can only manage processes and folders the current Windows
user can access. It is intended for corporate machines where administrator rights
are unavailable. Install Git, Node.js, npm, and ngrok through approved company
channels first, then run the installer with `-UserMode`.

## Existing Tray runtime updates

Run `scripts/windows/update-installed-watchdog-runtime.ps1` without `-Apply`
to check the machine, installed receipt, supervisor, and proposed file changes.
Preview leaves the running installation in place and creates no backup.
On machines with Kaspersky Endpoint Security, DevSpace requires a reviewed
release with a signed Windows file catalog for batch updates. This policy
does not change endpoint protection or establish a verdict on any file.
Keep the current installation if the preview reports a restriction or a
security event needs review.

The catalog policy belongs to the DevSpace batch updater. Its presence check
cannot tell whether endpoint protection blocked a particular file. Local
previews, Router tests and rollback rehearsals on copies need no publisher
or machine approval. Keep these results separate from deployment acceptance.

For an existing healthy Router that must stay online, explicitly select
`-TrayOnly` (Node `--tray-only`) for both preview and update. The default
still checks the full runtime. Both scopes require the same release verification
and protection policy. A restricted Node preview only lists changes. The
native preview also checks the current Router process, listener and routes.

Tray-only requires a current supervisor action and recovery policy, an enabled
local Router and explicit routes. It preserves the login launcher, task
definition, backend receipt hashes, both backend watchdog files and
`mcp-router.cjs`. Only the Tray runtime and its receipt are updated and
restored. The transaction rechecks the Router owner and routes before
downtime and during update and recovery. It never requests a Router restart.
Normal supervision resumes after the transaction. A retained Router still
lacks any fixes absent from its installed version, including changes to
resource discovery and cooperative shutdown. Schedule a separate full update
for those changes.

For a personal review, run the Node updater from a trusted Windows Git
checkout with the usual install directory, extracted `scripts/windows`
source directory and machine slug. Supply `--tray-only --review-archive ZIP
--commit FULL_COMMIT --sha256 ZIP_SHA256` with the separately recorded
build digest and commit. This read-only mode needs Git and the Windows
Python 3 launcher in the Windows directory. It checks ZIP inventory,
checks the generated `Install-DevSpace.cmd` inside the ZIP against the expected
launcher, compares 25 runtime and Setup files (including the Setup form)
to Git and their extracted copies, and prints the local changes. This preview
alone cannot run with `--apply`.

### Verify the Tray 35 build and Windows checks before personal approval

From a trusted checkout, add `--verify-github-build` to the ZIP review
above. Use the full commit and SHA-256 obtained independently from the
release. Keep this option when signing, checking the signature and applying.
In this checkout, a preview reports `verifiedGitHubBuildCommit` only after
both attestations pass. The native updater requires both for signing or
checking an archive review of this ZIP. The owner signature binds the build
and the verification run to the archive, account, computer, installation
receipt, configuration, plan and any verified catalog. Earlier build-only
signatures cannot authorize that combination. Offline comparison is still
available. Applying requires a separate interactive confirmation each time.

The protected [verification workflow](https://github.com/davidxyuan/devspace/actions/runs/51300815920)
on `release/tray-35-verify1` checks the original upload and native rollback
evidence by digest, the four build jobs, the Windows CI job and original
provenance without executing the package. A separate job signs the
`tray-windows-checks/v1` statement for the exact ZIP. The client pins each
workflow, revision and run attempt independently and checks the statement
against the build commit, Windows job and rollback artifact. The scope is
Windows CI only. Both workflows belong to the same repository owner.

This check runs from the reviewed updater checkout. The previously issued
ZIP still contains its original updater. Do not substitute these new scripts
in a staged signing directory. A different updater cannot inherit the archive's
digest or its catalog. The current checkout rejects signing preparation if
the updater bytes differ. Windows publisher trust, machine authorization,
rollback and endpoint checks remain in force.

The Windows updater uses a GitHub-signed GitHub CLI in Program Files or
the user's WinGet links directory. It keeps the executable, ZIP and 16
transaction files open while verifying. It checks GitHub Actions provenance
against the repository and owner IDs, One-Click workflow on
`release/tray-35-build4`, push event, hosted runner, source and signer revisions
and single ZIP hash. This candidate has its own signature scope.
GitHub receives a query for the digest. The updater does not upload the ZIP.
Missing or invalid evidence stops the requested operation before consent.

**One-Click Fresh Windows** runs on creation of the protected branch
`release/tray-35-build4` in `davidxyuan/devspace`. Its rules must prevent further
updates, deletion and force pushes. Review the actual branch rules
and the workflow at the selected commit. The protection flag alone cannot
prove independent review. The workflow tests the locked ZIP and checks the
uploaded bytes in a second job. Only the isolated signing job can request
an identity token and publish the public attestation. Wait for the final
Windows verification job to succeed. A local ZIP cannot inherit the proof
of another build, even if the source revision matches.

For a catalog release, use the full extraction for checkout review and
`--stage-signing`. Both checkout updaters must match the attested ZIP byte
for byte. After catalog signing, use the native steps below in the separately
verified 16-file release directory. Supply `-GitHubBuildCommit FULL_COMMIT`
with the archive parameters on both signing and application. The staged
directory contains only transaction files and cannot serve as a full checkout.
The read-only native check uses `-VerifyBuildOnly -SourceDir DIRECTORY
-ReviewedArchive ZIP -ReviewedArchiveSHA256 DIGEST -GitHubBuildCommit FULL_COMMIT`.

Build provenance identifies the build. It grants no publisher trust or
machine authorization. Existing endpoint checks, personal confirmation,
backup and rollback still apply.

### Prepare the next package as a standard user

After a successful archive review, use its `manifestSha256` from the pinned
ZIP. From the same trusted checkout, run
`scripts/windows/install-devspace-stack.ps1 -StagePackage EXTRACTED_PACKAGE_DIRECTORY -ManifestSHA256 REVIEWED_MANIFEST_DIGEST`.
Point to the extracted `package` directory. This command checks the manifest
and every listed file without running Node, WinGet, Setup or the candidate.
It returns the cache directory and `activated: false`. The digest identifies
the reviewed files and grants no installation or update permission.

Setup and preparation both publish a complete copy under
`%LOCALAPPDATA%\DevSpaceStack\packages\<fingerprint>` in a single directory
rename. Older versions remain in place. Reuse checks the cached inventory,
file hashes and source revision. An interrupted or modified cache is preserved
and refused. Keep it for inspection. Repeating the same ZIP cannot repair a
damaged cache. A failed preparation leaves the running version untouched.
Runtime activation still requires the update checks below and its own backup.

### Review and apply a runtime change

Review the old and new hashes before retaining `trayPlanSha256`. The
native updater's optional `-ReviewedTrayPlanSHA256` with `-TrayOnly`
rechecks the machine slug, install path, ordered file names and before/after
hashes before backup. A mismatch stops the operation. This value only
identifies the changes. It cannot authenticate a reviewer or authorize
a release. Run the native preview separately to check service health,
the Router and startup settings. Older updaters lack this option.

The archive review reports whether it sees a catalog beside the extracted
files. DevSpace requires verification if a catalog is supplied or it finds
Kaspersky installation indicators. The updater does not query an antivirus
verdict or determine whether the organization permits self-signing. Seeing
a catalog does not establish that it is valid, trusted or approved.

For an approved distribution, put `devspace-watchdog-runtime.cat` beside the
two updater scripts in the released `scripts/windows` directory. The catalog
must cover exactly the 14 runtime files listed by the updater and both
updater scripts, using their final bytes. The native updater checks the
[Windows SHA-256 file catalog and its signature](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.security/test-filecatalog?view=powershell-7.5)
and requires the signing certificate in the existing [local machine](https://learn.microsoft.com/windows-hardware/drivers/install/local-machine-and-current-user-certificate-stores)
Trusted Publishers store. DevSpace separately checks the signed catalog's
SHA-256 against the machine's DevSpace policy (`ApprovedRuntimeCatalogSHA256`
at `HKLM\SOFTWARE\Policies\DevSpace\Watchdog`). A trusted publisher alone
cannot authorize a release. The updater never writes that policy or adds a
certificate. It verifies any supplied catalog even on machines without
Kaspersky. This check covers only the Tray runtime. Obtain and verify the
updater itself through an approved channel before starting it.

### Personal signing and confirmation for a Tray-only update

The owner can sign a Windows catalog with a personal code signing certificate
and confirm the exact local update. Windows must validate the signature.
The machine must already trust that publisher and approve the signed catalog
as described above. Personal confirmation cannot grant either permission.
No command here creates certificates, exports private keys, changes machine
trust, edits policy or changes endpoint protection.

1. Run the archive review above with `--expected-machine-slug SLUG` and
   `--stage-signing NEW_DIRECTORY` from a trusted checkout. Use an empty
   **new path** inside a private local folder. Review the diff, the 16
   `signing.fileHashes`, `signing.unsignedCatalogSha256` and `trayPlanSha256`.
   Fourteen runtime files come from the verified archive. Both updater files
   come from the checkout and need separate review. The original archive stays
   unchanged. Start over with a fresh path if any check fails.
2. In an interactive console, run the trusted checkout's
   `update-installed-watchdog-runtime.ps1` with `-SourceDir NEW_DIRECTORY`,
   `-SignTrayCatalogWith CERTIFICATE_THUMBPRINT` and
   `-UnsignedCatalogSHA256 REVIEWED_UNSIGNED_DIGEST`. Select a current
   code signing identity in your personal Windows store. Check the signer
   and digest before typing `SIGN`. The signed catalog is a separate file.
   Retain its SHA-256 for the next step. Signing leaves the installation alone.
3. After verifying the staged updater and confirming its signed catalog is
   authorized on the target, use the **staged** native updater with
   `-InstallDir INSTALL_DIRECTORY -ExpectedMachineSlug SLUG -TrayOnly`
   and `-ReviewedTrayPlanSHA256 REVIEWED_PLAN_DIGEST` for a preview.
   For this exact update add `-ApproveTrayCatalogSHA256 SIGNED_DIGEST -Apply`.
   Check the computer and both digests in the console before confirming.
   The Node entry point accepts the corresponding `--reviewed-tray-plan-sha256`
   and `--approve-tray-catalog-sha256` together for interactive Tray-only
   application. The native transaction rechecks the plan before backup and
   keeps the rollback, startup and Router checks. Signed Tray-only updates
   require interactive confirmation. Signing, preview and application are
   separate operations.

### Personally sign the ZIP review and local plan together

Two ZIPs can produce the same Tray-only plan when the installer or other
files outside that plan change. To record exactly which ZIP you reviewed,
add `--sign-archive-review` and `--expected-machine-slug SLUG` to the Node
archive review from the trusted checkout. Run it in your own console.
Check the source commit, ZIP path and SHA-256, account, local file changes
and plan digest before confirming. The first signature uses the personal
Windows key described below. Save the printed `ArchiveReviewSignature`.

To verify, use the same review command with `--archive-review-signature VALUE`
in place of `--sign-archive-review`. The checkout rechecks the Git and ZIP
inputs, verifies the local plan and holds the ZIP open during confirmation.
The review checks all 16 runtime and updater files against the ZIP. A change
to the ZIP, local plan, configuration, receipt or verified catalog invalidates
the proof. Signing and staging cannot apply changes.

### Use a signed review in the current user's Tray update

On an eligible installation, repeat the verification command with the original
`--archive-review-signature VALUE`, adding `--reviewed-tray-plan-sha256 PLAN`
and `--apply`. Use the plan digest you reviewed before signing. Before asking
you to confirm, the native updater verifies the signature against the current
account, installation and exact archive and displays the file changes. It
waits without locking other maintenance operations. After confirmation it
acquires the update lock, repeats the checks and stops before backup if the
plan, receipt, settings, login entry, task or Router identity changed.
The update uses the usual Tray transaction and
rollback. It never changes the Router or enables an old login entry.

The same release rules apply. Where a signed catalog is required, it must
already be trusted and approved for that machine. Use the native updater
in the verified release directory described above. Include `-ReviewedArchive ZIP`
and `-ReviewedArchiveSHA256 DIGEST` with `-SignTrayPlan` in preview. For the
approved release, replace `-SignTrayPlan` with `-TrayPlanSignature VALUE` and
`-ApproveArchive` alongside the existing catalog approval and apply options.
The proof must cover both the catalog and archive. A review signed before
catalog verification cannot authorize this release.

### Sign a local Tray change plan as the current user

The native updater supports a personal signature on the change plan. This
records the account's consent to particular file replacements. It cannot
sign executable code, authorize a publisher, write a machine policy, or
activate an update. Windows release catalog checks and any required interactive
deployment confirmation still apply.

1. Review the archive and local changes above. Run a Tray-only native preview
   from the trusted checkout with the reviewed source directory, install
   directory, expected machine slug and `-ReviewedTrayPlanSHA256`.
2. To approve that plan, repeat the preview with `-SignTrayPlan` in an
   interactive console. Check the computer, account, paths and changes before
   confirming. First use creates a [Windows CNG key](https://learn.microsoft.com/en-us/dotnet/api/system.security.cryptography.cngkey.create)
   named `DevSpace.Tray.PlanApproval.v1` for the current account with
   [private key export disabled](https://learn.microsoft.com/en-us/dotnet/api/system.security.cryptography.cngexportpolicies).
   Save the printed `TrayPlanSignature` value. Signing cannot run with `-Apply`.
3. Use `-TrayPlanSignature VALUE` instead of `-SignTrayPlan` for a preview
   or to check the signature before backup in an otherwise authorized update.
   Verification uses the existing account key and creates no new identity.
   The signature covers the machine, account, reviewed changes, installation
   receipt and configuration. When a verified release catalog is present,
   the updater also shows its SHA-256 digest and includes it in the signature.
   A plan-only signature cannot serve as a signature for a verified release.
   If any of these inputs change, review the new plan before signing again.
   The updater still checks the publisher, machine approval and interactive
   owner confirmation independently for a signed Tray deployment.

Developer test suites and the three retired Tray launchers stay in the
source checkout. Run tests there. The npm package and OneClick archive
carry the runtime checks used by Setup. Check the actual archive after
extraction with `validate-tested-stack-installer-package.ps1` and verify
the runtime startup separately with isolated settings and locked dependencies.

The installer leaves the current user's Tray login entry unchanged. When an
entry exists, the receipt records the same command as its predecessor. The
Node preview reads only that named value. Missing, inaccessible or undecodable
output for a recorded command blocks Node delegation.

When no entry exists, the version 2 receipt identifies the supervisor task
and explicitly records both login values as null. The native updater must
verify absence and the supervisor recovery schedule. A failed registry query
alone cannot establish absence. A new entry after installation requires review,
even if the command matches an older installer.

The native transaction reads the unexpanded registry value under its lock
and checks it again after backup, before any stop or rollback. It follows
the recovery rule for an absent value with no predecessor and leaves it
absent. A change during backup still aborts the update.

The runtime updater can preserve the exact historical login transition
from commit `58d5439`. This requires the original local backup manifest
and the current receipt to agree on the old command and its predecessor.
The current login entry must exactly match the newer installer, and the
launcher must be identical in the installation and candidate, match the
receipt and match a pinned checkout of the historical file. The private
runtime backup records both commands for review. The updater checks again
before downtime and never writes the login entry or changes its ownership.

Matching the entry and file proves configuration identity only. When the
login bootstrap hands Watch to the scheduled supervisor, it now waits for
fresh Host, Tray and scheduled Supervisor heartbeats, the Tray connection
in the active console session (when present), and a dashboard response
from the verified Host. If readiness is still unconfirmed after the
two-minute login wait, it reports a failure without issuing another start request.
An already running, verified supervisor can satisfy this check.

The updater uses the same readiness checks after updating and after
restoring the runtime. These checks cannot prove that Windows will invoke
the login launcher or that endpoint protection allowed it. Verify the
login event separately before declaring a rollout successful.

Any other mismatch requires review. Keep the current entry, receipt and
original backup manifest together. Uninstallation, return to the legacy
poller and reinstallation still reject a changed login entry. Do not edit
a receipt or reset an entry to make these checks pass.

On an eligible installation, the updater creates a private directory under
`configuration-backups/runtime-update-*` for the current Windows user. Before
asking the Tray, Host or supervisor to stop it reads back the changed files
that existed, install receipt, supervisor XML and manifest. A redirected
`configuration-backups` directory or unverifiable permissions stop the update.
Existing backups retain their original permissions.

After reading back the backup, the updater checks the watchdog configuration,
each source file selected for replacement and all installed runtime files again.
Before stopping anything, it verifies the supervisor's identity, usable state
and required recovery policy again. Its exported definition must still match
the backup exactly. A changed task is left in place for review.
If a file changed, disappeared or appeared at a previously empty destination,
the update stops before requesting downtime. Keep the edit and run a new
preview. A later edit can still interrupt replacement or rollback, so check
the reported backup and service status before retrying.

The updater checks service health after the Tray starts, while rollback can
still use the original Router process. A failure at this point triggers the
existing file, receipt and task rollback. It rechecks service health after
restoration. A failed recheck requires attention even if file recovery succeeded.

The Windows watchdog starts the Router with a private local control directory
restricted to the launching account. Its access rules deny network logons.
The Router accepts no shutdown command over HTTP. An instance id binds a
short-lived request to one running process. The Router checks active requests
again when it claims the request. A busy Router keeps streaming. The watchdog
requires an acknowledgment and a clean exit before starting a replacement.
If an existing Router lacks this capability, keep it running until a normal
maintenance shutdown. Replacing a file cannot change the running process.

With an enabled Router and a changed Router script, the updater verifies the
listener, configuration, control directory and zero active requests before
backup. It rechecks identity and activity at the switch. If the original
Router refuses to exit, rollback can restore the files and leave it running.
If launch fails with no process or listener left, rollback can restart the
restored Router. A different running Router, unknown listener or changed
configuration requires manual review. Keep the reported backup. A disabled
Router stays stopped. These checks cover the managed watchdog and runtime
updater only. Legacy installers have separate lifecycle behavior.

Keep this directory with the machine. It covers the runtime transaction only.
Preserve configuration, credentials, databases and Hermes data separately.
If the updater reports an unknown file or a later service verification failure,
retain both versions and the diagnostic output. Check the actual running roles
and service paths before deciding how to recover.

For a full installation or component activation, rollback compares the access
rules on existing files and databases with the snapshot before restoring data.
Windows may mark an unprotected access list as automatically inherited after an
atomic write. Rollback accepts that marker change only when every rule, its
position, its inheritance flags and the protection settings still match.
If permissions changed, keep the backup and current files together for review.
Preserve the later edits and check who should have access before retrying.
Older snapshots without recorded rules require a private current-user file or
an absent destination. These checks do not change permissions on existing files.

## Troubleshooting

The installer prints `DevSpace watchdog install failed.` followed by a `Fix:`
line for common setup problems. The most common cases are:

| Error text | What to do |
| --- | --- |
| `Node.js LTS is missing`, `npm is missing`, `Git is missing`, `Python is missing`, or `ngrok.exe is missing` | Rerun the same command with `-InstallTools`. Git, Node.js/npm, and Python use winget; ngrok is downloaded from the official latest-stable distribution. |
| `winget.exe is not available` | Install App Installer/winget first, or install the missing tools manually. |
| `Missing -PublicBaseUrl` | Pass the stable public origin, for example `-PublicBaseUrl "https://example.ngrok-free.dev"`. Do not include `/mcp`. |
| `ngrok authtoken setup failed` | Check the token at `https://dashboard.ngrok.com/get-started/your-authtoken`, set `$env:NGROK_AUTHTOKEN`, and rerun. |
| `does not support the required --url and --binding flags` or `unknown flag: --url` | The selected ngrok binary is outdated. Rerun with `-InstallTools` so the installer downloads the official latest stable agent, or pass `-NgrokPath` pointing to a current ngrok v3 binary. |
| `schtasks.exe failed to register DevSpaceNgrokWatchdogUserPoller` | Open PowerShell as Administrator, delete the stale task with `schtasks.exe /Delete /TN DevSpaceNgrokWatchdogUserPoller /F`, then rerun. |
| A cmd or PowerShell window flashes every minute | Use `-TaskLauncher Vbs` when Windows Script Host is permitted. |
| Endpoint protection flags the launcher or denies execution | Stop the installation, preserve the event details and use your organization's security review process. |
| Public URL returns `502` | Check `http://127.0.0.1:8765/__router/status`, then check `%USERPROFILE%\.devspace\devspace-watchdog.log` and `ngrok-watchdog.err.log`. |
| ngrok reports `ERR_NGROK_18021` | The ngrok account has too many concurrent endpoints. Stop another endpoint in the ngrok dashboard or use a plan with more endpoint capacity. |
| Cloud Endpoint URL does not reach this computer | Merge the generated `.rule.yml` into the Cloud Endpoint Traffic Policy, then wait one minute or run `%USERPROFILE%\.devspace\devspace-watchdog.ps1 -Once`. |
