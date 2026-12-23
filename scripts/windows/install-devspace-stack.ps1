[CmdletBinding(DefaultParameterSetName='Setup')]
param(
    [Parameter(ParameterSetName='Setup')][string]$InstallDir = "$env:USERPROFILE\.devspace",
    [Parameter(ParameterSetName='Setup')][switch]$InspectOnly,
    [Parameter(ParameterSetName='Setup')][switch]$NoOpen,
    [Parameter(Mandatory,ParameterSetName='Stage')][ValidateNotNullOrEmpty()][string]$StagePackage,
    [Parameter(Mandatory,ParameterSetName='Stage')][ValidatePattern('\A[a-fA-F0-9]{64}\z')][string]$ManifestSHA256
)
$ErrorActionPreference = 'Stop'
# Node/npm may inherit another PowerShell edition's module path.
Import-Module (Join-Path $PSHOME 'Modules\Microsoft.PowerShell.Utility\Microsoft.PowerShell.Utility.psd1') -Force

function Test-StackNode([string]$Path) {
    if (-not $Path -or -not [IO.File]::Exists($Path)) { return $false }
    try {
        $versionOutput = @(& $Path --version 2>$null)
        $versionExitCode = $LASTEXITCODE
        $versionText = [string]($versionOutput | Select-Object -First 1)
        if ($versionExitCode -ne 0 -or $versionText -notmatch '^v(\d+)\.(\d+)\.(\d+)$') { return $false }
        $version = [version]$versionText.TrimStart('v')
        return $version -ge [version]'22.19.0' -and $version -lt [version]'27.0.0'
    } catch { return $false }
}
function Find-StackNode([string]$InstallDir) {
    $candidates = @()
    $watchdog = Join-Path $InstallDir 'devspace-watchdog.config.json'
    if ([IO.File]::Exists($watchdog)) {
        # Invalid existing configuration remains an error, not a fresh-machine signal.
        $config = [IO.File]::ReadAllText($watchdog) | ConvertFrom-Json
        $candidates += [string]$config.nodePath
    }
    $candidates += @(Get-Command node.exe -All -ErrorAction SilentlyContinue | ForEach-Object {$_.Source})
    $candidates += @((Join-Path $env:ProgramFiles 'nodejs\node.exe'), (Join-Path $env:LOCALAPPDATA 'Programs\nodejs\node.exe'))
    foreach ($candidate in $candidates | Select-Object -Unique) { if (Test-StackNode $candidate) { return $candidate } }
    return $null
}
function Assert-StackPlainPath([string]$Path) {
    $current = [IO.Path]::GetFullPath($Path)
    while ($current) {
        if ([IO.File]::Exists($current) -or [IO.Directory]::Exists($current)) {
            if (([IO.File]::GetAttributes($current) -band [IO.FileAttributes]::ReparsePoint) -ne 0) { throw "Package path contains a junction or symbolic link: $current" }
        }
        $parent = [IO.Path]::GetDirectoryName($current)
        if ($parent -eq $current) { break }
        $current = $parent
    }
}

function Assert-StackCachedPackage([string]$Directory, $Manifest) {
    foreach ($entry in $Manifest.files) {
        $target = Join-Path $Directory $entry.path
        Assert-StackPlainPath $target
        if (-not [IO.File]::Exists($target) -or (Get-FileHash -LiteralPath $target -Algorithm SHA256 -ErrorAction Stop).Hash -ine $entry.sha256) {
            throw "Existing managed package was modified or incomplete: $target. Preserve it and use a new package."
        }
    }
    $receipt = Join-Path $Directory 'oneclick-payload.json'
    Assert-StackPlainPath $receipt
    $cached = [IO.File]::ReadAllText($receipt) | ConvertFrom-Json
    # Rebuilding the same inputs can change the timestamp and JSON key order.
    foreach ($field in 'schemaVersion','fingerprint','source','repository','head','branch','trackingRef','remoteName','dirty','provenanceFingerprint') {
        if (-not [object]::Equals($cached.$field, $Manifest.$field)) { throw "Cached package provenance differs: $field" }
    }
    if ($cached.files.Count -ne $Manifest.files.Count) { throw 'Cached package inventory differs.' }
    for ($i=0; $i -lt $Manifest.files.Count; $i++) {
        if ($cached.files[$i].path -cne $Manifest.files[$i].path -or $cached.files[$i].sha256 -cne $Manifest.files[$i].sha256) {
            throw 'Cached package inventory differs.'
        }
    }
}

