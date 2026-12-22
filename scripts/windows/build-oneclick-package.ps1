[CmdletBinding()]
param([string]$OutputDirectory)
$ErrorActionPreference='Stop'
Import-Module (Join-Path $PSHOME 'Modules\Microsoft.PowerShell.Utility\Microsoft.PowerShell.Utility.psd1') -Force
$packageRoot=[IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
if (-not $OutputDirectory) { $OutputDirectory = Join-Path $packageRoot 'releases' }
$OutputDirectory=[IO.Path]::GetFullPath($OutputDirectory)
[void][IO.Directory]::CreateDirectory($OutputDirectory)
$stamp=Get-Date -Format 'yyyyMMdd-HHmmss'
$stage=Join-Path ([IO.Path]::GetTempPath()) ('devspace-oneclick-package-'+[guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($stage)
Push-Location $packageRoot
try {
    $packed = (& npm.cmd pack --ignore-scripts --json --pack-destination $stage | Out-String) | ConvertFrom-Json
    if($LASTEXITCODE -ne 0){throw 'npm pack failed.'}
    # Check the produced file list before extraction or running packaged code.
    foreach ($entry in $packed[0].files) {
        if ($entry.path -match '^scripts/(?:.*/)?[^/]*\.test\.' -or
            $entry.path -match '^scripts/windows/(?:devspace-watchdog-tray-launcher\.(?:exe|cs)|run-devspace-watchdog-tray-ui-hidden\.vbs)$') {
            throw "Unexpected development or retired file in npm package: $($entry.path)"
        }
    }
    $archive=Join-Path $stage ([string]$packed[0].filename)
    $tarPath = Join-Path $env:SystemRoot 'System32\tar.exe'
    if (-not [IO.File]::Exists($tarPath)) { throw "Windows tar.exe was not found: $tarPath" }
    & $tarPath -xf $archive -C $stage
    if($LASTEXITCODE -ne 0){throw 'Package extraction failed.'}
    $payload=Join-Path $stage 'package'
    & node.exe (Join-Path $payload 'scripts\windows\stack-release-policy.cjs') --check-hermes-bundle | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Packaged Hermes GPT build verification failed.' }
    if (-not [IO.File]::Exists((Join-Path $payload 'node_modules\jsonc-parser\lib\umd\main.js'))) {
        throw 'The Setup JSONC reader is missing from the package. Install the locked dependencies before building.'
    }
    Copy-Item -LiteralPath (Join-Path $packageRoot 'package-lock.json') -Destination $payload
    [string[]]$relativePaths = @(Get-ChildItem -LiteralPath $payload -File -Recurse | ForEach-Object {
        $_.FullName.Substring($payload.Length + 1).Replace('\', '/')
    })
    [Array]::Sort($relativePaths, [StringComparer]::Ordinal)
    $files = @(foreach ($relativePath in $relativePaths) {
        $hash = Get-FileHash -LiteralPath (Join-Path $payload $relativePath) -Algorithm SHA256
        @{path=$relativePath;sha256=$hash.Hash.ToLowerInvariant()}
    })
    $canonical=($files | ForEach-Object {$_.path+':'+$_.sha256}) -join "`n"
    $sha=[Security.Cryptography.SHA256]::Create()
    try{$fingerprint=[BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($canonical))).Replace('-','').ToLowerInvariant()}finally{$sha.Dispose()}
    $head=(& git rev-parse HEAD).Trim()
    if ($LASTEXITCODE -ne 0) { throw 'Cannot identify package source HEAD.' }
    $dirty=[bool]((& git status --porcelain --untracked-files=all | Out-String).Trim())
    if ($LASTEXITCODE -ne 0) { throw 'Cannot verify package source worktree.' }
    $branch=(& git branch --show-current | Out-String).Trim()
    $remoteName=if ($branch) { (& git config --get "branch.$branch.remote" | Out-String).Trim() } else { '' }
    $trackingRef=if ($remoteName -and $remoteName -ne '.') { (& git rev-parse --abbrev-ref --symbolic-full-name '@{upstream}' | Out-String).Trim() } else { '' }
    $remoteUrl=(& git remote get-url $(if ($remoteName -and $remoteName -ne '.') { $remoteName } else { 'origin' }) | Out-String).Trim()
    $repository=if ($remoteUrl -match '^(?:https://github\.com/|git@github\.com:)([a-zA-Z0-9_.-]+/[a-zA-Z0-9_.-]+?)(?:\.git)?/?$') { $Matches[1] } else { '' }
    $provenance=@('workspace',$head,$repository,$branch,$trackingRef,$remoteName,$dirty.ToString().ToLowerInvariant(),$fingerprint) -join "`n"
    $sha=[Security.Cryptography.SHA256]::Create()
    try{$provenanceFingerprint=[BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($provenance))).Replace('-','').ToLowerInvariant()}finally{$sha.Dispose()}
    @{schemaVersion=1;fingerprint=$fingerprint;source='workspace';head=$head;repository=$repository;branch=$branch;trackingRef=$trackingRef;remoteName=$remoteName;dirty=$dirty;provenanceFingerprint=$provenanceFingerprint;createdAt=[DateTimeOffset]::UtcNow.ToString('o');files=$files} | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $payload 'oneclick-payload.json') -Encoding UTF8
    $launcher='@echo off'+"`r`n"+'call "%~dp0package\scripts\windows\install-devspace-stack.cmd" %*'+"`r`n"
    [IO.File]::WriteAllText((Join-Path $stage 'Install-DevSpace.cmd'),$launcher,[Text.Encoding]::ASCII)
    [IO.File]::WriteAllText((Join-Path $stage 'README.txt'),"Extract this ZIP, then double-click Install-DevSpace.cmd.`r`nExisting settings are detected automatically. New machines need an ngrok token/domain and approved folders.`r`nKeep User Mode and Tray-only selected to install for this account. Setup reuses Node.js or requests a user-only WinGet package.`r`nIf unavailable, put a compatible Node.js LTS (>=22.19, <27) on your user PATH, then reopen Setup.`r`nNo account password is required. Internet is required for missing dependencies.`r`n",[Text.Encoding]::UTF8)
    $target=Join-Path $OutputDirectory ('DevSpace-OneClick-'+$stamp+'.zip')
    if([IO.File]::Exists($target)){throw 'Output already exists; use a new timestamp/directory.'}
    # Windows PowerShell 5.1 Compress-Archive can write backslashes into ZIP entry names.
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = [IO.Compression.ZipFile]::Open($target, 'Create')
    try {
        $entries = @('Install-DevSpace.cmd','README.txt','package/oneclick-payload.json')
        $entries += @($relativePaths | ForEach-Object { "package/$_" })
        foreach ($entry in $entries) {
            [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip, (Join-Path $stage $entry), $entry)
        }
    } finally { $zip.Dispose() }
    @{path=$target;sha256=(Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash;fingerprint=$fingerprint;files=$files.Count;stage=$stage}|ConvertTo-Json -Compress
} finally {Pop-Location}
