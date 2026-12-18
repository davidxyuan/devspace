[CmdletBinding()]
param(
    [string]$PackageDir
)

$ErrorActionPreference = "Stop"
if (-not $PackageDir) { $PackageDir = $PSScriptRoot }
$root = [IO.Path]::GetFullPath($PackageDir)
$required = @(
    "detect-and-apply-tested-stack.ps1",
    "install-tested-stack.ps1",
    "install-devspace-watchdog.ps1",
    "upgrade-existing-tested-stack.ps1",
    "start-existing-tested-stack-upgrade.ps1",
    "run-existing-tested-stack-upgrade.ps1",
    "capability-config.ps1",
    "devspace-watchdog.ps1",
    "devspace-watchdog-legacy.ps1",
    "watchdog-task-action.ps1",
    "ngrok-install.ps1",
    "update-cloud-endpoint-domain.ps1",
    "mcp-router.cjs",
    "run-devspace-watchdog-hidden.vbs",
    "watchdog-control-core.ps1",
    "devspace-watchdog-tray.ps1",
    "devspace-watchdog-tray-ui.ps1",
    "devspace-watchdog-bootstrap.ps1",
    "devspace-control-center.html",
    "run-devspace-watchdog-tray-hidden.vbs",
    "install-devspace-watchdog-tray.ps1",
    "uninstall-devspace-watchdog-tray.ps1",
    "restore-old-watchdog.ps1",
    "devspace-stack-setup.cjs",
    "stack-jsonc-settings.cjs",
    "devspace-stack-setup.html",
    "update-installed-watchdog-runtime.cjs", "update-installed-watchdog-runtime.ps1",
    "install-devspace-stack.ps1", "install-devspace-stack.cmd", "build-oneclick-package.ps1",
    "stack-jobs.cjs", "stack-management.cjs", "stack-setup-apply.cjs", "stack-cloud-policy.cjs", "stack-apply-parameters.ps1",
    "stack-node-build.cjs", "stack-database-path.cjs", "stack-release-policy.cjs", "stack-release-manifest.json", "stack-runtime-smoke.cjs", "stack-hermes-source.py", "stack-hermes-mcp-smoke.py",
    "stack_hermes_wheel.py", "stack-hermes-ui-smoke.py",
    "stack-operation.ps1", "stack-host-management.ps1", "stack-activate.ps1",
    "prepare-hermes-pm-candidate.py", "hermes-gateway-supervisor.py",
    "patches\hermes-windows-control-pipe.patch",
    "watchdog-install-transaction.ps1", "tested-stack-manifest.json"
)
$missing = @($required | Where-Object { -not (Test-Path -LiteralPath (Join-Path $root $_)) })
$migrationPath = Join-Path (Split-Path $root -Parent) "migrate-oauth-json-to-sqlite.mjs"
if (-not (Test-Path -LiteralPath $migrationPath)) { $missing += "../migrate-oauth-json-to-sqlite.mjs" }
if ($missing.Count) { throw "Installer package is incomplete. Missing: $($missing -join ', ')" }

$scriptsRoot = Split-Path $root -Parent
if (Test-Path -LiteralPath (Join-Path (Split-Path $scriptsRoot -Parent) 'oneclick-payload.json')) {
    $unexpected = Get-ChildItem -LiteralPath $scriptsRoot -Recurse -File -Force | Where-Object {
        $_.Name -match '\.test\.' -or $_.Name -in @('devspace-watchdog-tray-launcher.exe','devspace-watchdog-tray-launcher.cs','run-devspace-watchdog-tray-ui-hidden.vbs')
    }
    if ($unexpected) { throw "Unexpected development or retired file in installer: $($unexpected.Name -join ', ')" }
}