$stageOnly = $PSCmdlet.ParameterSetName -eq 'Stage'
if (-not $stageOnly) {
    $node = Find-StackNode $InstallDir
    $winget = Get-Command winget.exe -ErrorAction SilentlyContinue | Select-Object -First 1
}
if ($InspectOnly) {
    @{nodePath=$node;nodeCompatible=[bool]$node;wingetAvailable=[bool]$winget;installDir=[IO.Path]::GetFullPath($InstallDir)} | ConvertTo-Json -Compress
    exit 0
}
$packageRoot = if ($stageOnly) { [IO.Path]::GetFullPath($StagePackage) } else { [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..')) }
$manifestPath = Join-Path $packageRoot 'oneclick-payload.json'
if ($stageOnly -or [IO.File]::Exists($manifestPath)) {
    Assert-StackPlainPath $manifestPath
    $bytes = [IO.File]::ReadAllBytes($manifestPath)
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        if ($stageOnly -and [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-','') -ine $ManifestSHA256) { throw 'Unexpected package manifest digest.' }
        $manifest = [Text.Encoding]::UTF8.GetString($bytes).TrimStart([char]0xfeff) | ConvertFrom-Json
        if ($manifest.schemaVersion -ne 1 -or $manifest.files -isnot [array] -or [string]$manifest.fingerprint -cnotmatch '\A[a-f0-9]{64}\z') { throw 'Invalid one-click package fingerprint.' }
        $canonical = ($manifest.files | ForEach-Object {$_.path+':'+$_.sha256}) -join "`n"
        $actualFingerprint = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($canonical))).Replace('-','').ToLowerInvariant()
    } finally { $sha.Dispose() }
    if ($actualFingerprint -cne $manifest.fingerprint) { throw 'One-click manifest integrity check failed.' }
    $cache = [IO.Path]::GetFullPath((Join-Path $env:LOCALAPPDATA 'DevSpaceStack\packages'))
    $destination = Join-Path $cache $manifest.fingerprint
    Assert-StackPlainPath $destination
    $seen = @{}
    foreach ($entry in $manifest.files) {
        $relative = $entry.path
        if ($relative -isnot [string] -or $relative -match '[\\:*?"<>|\x00-\x1f]|(^|/)(/|$)|[. ](/|$)|(^|/)(con|aux|prn|nul|com[1-9]|lpt[1-9])([./]|$)' -or
            $relative -ieq 'oneclick-payload.json' -or $seen.ContainsKey($relative) -or
            $entry.sha256 -isnot [string] -or $entry.sha256 -cnotmatch '\A[a-f0-9]{64}\z') { throw "Invalid package file path or digest: $relative" }
        $seen[$relative] = $true
        $source = Join-Path $packageRoot $relative
        Assert-StackPlainPath $source
        if ((Get-FileHash -LiteralPath $source -Algorithm SHA256 -ErrorAction Stop).Hash -ine $entry.sha256) { throw "Package file failed integrity check: $relative" }
    }
    if (!$seen.ContainsKey('scripts/windows/devspace-stack-setup.cjs') -or !$seen.ContainsKey('scripts/windows/install-devspace-stack.ps1')) {
        throw 'Incomplete one-click package inventory.'
    }
    if (![IO.Directory]::Exists($destination)) {
        # Publish the complete, rechecked directory in one rename. Never repair an active cache in place.
        $pending = Join-Path $cache ('.pending-' + [guid]::NewGuid().ToString('N'))
        [void][IO.Directory]::CreateDirectory($pending)
        try {
            foreach ($entry in $manifest.files) {
                $target = Join-Path $pending $entry.path
                [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($target))
                [IO.File]::Copy((Join-Path $packageRoot $entry.path), $target, $false)
            }
            [IO.File]::WriteAllBytes((Join-Path $pending 'oneclick-payload.json'), $bytes)
            Assert-StackCachedPackage $pending $manifest
            try { [IO.Directory]::Move($pending,$destination) }
            catch [IO.IOException] { if (![IO.Directory]::Exists($destination)) { throw } }
        } finally {
            if ([IO.Directory]::Exists($pending)) {
                Assert-StackPlainPath $pending
                if ([IO.Path]::GetDirectoryName($pending) -cne $cache -or [IO.Path]::GetFileName($pending) -cnotmatch '^\.pending-[a-f0-9]{32}$') { throw 'Invalid temporary package path.' }
                [IO.Directory]::Delete($pending,$true)
            }
        }
    }
    Assert-StackCachedPackage $destination $manifest
    if ($stageOnly) {
        @{directory=$destination;fingerprint=$manifest.fingerprint;files=$manifest.files.Count;activated=$false} | ConvertTo-Json -Compress
        exit 0
    }
    $packageRoot = $destination
}
if (-not $node) {
    $nodeHelp = 'Use an approved Node.js LTS (>=22.19 and <27) on your user PATH or in %LOCALAPPDATA%\Programs\nodejs, then reopen Setup.'
    if (-not $winget) { throw "Windows App Installer (winget) is missing. $nodeHelp" }
    Write-Host 'Installing missing Node.js LTS for this user...'
    & $winget.Source install --id OpenJS.NodeJS.LTS --exact --source winget --scope user --disable-interactivity --accept-package-agreements --accept-source-agreements --silent
    if ($LASTEXITCODE -ne 0) { throw "WinGet could not install Node.js LTS for this user (exit $LASTEXITCODE). $nodeHelp" }
    $env:PATH = [Environment]::GetEnvironmentVariable('PATH','Machine')+';'+[Environment]::GetEnvironmentVariable('PATH','User')
    $node = Find-StackNode $InstallDir
    if (-not $node) { throw 'A compatible Node.js runtime was not found after installation. Reopen this installer after Node.js setup completes.' }
}
$setup = Join-Path $packageRoot 'scripts\windows\devspace-stack-setup.cjs'
$arguments = @($setup,'--install-dir',[IO.Path]::GetFullPath($InstallDir))
if ($NoOpen) { $arguments += '--no-open' }
Write-Host 'Starting DevSpace Stack Setup. Existing settings will be detected automatically.'
& $node @arguments
exit $LASTEXITCODE
