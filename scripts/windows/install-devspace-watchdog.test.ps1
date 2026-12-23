$ErrorActionPreference = 'Stop'

$scriptPath = Join-Path $PSScriptRoot 'install-devspace-watchdog.ps1'
$tokens = $null
$errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw "Installer parser errors: $($errors -join '; ')" }

# Bind the shipping installer parameters without starting any installation.
& {
    $probe = [scriptblock]::Create($ast.ParamBlock.Extent.Text + [Environment]::NewLine +
        '[pscustomobject]@{ User = [bool]$UserMode; TrayOnly = [bool]$NoLegacyPoller }')
    $tray = & $probe -InstallWatchdogTray
    if (-not $tray.User -or -not $tray.TrayOnly) { throw 'Tray must default to current-user, Tray-only setup.' }
    $legacy = & $probe
    if ($legacy.User -or $legacy.TrayOnly) { throw 'Non-Tray defaults changed.' }
    $explicit = & $probe -InstallWatchdogTray -UserMode:$false
    if ($explicit.User -or $explicit.TrayOnly) { throw 'Explicit system mode was ignored.' }
    if ((& $probe -InstallWatchdogTray -NoLegacyPoller:$false).TrayOnly) { throw 'Explicit poller choice was ignored.' }

    $packageFunction = $ast.Find({
        param($node)
        $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Install-WingetPackage'
    }, $true)
    . ([scriptblock]::Create($packageFunction.Extent.Text))
    function Find-CommandPath { 'Capture-WingetArguments' }
    function Capture-WingetArguments { $calls.Add($args -join ' ') }
    function Fail($message, $fix) { throw "$message $fix" }
    $calls = [Collections.Generic.List[string]]::new()
    $UserMode = $tray.User
    $LASTEXITCODE = 1
    try { Install-WingetPackage 'Example.Test' 'fixture'; throw 'Missing package accepted.' }
    catch { if ($_.Exception.Message -notmatch 'for this user') { throw } }
    if ($calls.Count -ne 1 -or $calls[0] -notmatch '--scope user --disable-interactivity') {
        throw 'Expected one current-user package attempt and no machine-wide retry.'
    }
}

$testFunction = $ast.Find({
    param($node)
    $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Test-PythonForHermesGpt'
}, $true)
if (-not $testFunction) { throw 'Test-PythonForHermesGpt function not found.' }
. ([scriptblock]::Create($testFunction.Extent.Text))

$agentPythonFunction = $ast.Find({
    param($node)
    $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Test-PythonForHermesAgent'
}, $true)
if (-not $agentPythonFunction) { throw 'Test-PythonForHermesAgent function not found.' }
. ([scriptblock]::Create($agentPythonFunction.Extent.Text))

$invokeCheckedFunction = $ast.Find({
    param($node)
    $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Invoke-Checked'
}, $true)
if (-not $invokeCheckedFunction) { throw 'Invoke-Checked function not found.' }
. ([scriptblock]::Create($invokeCheckedFunction.Extent.Text))
function Fail([string]$message, [string]$fix) { throw $message }

$repoParameter = $ast.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'HermesRepo' }
if ($null -ne $repoParameter.DefaultValue) { throw 'Hermes clone source must default to the release manifest, not an independent repository.' }
# Exercise the actual leaf guard without running the installer or touching a user profile.
$repoGuard = $ast.FindAll({ param($node) $node -is [Management.Automation.Language.IfStatementAst] -and $node.Extent.Text.Contains("Fail 'A custom Hermes repository requires its own pinned release manifest.'") }, $true) | Sort-Object { $_.Extent.Text.Length } | Select-Object -First 1
$checkRepository = [scriptblock]::Create("param([string]`$HermesRepo)`n`$pinnedRepository = 'https://github.com/davidxyuan/hermes-gpt.git'`n" + $repoGuard.Extent.Text)
& $checkRepository
& $checkRepository -HermesRepo 'https://github.com/davidxyuan/hermes-gpt.git'
foreach ($invalidRepo in @('https://github.com/asimons81/hermes-gpt.git', 'https://github.com/unregistered/hermes-gpt.git', '')) {
    $rejected = $false
    try { & $checkRepository -HermesRepo $invalidRepo } catch { if ($_.Exception.Message -match 'custom Hermes repository') { $rejected = $true } else { throw } }
    if (-not $rejected) { throw 'Explicit mismatched Hermes repository was accepted.' }
}