$parseErrors = @()
foreach ($name in @($required | Where-Object { $_ -like "*.ps1" })) {
    $path = Join-Path $root $name
    $tokens = $null
    $errors = $null
    [Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors) | Out-Null
    if ($errors.Count) { $parseErrors += "$name`n$($errors | Out-String)" }
}
if ($parseErrors.Count) { throw ($parseErrors -join "`n") }
& node.exe --check (Join-Path $root "devspace-stack-setup.cjs")
if ($LASTEXITCODE -ne 0) { throw "devspace-stack-setup.cjs syntax validation failed." }
$setupSource = [IO.File]::ReadAllText((Join-Path $root "devspace-stack-setup.cjs"), [Text.Encoding]::UTF8)
foreach ($marker in @('127.0.0.1', 'x-devspace-setup-token', 'configurationFingerprint', 'startWorker')) {
    if (-not $setupSource.Contains($marker)) { throw "Setup Dashboard bootstrap is missing required marker: $marker" }
}
foreach ($name in @('stack-jobs.cjs','stack-management.cjs','stack-setup-apply.cjs','stack-node-build.cjs','stack-database-path.cjs','stack-release-policy.cjs','stack-runtime-smoke.cjs','update-installed-watchdog-runtime.cjs')) { & node.exe --check (Join-Path $root $name); if ($LASTEXITCODE -ne 0) { throw "$name syntax validation failed." } }
& node.exe (Join-Path $root 'stack-release-policy.cjs') --check-hermes-bundle | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'Candidate release manifest validation failed.' }
if ($setupSource.Contains('devspace-watchdog-tray-launcher.exe')) { throw "Setup Dashboard must not depend on the retired native Tray launcher executable." }
foreach ($marker in @('devspace-watchdog-bootstrap.ps1', 'devspace-watchdog-tray.ps1', 'devspace-watchdog-tray-ui.ps1', 'run-devspace-watchdog-tray-hidden.vbs')) {
    if (-not $setupSource.Contains($marker)) { throw "Setup Dashboard Tray detection is missing supported startup file: $marker" }
}
$packageJsonPath = Join-Path (Split-Path $root -Parent | Split-Path -Parent) "package.json"
$packageJson = Get-Content $packageJsonPath -Raw | ConvertFrom-Json
if ([string]$packageJson.bin.'devspace-stack' -ne 'scripts/windows/devspace-stack-setup.cjs') { throw "package.json must expose the devspace-stack bootstrap bin." }
$setupHtml = [IO.File]::ReadAllText((Join-Path $root "devspace-stack-setup.html"), [Text.Encoding]::UTF8)
$setupScriptMatch = [regex]::Match($setupHtml.Replace("{{SETUP_TOKEN}}", "test-token"), '(?s)<script>(.*?)</script>')
if (-not $setupScriptMatch.Success) { throw "Setup Dashboard JavaScript block is missing." }
$tempJs = Join-Path ([IO.Path]::GetTempPath()) ("devspace-stack-setup-" + [Guid]::NewGuid().ToString("N") + ".js")
try {
    [IO.File]::WriteAllText($tempJs, $setupScriptMatch.Groups[1].Value, (New-Object Text.UTF8Encoding($false)))
    & node.exe --check $tempJs
    if ($LASTEXITCODE -ne 0) { throw "devspace-stack-setup.html JavaScript syntax validation failed." }
} finally { Remove-Item -LiteralPath $tempJs -Force -ErrorAction SilentlyContinue }

$upgrade = Get-Content (Join-Path $root "upgrade-existing-tested-stack.ps1") -Raw
foreach ($marker in @(
    'UpgradeDevSpace', 'UpgradeHermes', 'Assert-CanStopManagedListeners',
    'Invoke-Rollback', 'ResponseHeadersRead', 'rollback-manifest.json'
)) {
    if (-not $upgrade.Contains($marker)) { throw "Upgrade installer is missing required marker: $marker" }
}

$domainUpdater = Get-Content (Join-Path $root "update-cloud-endpoint-domain.ps1") -Raw
foreach ($marker in @(
    'ConvertTo-HttpsOrigin', 'cloud-endpoint-domain-backups', 'Restore-Backup',
    'ResponseHeadersRead', '/devspace_chatgpt', '/hermes_chatgpt', '$devspaceMcpUrl', '$hermesMcpUrl'
)) {
    if (-not $domainUpdater.Contains($marker)) { throw "Cloud Endpoint domain updater is missing required marker: $marker" }
}
Write-Host "Tested-stack installer package validation passed."
Write-Host "Package directory: $root"
Write-Host "Files checked: $($required.Count)"