$tempRoot = Join-Path $env:TEMP ('devspace-python-probe-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tempRoot -Force | Out-Null
# Windows PowerShell expands 8.3 aliases in the resolver's returned paths.
$tempRoot = [IO.Path]::GetFullPath($tempRoot)
try {
    $partial = Join-Path $tempRoot 'partial-hermes'
    [void][IO.Directory]::CreateDirectory((Join-Path $partial '.git'))
    $pending = Join-Path $partial '.git\oneclick-pending-wheel'
    [IO.File]::WriteAllText($pending, 'test-revision')
    try {
        & $scriptPath -InstallDir (Join-Path $tempRoot 'state') -Components Hermes -HermesDir $partial -SkipHermesInstall -UserMode -NoElevate -SkipStart -SkipNgrok -NodePath (Join-Path $tempRoot 'missing-node.exe')
        throw 'An unfinished Hermes install was accepted.'
    } catch { if ($_.Exception.Message -notlike 'Cannot skip an unfinished Hermes GPT installation.*') { throw } }
    if ([IO.File]::ReadAllText($pending) -ne 'test-revision') { throw 'The unfinished installation was changed.' }

    $good = Join-Path $tempRoot 'python-good.cmd'
    $old = Join-Path $tempRoot 'python-old.cmd'
    $bad = Join-Path $tempRoot 'python-bad.cmd'
    $future = Join-Path $tempRoot 'python-future.cmd'
    $nativeGood = Join-Path $tempRoot 'python-native-good.exe'

    $resolver = $ast.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Get-ReusableHermesRuntime' }, $true)
    . ([scriptblock]::Create($resolver.Extent.Text))
    $checkout = Join-Path $tempRoot 'checkout [one]'
    $other = Join-Path $tempRoot 'checkout two'
    $local = Join-Path $checkout '.venv\Scripts\python.exe'
    $external = Join-Path $tempRoot 'separate\Scripts\python.exe'
    $override = Join-Path $tempRoot 'selected\Scripts\python.exe'
    $server = Join-Path $checkout 'server.py'
    foreach ($item in @($local,$external,$override,$server,(Join-Path $other 'server.py'))) {
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($item))
        [IO.File]::WriteAllText($item, 'path fixture')
    }
    $prior = @{hermesEnabled=$true;hermesWorkingDirectory="$checkout\";hermesServer=$server;hermesPython=$external}
    $selected = Get-ReusableHermesRuntime $checkout '' $prior $false
    if ($selected.python -ne $external -or $selected.server -ne $server) { throw 'An adjacent .venv displaced the configured runtime.' }
    if ((Get-ReusableHermesRuntime $checkout $override $prior $true).python -ne $override) { throw 'Explicit Python was ignored.' }
    if ((Get-ReusableHermesRuntime $checkout '' $null $true).python -ne $local) { throw 'Existing local environment was not discovered.' }
    if ($null -ne (Get-ReusableHermesRuntime $other '' $prior $false)) { throw 'An unrelated checkout inherited the old Python environment.' }
    if ($null -ne (Get-ReusableHermesRuntime (Join-Path $tempRoot 'fresh') $override $null $false)) { throw 'Fresh install skipped virtual environment creation.' }
    $missing = Join-Path $tempRoot 'gone.exe'
    $missingPython = $prior.Clone()
    $missingPython.hermesPython = $missing
    $missingServer = $prior.Clone()
    $missingServer.hermesServer = Join-Path $checkout 'gone.py'
    foreach ($case in @(
        @($checkout,$missing,$prior,$false),
        @($checkout,'',$missingPython,$false),
        @($checkout,'',$missingServer,$false),
        @($other,'',$prior,$true)
    )) {
        try {
            Get-ReusableHermesRuntime @case
            throw 'Missing selected runtime was silently replaced.'
        } catch { if ($_.Exception.Message -notlike 'The selected Hermes GPT server or Python runtime is missing.*') { throw } }
    }

    [IO.File]::WriteAllText($good, @'
@echo off
echo 3.12.9
exit /b 0
'@)
    [IO.File]::WriteAllText($old, @'
@echo off
echo 3.9.18
exit /b 0
'@)
    [IO.File]::WriteAllText($bad, @'
@echo off
exit /b 1
'@)
    [IO.File]::WriteAllText($future, @'
@echo off
echo 3.14.1
exit /b 0
'@)
    Add-Type -TypeDefinition @'
using System;
public static class NativePythonProbeFixture {
    public static int Main(string[] args) {
        Console.WriteLine("3.12.10");
        return 0;
    }
}
'@ -OutputAssembly $nativeGood -OutputType ConsoleApplication

    if (-not (Test-PythonForHermesGpt $good)) { throw 'Python 3.12 fixture was rejected.' }
    $pin = (Get-Content -LiteralPath (Join-Path $PSScriptRoot 'stack-release-manifest.json') -Raw | ConvertFrom-Json).components.'hermes-gpt'
    $wheel = Join-Path $PSScriptRoot ("wheels\hermes_gpt-" + $pin.version + "-py3-none-any.whl")
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $archive = [IO.Compression.ZipFile]::OpenRead($wheel)
    try {
        $entry = $archive.GetEntry("hermes_gpt-$($pin.version).dist-info/METADATA")
        $reader = [IO.StreamReader]::new($entry.Open())
        try { $metadata = $reader.ReadToEnd() } finally { $reader.Dispose() }
    } finally { $archive.Dispose() }
    if (($metadata -split '\r?\n') -cnotcontains "Requires-Python: >=$($pin.minimumPythonVersion)") { throw 'Interpreter floor differs from wheel metadata.' }
    # Exercise the pending-install boundary offline, using only the packaged wheel.
    $complete = $ast.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Complete-HermesWheelInstall' }, $true)
    . ([scriptblock]::Create($complete.Extent.Text))
    $check = Join-Path $PSScriptRoot 'stack_hermes_wheel.py'
    $venv = Join-Path $tempRoot 'clean venv'
    $interpreter = Join-Path $venv 'Scripts\python.exe'
    $options = @('PIP_NO_DEPS','PIP_NO_INDEX','PIP_CONFIG_FILE','PIP_NO_CACHE_DIR','PIP_TARGET','PIP_PREFIX','PIP_ROOT','PIP_USER','PIP_DRY_RUN')
    $saved = @{}
    foreach ($key in $options) { $saved[$key] = [Environment]::GetEnvironmentVariable($key) }
    try {
        foreach ($key in $options) { [Environment]::SetEnvironmentVariable($key, $null, 'Process') }
        $env:PIP_NO_DEPS = '1'
        $env:PIP_NO_INDEX = '1'
        $env:PIP_NO_CACHE_DIR = '1'
        $env:PIP_CONFIG_FILE = 'nul'
        Invoke-Checked { & python.exe -I -B -m venv $venv } 'Could not create test environment.'
        $archive = [IO.Compression.ZipFile]::OpenRead($wheel)
        try {
            foreach ($module in $archive.Entries | Where-Object { $_.FullName -match '^[\w]+\.py$' }) {
                [IO.Compression.ZipFileExtensions]::ExtractToFile($module, (Join-Path $partial $module.Name))
            }
        } finally { $archive.Dispose() }
        [IO.File]::WriteAllText($pending, $pin.revision)
        Complete-HermesWheelInstall $interpreter $partial $pin $wheel $pending $check
        if ([IO.File]::Exists($pending)) { throw 'Verified build remained pending.' }
        [IO.File]::WriteAllText($pending, $pin.revision)
        $index = Join-Path $venv 'share\hermes-gpt\web\index.html'
        [IO.File]::WriteAllText($index, 'incomplete')
        try {
            Complete-HermesWheelInstall $interpreter $partial $pin $wheel $pending $check 2>$null
            throw 'An altered UI was accepted.'
        } catch { if ($_.Exception.Message -notlike 'Hermes GPT build conflict.*') { throw } }
        if ([IO.File]::ReadAllText($pending) -cne $pin.revision -or [IO.File]::ReadAllText($index) -cne 'incomplete') {
            throw 'Conflicting build or pending marker was overwritten.'
        }
    } finally {
        foreach ($key in $options) { [Environment]::SetEnvironmentVariable($key, $saved[$key], 'Process') }
    }
    $legacyPython = Join-Path $tempRoot 'python-310.cmd'
    [IO.File]::WriteAllLines($legacyPython, @('@echo off','echo 3.10.19','exit /b 0'))
    if (-not (Test-PythonForHermesGpt $legacyPython)) { throw 'Existing Python 3.10 installations must remain usable.' }
    if (Test-PythonForHermesGpt $legacyPython ([version]$pin.minimumPythonVersion)) { throw 'Python 3.10 was accepted for the new Hermes wheel.' }
    $minimumPython = Join-Path $tempRoot 'python-311.cmd'
    [IO.File]::WriteAllLines($minimumPython, @('@echo off','echo 3.11.0','exit /b 0'))
    if (-not (Test-PythonForHermesGpt $minimumPython ([version]$pin.minimumPythonVersion))) { throw 'The minimum supported wheel interpreter was rejected.' }
    if (-not (Test-PythonForHermesGpt $nativeGood)) { throw 'Native Python-like executable was rejected due to LASTEXITCODE/pipeline handling.' }
    if (Test-PythonForHermesGpt $old) { throw 'Python 3.9 fixture was accepted.' }
    if (Test-PythonForHermesGpt $bad) { throw 'Failed Python fixture was accepted.' }
    if (Test-PythonForHermesGpt 'C:\Users\fixture\AppData\Local\Microsoft\WindowsApps\python.exe') {
        throw 'Windows App Execution Alias was accepted as a real Python runtime.'
    }
    if (-not (Test-PythonForHermesAgent $good)) { throw 'Hermes Agent rejected Python 3.12.' }
    if (Test-PythonForHermesAgent $future) { throw 'Hermes Agent accepted unsupported Python 3.14.' }

    $previousPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Stop'
        Invoke-Checked { & cmd.exe /d /c 'echo benign-native-stderr 1>&2 & exit /b 0' 2>&1 | Out-Null } 'stderr-only native command was treated as failure'
        $nonzeroRejected = $false
        try {
            Invoke-Checked { & cmd.exe /d /c 'exit /b 7' } 'nonzero-native-command'
        } catch {
            if ($_.Exception.Message -match 'nonzero-native-command') { $nonzeroRejected = $true } else { throw }
        }
        if (-not $nonzeroRejected) { throw 'Invoke-Checked accepted a nonzero native exit code.' }
    } finally {
        $ErrorActionPreference = $previousPreference
    }

    $source = Get-Content -LiteralPath $scriptPath -Raw
    $sourceFinder = $ast.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Find-HermesAgentSourceRoot' }, $true)
    . ([scriptblock]::Create($sourceFinder.Extent.Text))
    $exeFinder = $ast.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Find-HermesAgentExe' }, $true)
    . ([scriptblock]::Create($exeFinder.Extent.Text))
    $originalLocalAppData = $env:LOCALAPPDATA
    try {
        $env:LOCALAPPDATA = Join-Path $tempRoot 'local'
        $oldRoot = Join-Path $env:LOCALAPPDATA 'hermes\hermes-agent'
        $managed = Join-Path $tempRoot 'managed\revision'
        $payload = Join-Path $managed 'payload'
        foreach ($root in @($oldRoot,$payload)) {
            [void][IO.Directory]::CreateDirectory((Join-Path $root 'hermes_cli'))
            [IO.File]::WriteAllText((Join-Path $root 'pyproject.toml'), '[project]')
        }
        $exe = Join-Path $managed 'venv\Scripts\hermes.exe'
        if ((Find-HermesAgentSourceRoot $exe) -ne [IO.Path]::GetFullPath($payload)) { throw 'Managed Agent source was replaced by an unrelated legacy checkout.' }
        if (Find-HermesAgentSourceRoot (Join-Path $tempRoot 'unknown\hermes.exe')) { throw 'Unknown executable silently adopted the default Agent source.' }
        & {
            $pathExe = Join-Path $oldRoot 'venv\Scripts\hermes.exe'
            foreach ($file in @($exe, $pathExe)) {
                [void][IO.Directory]::CreateDirectory((Split-Path $file -Parent))
                [IO.File]::WriteAllText($file, '')
            }
            function Find-CommandPath { return $pathExe }
            $HermesAgentExe = $null
            $existingWatchdogConfig = @{ hermesAgentExe=$exe }
            $chosen = Find-HermesAgentExe
            if ($chosen -ne [IO.Path]::GetFullPath($exe) -or (Find-HermesAgentSourceRoot $chosen) -ne [IO.Path]::GetFullPath($payload)) {
                throw 'Repair mixed the saved Hermes executable with the Agent on PATH.'
            }
            $HermesAgentExe = $pathExe
            try { Find-HermesAgentExe | Out-Null; throw 'Repair silently accepted a different Agent.' }
            catch { if ($_.Exception.Message -notlike 'A different Hermes Agent*') { throw } }
            $HermesAgentExe = $null
            $existingWatchdogConfig.hermesAgentExe = "$exe.missing"
            try { Find-HermesAgentExe | Out-Null; throw 'Missing saved Agent was silently replaced.' }
            catch { if ($_.Exception.Message -notlike 'Hermes Agent executable was not found*') { throw } }
            $existingWatchdogConfig = $null
            $HermesAgentExe = $managed
            try { Find-HermesAgentExe | Out-Null; throw 'Explicit directory accepted as an Agent executable.' }
            catch { if ($_.Exception.Message -notlike 'Hermes Agent executable was not found*') { throw } }
            $HermesAgentExe = $exe
            if ((Find-HermesAgentExe) -ne [IO.Path]::GetFullPath($exe)) { throw 'Fresh install ignored an explicit Agent.' }
            $HermesAgentExe = $null
            if ((Find-HermesAgentExe) -ne $pathExe) { throw 'Fresh Agent discovery failed.' }
        }
    } finally { $env:LOCALAPPDATA = $originalLocalAppData }
    $fastInstall = $ast.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Install-HermesAgentRuntimeFast' }, $true)
    . ([scriptblock]::Create($fastInstall.Extent.Text))
    try {
        $env:LOCALAPPDATA = Join-Path $tempRoot 'pm-install'
        $releasePolicy = @{ components = @{ 'hermes-agent' = @{ revision = ('a' * 40); ref = 'v0.22.2'; repository = 'NousResearch/hermes-agent' } } }
        $fakeGit = Join-Path $tempRoot 'git-pm.ps1'
        [IO.File]::WriteAllText($fakeGit, @'
if ($args[0] -eq 'clone') {
    $pm = Join-Path $args[-1] 'pm'
    [void][IO.Directory]::CreateDirectory($pm)
    [IO.File]::WriteAllText((Join-Path $pm 'lock.json'), '{}')
} else { 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' }
$global:LASTEXITCODE = 0
'@)
        function Find-GitForClone { return $fakeGit }
        function Find-PythonForHermesAgent { return $nativeGood }
        $rejected = $false
        try { Install-HermesAgentRuntimeFast | Out-Null } catch {
            if ($_.Exception.Message -match 'official package manager.*not supported') { $rejected = $true } else { throw }
        }
        if (-not $rejected) { throw 'Fast installer accepted PM-owned Agent source.' }
        if (Test-Path (Join-Path $env:LOCALAPPDATA 'hermes\hermes-agent\venv')) { throw 'Fast installer created a legacy venv for PM-owned source.' }
    } finally { $env:LOCALAPPDATA = $originalLocalAppData }
    if ($source.IndexOf('stack-hermes-source.py') -lt 0 -or $source.IndexOf('stack-hermes-source.py') -gt $source.IndexOf('$installTransaction = Start-InstallTransaction')) { throw 'Hermes source preflight must happen before installation starts its transaction.' }
    if (-not $source.Contains('Get-WatchdogHermesEnvironment $settings')) { throw 'Generated Hermes launcher must read the shared profile/source/capability configuration.' }
    if ($source -notmatch 'Install-WingetPackage\s+"Python\.Python\.3\.12"\s+"Python 3"') {
        throw 'Python 3.12 winget fallback is missing.'
    }
    if ($source -notmatch '\$python\s*=\s*Find-UsablePythonForHermesGpt') {
        throw 'Python fallback is not re-probed after installation.'
    }
    if ($source -match '\[scriptblock\]::Create\(\$installScript\)') {
        throw 'Hermes Agent installer still executes downloaded PowerShell dynamically.'
    }
    if ($source -notmatch 'hermes\\bin\\hermes\.exe') {
        throw 'Hermes Agent discovery does not include the official %LOCALAPPDATA%\hermes\bin\hermes.exe path.'
    }
    if ($source -match 'hermes-agent\.nousresearch\.com/install\.ps1' -or $source -notmatch 'stack-release-policy\.cjs') {
        throw 'Installation must use the shared pinned release policy, without a floating fallback.'
    }
    if ($source -notmatch '\$commit = \[string\]\$pin\.revision' -or
        $source -notmatch '\$ref = \[string\]\$pin\.ref' -or
        $source -notmatch 'Installing lightweight Hermes Agent MCP runtime' -or
        $source -notmatch '\[string\]\$pin\.repository' -or
        $source -notmatch 'pip install --disable-pip-version-check -e' -or
        $source -notmatch 'hermesAgentExe = if \(\$hermesAgentPath\)' -or
        $source -notmatch 'hermesAgentWorkingDirectory = \$hermesAgentWorkingDirectory') {
        throw 'Hermes Agent fast runtime or explicit runtime identity fields are missing.'
    }
    if ($source -notmatch 'Set-WatchdogNgrokCredential.+\$effectiveNgrokAuthtoken' -or
        $source -notmatch 'Get-WatchdogNgrokCredential.+\$watchdogConfig' -or
        $source -notmatch 'ngrok Auth Token could not be persisted') {
        throw 'Installer does not verify ngrok DPAPI credential persistence after receiving a token.'
    }

    Write-Output 'install-devspace-watchdog Python/runtime/token bootstrap tests passed.'
} finally {
    Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
}
