[CmdletBinding()]
param(
    [string]$InstallDir = "$env:USERPROFILE\.devspace",
    [string]$ManagementPackageRoot,
    [string]$AllowedRoots,
    [string]$PublicBaseUrl,
    [ValidateSet("AgentEndpoint", "CloudEndpoint")]
    [string]$NgrokEndpointMode,
    [string]$NgrokAgentBaseUrl,
    [string]$NgrokBinding,
    [string]$McpNameSuffix,
    [string[]]$RouteAliasMachineNames,
    [string]$CloudEndpointPolicyPath,
    [int]$Port = 7676,
    [string]$NgrokPath,
    [string]$NgrokAuthtoken,
    [string]$NodePath,
    [string]$CliPath,
    [string[]]$Components = @("DevSpace"),
    [string]$HermesRepo,
    [string]$HermesDir = "$env:USERPROFILE\hermes-gpt",
    [string]$PythonPath,
    [string]$MachineName,
    [ValidateNotNullOrEmpty()][string]$HermesAgentExe,
    [int]$HermesPort = 4750,
    [int]$RouterPort = 8765,
    [ValidateSet("Vbs", "PowerShell")]
    [string]$TaskLauncher = "Vbs",
    [switch]$UsePublishedPackage,
    [switch]$InstallTools,
    [switch]$SkipNpmInstall,
    [switch]$SkipHermesInstall,
    [switch]$SkipHermesAgentInstall,
    [switch]$FullAccess,
    [switch]$SkipNgrok,
    [switch]$SkipStart,
    [switch]$InstallWatchdogTray,
    [switch]$UserMode = $InstallWatchdogTray,
    [switch]$NoElevate,
    [switch]$NoLegacyPoller = ($InstallWatchdogTray -and ($UserMode -or $NoElevate)),
    [ValidateSet("minimal", "full", "codex")][string]$DevSpaceToolMode = "minimal",
    [ValidateSet("off", "changes", "full")][string]$DevSpaceWidgets = "off",
    [ValidateSet("On", "Off")][string]$DevSpaceSkills = "Off",
    [ValidateSet("On", "Off")][string]$DevSpaceSubagents = "Off",
    [ValidateSet("stateful", "stateless-json")][string]$DevSpaceMcpTransport = "stateful",
    [ValidateSet("On", "Off")][string]$HermesBridge = "On",
    [ValidateSet("On", "Off")][string]$HermesReadOnlyTools = "On",
    [ValidateSet("On", "Off")][string]$HermesVision = "Off",
    [ValidateSet("On", "Off")][string]$HermesWeb = "Off",
    [ValidateSet("On", "Off")][string]$HermesDiagnostics = "On",
    [ValidateSet("On", "Off")][string]$HermesRunner = "Off",
    [ValidateSet("On", "Off")][string]$HermesRunnerWrite = "Off",
    [ValidateSet("On", "Off")][string]$HermesWorkspaceWrite = "Off",
    [ValidateSet("On", "Off")][string]$HermesMemoryWrite = "Off",
    [ValidateSet("On", "Off")][string]$HermesTerminal = "Off",
    [ValidateSet("On", "Off")][string]$HermesOperator = "Off",
    [ValidateSet("On", "Off")][string]$HermesOperatorDirect = "Off",
    [ValidateSet("On", "Off")][string]$HermesOwnerMode = "Off",
    [ValidateSet("On", "Off")][string]$HermesCron = "Off",
    [ValidateSet("On", "Off")][string]$HermesCronWrite = "Off",
    [ValidateSet("On", "Off")][string]$HermesSkillWrite = "Off",
    [ValidateSet("On", "Off")][string]$HermesPrivateNetwork = "Off",
    [ValidateSet("restricted", "full")][string]$HermesFilesystemScope = "restricted",
    [string[]]$HermesAllowedRoots = @(),
    [string]$CapabilitySelection = ""
)

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "watchdog-task-action.ps1")
. (Join-Path $PSScriptRoot "ngrok-install.ps1")
. (Join-Path $PSScriptRoot "capability-config.ps1")
. (Join-Path $PSScriptRoot "watchdog-install-transaction.ps1")
$script:InstallDocsPath = Join-Path ([System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot "..\.."))) "docs\windows-watchdog.md"

function Fail([string]$message, [string]$fix = "") {
    if ($fix) {
        throw "$message`nFix: $fix"
    }
    throw $message
}

function Get-ListenOwnerDetails([int]$listenPort) {
    @(
        Get-NetTCPConnection -LocalPort $listenPort -State Listen -ErrorAction SilentlyContinue |
            Select-Object -ExpandProperty OwningProcess -Unique |
            Where-Object { $_ -and $_ -ne 0 } |
            ForEach-Object { Get-CimInstance Win32_Process -Filter "ProcessId=$_" -ErrorAction SilentlyContinue }
    )
}

function Assert-FixedPortOwnership([int]$listenPort, [string]$serviceName, [string[]]$expectedPaths) {
    foreach ($owner in Get-ListenOwnerDetails $listenPort) {
        $command = [string]$owner.CommandLine
        $isExpected = @($expectedPaths | Where-Object {
            $_ -and $command.IndexOf([string]$_, [System.StringComparison]::OrdinalIgnoreCase) -ge 0
        }).Count -gt 0
        if (-not $isExpected) {
            Fail "FIXED PORT CONFLICT: $serviceName requires 127.0.0.1:$listenPort, owned by PID $($owner.ProcessId) ($($owner.Name)), command=$command." "Stop or reconfigure that process, then rerun. This installer will not move the service port, stop the owner, or rewrite dependent public routes and clients."
        }
    }
}

function Find-AvailableLoopbackPort([int]$preferredPort, [string[]]$expectedCommandFragments = @()) {
    for ($candidate = $preferredPort; $candidate -lt ($preferredPort + 100); $candidate++) {
        $owners = @(Get-ListenOwnerDetails $candidate)
        if ($owners.Count -eq 0) {
            return $candidate
        }
        if ($candidate -eq $preferredPort -and $expectedCommandFragments.Count -and
            @($owners | Where-Object {
                $command = [string]$_.CommandLine
                @($expectedCommandFragments | Where-Object {
                    $_ -and $command.IndexOf([string]$_, [System.StringComparison]::OrdinalIgnoreCase) -ge 0
                }).Count -eq 0
            }).Count -eq 0) {
            return $candidate
        }
    }
    Fail "No available loopback port was found for the ngrok inspection UI in the range $preferredPort-$($preferredPort + 99)." "Free one port in that range and rerun."
}

function Test-IsElevated {
    $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object System.Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Restart-ElevatedIfNeeded {
    if ((Test-IsElevated) -or $UserMode -or $NoElevate) {
        return
    }

    $args = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "`"$PSCommandPath`"")
    foreach ($entry in $PSBoundParameters.GetEnumerator()) {
        if ($entry.Key -eq "NoElevate") {
            continue
        }
        if ($entry.Value -is [switch]) {
            if ($entry.Value.IsPresent) {
                $args += "-$($entry.Key)"
            }
        } elseif ($entry.Value -is [array]) {
            $args += "-$($entry.Key)"
            foreach ($item in $entry.Value) {
                $args += "`"$item`""
            }
        } else {
            $args += "-$($entry.Key)"
            $args += "`"$($entry.Value)`""
        }
    }
    $args += "-NoElevate"

    Write-Host "Requesting administrator permission to install tools and register the Highest scheduled task..."
    try {
        $process = Start-Process -FilePath "powershell.exe" -ArgumentList ($args -join " ") -Verb RunAs -Wait -PassThru
    } catch {
        Fail "Administrator permission was not granted." "Approve the UAC prompt, or rerun with -UserMode for a current-user install."
    }
    exit $process.ExitCode
}

function Refresh-Path {
    $machinePath = [Environment]::GetEnvironmentVariable("Path", "Machine")
    $userPath = [Environment]::GetEnvironmentVariable("Path", "User")
    $env:Path = "$machinePath;$userPath"
}

function Find-CommandPath([string]$name) {
    Refresh-Path
    $command = Get-Command $name -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($command) {
        return $command.Source
    }
    return $null
}

function Install-WingetPackage([string]$packageId, [string]$displayName) {
    $winget = Find-CommandPath "winget.exe"
    if (-not $winget) {
        Fail "$displayName is missing and winget.exe is not available." "Install App Installer/winget first, install $displayName manually, or run on Windows 10/11 with winget available."
    }

    Write-Host "Installing $displayName with winget..."
    $scope = @()
    if ($UserMode -or $NoElevate) { $scope = @('--scope', 'user', '--disable-interactivity') }
    & $winget install --id $packageId --exact --source winget @scope --accept-package-agreements --accept-source-agreements 2>&1 | Out-Host
    $wingetExitCode = $LASTEXITCODE
    if ($wingetExitCode -ne 0) {
        if ($UserMode -or $NoElevate) {
            Fail "WinGet could not install $displayName for this user (exit $wingetExitCode)." "Use an approved per-user installation of $displayName, then reopen Setup."
        }
        Fail "winget failed to install $displayName ($packageId)." "Open PowerShell as Administrator and rerun with -InstallTools, or install $displayName manually and rerun this installer."
    }
    Refresh-Path
}

function Ensure-Command([string]$name, [string]$packageId, [string]$displayName) {
    $path = Find-CommandPath $name
    if ($path) {
        return $path
    }
    if (-not $InstallTools) {
        Fail "$displayName is missing." "Rerun the same command with -InstallTools, or install $displayName manually and open a new PowerShell window."
    }
    Install-WingetPackage $packageId $displayName
    $path = Find-CommandPath $name
    if (-not $path) {
        Fail "$displayName was installed but $name is still not on PATH." "Close and reopen PowerShell, then rerun this installer. If this is ngrok or Python, you can also pass -NgrokPath or -PythonPath."
    }
    return $path
}

function New-OwnerToken {
    $bytes = New-Object byte[] 32
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $rng.GetBytes($bytes)
    } finally {
        $rng.Dispose()
    }
    return [Convert]::ToBase64String($bytes).TrimEnd("=").Replace("+", "-").Replace("/", "_")
}

function Read-JsonFile([string]$path) {
    if (-not (Test-Path -LiteralPath $path)) {
        return $null
    }
    $text = [IO.File]::ReadAllText($path)
    if ($text -notmatch '^\s*\{') { throw "Expected a JSON object in $path." }
    return $text | ConvertFrom-Json
}

function Write-JsonFile([string]$path, $value, [int]$depth = 40) {
    $json = ($value | ConvertTo-Json -Depth $depth) + [Environment]::NewLine
    [System.IO.File]::WriteAllText($path, $json, [System.Text.UTF8Encoding]::new($false))
}

function Split-Roots([string]$rootsText) {
    @(
        $rootsText -split "[;,]" |
            ForEach-Object { $_.Trim() } |
            Where-Object { $_ } |
            ForEach-Object { [System.IO.Path]::GetFullPath($_) }
    )
}

function Resolve-NodeRealPath([string]$Path) {
    if (-not $NodePath -or -not [IO.File]::Exists($NodePath)) { return "" }
    try {
        $value = & $NodePath -e 'const fs=require("node:fs");process.stdout.write(fs.realpathSync.native(process.argv[1]));' $Path 2>$null
        if ($LASTEXITCODE -eq 0 -and $value) { return ([string]$value).Trim() }
    } catch {}
    return ""
}

function Test-PathInsideTextRoot([string]$Path, [string]$Root) {
    $p = $Path.TrimEnd('\','/'); $r = $Root.TrimEnd('\','/')
    return $p.Equals($r, [StringComparison]::OrdinalIgnoreCase) -or $p.StartsWith($r + '\', [StringComparison]::OrdinalIgnoreCase)
}

function Get-FullAccessRoots {
    $roots = @(Get-PSDrive -PSProvider FileSystem | Where-Object { $_.Root } | ForEach-Object { $_.Root })
    if ($env:OS -eq 'Windows_NT') {
        $mappings = @(Get-SmbMapping -ErrorAction SilentlyContinue | Where-Object { $_.LocalPath -and $_.RemotePath })
        foreach ($mapping in $mappings) {
            $roots += [string]$mapping.RemotePath
            $localRoot = ([string]$mapping.LocalPath).TrimEnd('\') + '\'
            $canonicalRoot = Resolve-NodeRealPath $localRoot
            if ($canonicalRoot) { $roots += $canonicalRoot }
            if (-not $canonicalRoot -or -not $canonicalRoot.StartsWith('\\')) { continue }
            foreach ($child in @(Get-ChildItem -LiteralPath $localRoot -Directory -Force -ErrorAction SilentlyContinue)) {
                $target = Resolve-NodeRealPath $child.FullName
                if ($target -and $target.StartsWith('\\') -and -not (Test-PathInsideTextRoot $target $canonicalRoot)) { $roots += $target }
            }
        }
    }
    @($roots | Where-Object { $_ } | Select-Object -Unique)
}

function ConvertTo-Slug([string]$value) {
    ($value.Trim().ToLowerInvariant() -replace "[^a-z0-9]+", "-" -replace "^-+|-+$", "")
}

function Get-ComponentList {
    $valid = @("DevSpace", "Hermes")
    $result = @()
    foreach ($component in @($Components)) {
        foreach ($part in ([string]$component -split ",")) {
            $name = $part.Trim()
            if (-not $name) {
                continue
            }
            if ($valid -notcontains $name) {
                Fail "Invalid component '$name'." "Use -Components DevSpace, -Components Hermes, or -Components DevSpace,Hermes."
            }
            $result += $name
        }
    }
    if ($result.Count -eq 0) {
        Fail "At least one component is required." "Use -Components DevSpace, -Components Hermes, or -Components DevSpace,Hermes."
    }
    return $result | Select-Object -Unique
}

function Test-Component([string]$name) {
    return @($componentList) -contains $name
}

function Invoke-Checked([scriptblock]$command, [string]$message) {
    $previousErrorActionPreference = $ErrorActionPreference
    try {
        # Windows PowerShell 5.1 can surface native stderr as ErrorRecord objects.
        # Git, winget and other healthy tools routinely write progress/status to stderr,
        # so native command success must be decided by exit code, not stderr presence.
        $ErrorActionPreference = 'Continue'
        & $command
        $nativeExitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previousErrorActionPreference
    }
    if ($nativeExitCode -ne 0) {
        Fail $message "Review the command output above, fix that tool-specific error, then rerun the same installer command."
    }
}

function Complete-HermesWheelInstall($python, $source, $pin, $wheel, $pending, $checkBuild) {
    $buildArgs = @('-I', '-B', '-X', 'utf8', $checkBuild, $source, $pin.version, $pin.wheelSha256)
    Invoke-Checked { & $python @buildArgs --before-install } 'Hermes GPT build conflict. Preserve the unfinished directory and select a clean location.'
    Invoke-Checked { & $python -I -m pip install --disable-pip-version-check $wheel } 'Pinned Hermes GPT wheel installation failed.'
    Invoke-Checked { & $python @buildArgs } 'Installed Hermes GPT build could not be verified. Installation remains pending.'
    if ([IO.File]::ReadAllText($pending) -cne $pin.revision) { Fail 'Hermes installation marker changed. Preserving the current state.' }
    [IO.File]::Delete($pending)
}

function Find-HermesAgentExe {
    $savedExe = [string]$existingWatchdogConfig.hermesAgentExe
    if ($savedExe -or $HermesAgentExe) {
        $selected = if ($HermesAgentExe) { $HermesAgentExe } else { $savedExe }
        $selected = [IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($selected))
        if ($savedExe -and $HermesAgentExe -and $selected -ne [IO.Path]::GetFullPath($savedExe)) {
            Fail 'A different Hermes Agent is already configured.' 'Use the existing executable for repair. A version switch requires a separate profile upgrade and rollback.'
        }
        if (-not [IO.File]::Exists($selected)) { Fail "Hermes Agent executable was not found: $selected" }
        return $selected
    }

    $command = Find-CommandPath "hermes.exe"
    if ($command) {
        return $command
    }

    foreach ($localExe in @(
        (Join-Path $env:LOCALAPPDATA "hermes\bin\hermes.exe"),
        (Join-Path $env:LOCALAPPDATA "hermes\hermes-agent\venv\Scripts\hermes.exe"),
        (Join-Path $env:LOCALAPPDATA "hermes\hermes-agent\.venv\Scripts\hermes.exe")
    )) {
        if ([IO.File]::Exists($localExe)) {
            return $localExe
        }
    }

    return $null
}

function Find-HermesAgentSourceRoot([string]$exe) {
    $candidates = New-Object System.Collections.Generic.List[string]
    if ($exe) {
        try {
            $scripts = Split-Path ([IO.Path]::GetFullPath($exe)) -Parent
            $venv = Split-Path $scripts -Parent
            $runtime = Split-Path $venv -Parent
            [void]$candidates.Add($runtime)
            [void]$candidates.Add((Join-Path $runtime 'payload'))
            if ([IO.Path]::GetFullPath($exe) -eq (Join-Path $env:LOCALAPPDATA 'hermes\bin\hermes.exe')) {
                [void]$candidates.Add((Join-Path $env:LOCALAPPDATA 'hermes\hermes-agent'))
            }
        } catch { }
    }
    foreach ($candidate in @($candidates | Select-Object -Unique)) {
        if ($candidate -and [IO.File]::Exists((Join-Path $candidate 'pyproject.toml')) -and
            [IO.Directory]::Exists((Join-Path $candidate 'hermes_cli'))) {
            return [IO.Path]::GetFullPath($candidate)
        }
    }
    return ''
}

function Test-PythonForHermesAgent([string]$candidate) {
    if (-not (Test-PythonForHermesGpt $candidate)) { return $false }
    try {
        $versionText = @(& $candidate -c 'import platform; print(platform.python_version())' 2>$null | Where-Object { $_ }) | Select-Object -First 1
        if (-not $versionText) { return $false }
        $version = [version]([string]$versionText).Trim()
        return $version -ge [version]'3.11' -and $version -lt [version]'3.14'
    } catch { return $false }
}

function Find-PythonForHermesAgent {
    $python = Find-UsablePythonForHermesGpt
    if (Test-PythonForHermesAgent $python) { return $python }
    if ($InstallTools) {
        Install-WingetPackage "Python.Python.3.12" "Python 3.12"
        $python = Find-UsablePythonForHermesGpt
        if (Test-PythonForHermesAgent $python) { return $python }
    }
    return $null
}

function Install-HermesAgentRuntimeFast {
    $pin = $releasePolicy.components.'hermes-agent'
    $commit = [string]$pin.revision
    $ref = [string]$pin.ref
    $repositoryUrl = 'https://github.com/' + [string]$pin.repository + '.git'
    $hermesHome = Join-Path $env:LOCALAPPDATA 'hermes'
    $target = Join-Path $hermesHome 'hermes-agent'
    if ([IO.Directory]::Exists($target)) { return $null }
    $git = Find-GitForClone
    $python = Find-PythonForHermesAgent
    if (-not $git -or -not $python) { return $null }

    [void][IO.Directory]::CreateDirectory($hermesHome)
    try {
        Write-Host "Installing lightweight Hermes Agent MCP runtime (pinned $($commit.Substring(0,8)))..."
        Invoke-Checked { & $git clone --depth=1 --branch $ref --single-branch -- $repositoryUrl $target 2>&1 | Out-Host } "Hermes Agent fast clone failed."
        $head = (& $git -C $target rev-parse HEAD).Trim()
        if ($LASTEXITCODE -ne 0 -or $head -cne $commit) { throw "Hermes Agent pinned commit verification failed." }
        if (Test-Path -LiteralPath (Join-Path $target 'pm\lock.json')) { throw 'Hermes Agent official package manager is not supported by this fast installer; the existing service is preserved.' }

        $venv = Join-Path $target 'venv'
        Invoke-Checked { & $python -m venv $venv 2>&1 | Out-Host } "Hermes Agent fast venv creation failed."
        $venvPython = Join-Path $venv 'Scripts\python.exe'
        $exe = Join-Path $venv 'Scripts\hermes.exe'
        Invoke-Checked { & $venvPython -m pip install --disable-pip-version-check -e $target 2>&1 | Out-Host } "Hermes Agent fast runtime dependency install failed."
        Invoke-Checked { & $venvPython -c 'import hermes_cli.main' 2>&1 | Out-Host } "Hermes Agent fast runtime import smoke failed."
        if (-not [IO.File]::Exists($exe)) { throw "Hermes Agent fast runtime did not create hermes.exe." }
        Invoke-Checked { & $exe --help | Out-Null } "Hermes Agent fast runtime CLI smoke failed."
        Write-Host "Lightweight Hermes Agent MCP runtime ready."
        return [IO.Path]::GetFullPath($exe)
    } catch {
        throw ("Pinned Hermes Agent installation failed; candidate files retained at $target. No alternate release was installed. " + $_.Exception.Message)
    }
}

function Install-HermesAgentIfNeeded {
    if (-not $installHermes) {
        return $null
    }

    $exe = Find-HermesAgentExe
    if ($exe -or $SkipHermesInstall) {
        return $exe
    }
    if ($SkipHermesAgentInstall) {
        Fail "Hermes Agent is missing." "Remove -SkipHermesAgentInstall so the installer can install it, install Hermes Agent manually, or use -Components DevSpace."
    }

    $exe = Install-HermesAgentRuntimeFast
    if ($exe) { return $exe }

    Fail 'Pinned Hermes Agent prerequisites or target directory are not ready.' 'Preserve the existing directory and select a verified runtime explicitly.'
}

function Find-GitForClone {
    $command = Find-CommandPath "git.exe"
    if ($command) {
        return $command
    }

    $hermesGit = Join-Path $env:LOCALAPPDATA "hermes\git\cmd\git.exe"
    if (Test-Path -LiteralPath $hermesGit) {
        return $hermesGit
    }

    if ($InstallTools) {
        Install-WingetPackage "Git.Git" "Git for Windows"
        return Ensure-Command "git.exe" "Git.Git" "Git for Windows"
    }
    Fail "Git is missing." "Rerun with -InstallTools, install Git for Windows manually, or install Hermes Agent before selecting -Components Hermes."
}

function Test-PythonForHermesGpt([string]$candidate, [version]$minimumVersion = '3.10') {
    if (-not $candidate) {
        return $false
    }

    $normalized = [string]$candidate
    if ($normalized -match '(?i)\\Microsoft\\WindowsApps\\python(?:3)?\.exe$') {
        return $false
    }
    if (-not (Test-Path -LiteralPath $normalized)) {
        return $false
    }

    try {
        $versionOutput = @(& $normalized -c 'import platform; print(platform.python_version())' 2>$null)
        $pythonExitCode = $LASTEXITCODE
        $versionText = @($versionOutput | Where-Object { $_ }) | Select-Object -First 1
        if ($pythonExitCode -ne 0 -or -not $versionText) {
            return $false
        }
        return ([version]([string]$versionText).Trim()) -ge $minimumVersion
    } catch {
        return $false
    }
}

function Find-UsablePythonForHermesGpt([version]$minimumVersion = '3.10') {
    Refresh-Path
    $candidates = New-Object System.Collections.Generic.List[string]
    function Add-PythonCandidate([string]$candidate) {
        if ($candidate) { [void]$candidates.Add([string]$candidate) }
    }

    foreach ($candidate in @(
        (Join-Path $env:LOCALAPPDATA "hermes\hermes-agent\venv\Scripts\python.exe"),
        (Join-Path $env:LOCALAPPDATA "hermes\hermes-agent\.venv\Scripts\python.exe"),
        (Join-Path $env:LOCALAPPDATA "Programs\Python\Python312\python.exe"),
        (Join-Path $env:ProgramFiles "Python312\python.exe")
    )) { Add-PythonCandidate $candidate }

    foreach ($registryRoot in @(
        'HKCU:\Software\Python\PythonCore',
        'HKLM:\Software\Python\PythonCore',
        'HKLM:\Software\WOW6432Node\Python\PythonCore'
    )) {
        if (-not (Test-Path -LiteralPath $registryRoot)) { continue }
        foreach ($versionKey in @(Get-ChildItem -LiteralPath $registryRoot -ErrorAction SilentlyContinue)) {
            $installKey = Join-Path $versionKey.PSPath 'InstallPath'
            if (-not (Test-Path -LiteralPath $installKey)) { continue }
            $install = Get-ItemProperty -LiteralPath $installKey -ErrorAction SilentlyContinue
            Add-PythonCandidate ([string]$install.ExecutablePath)
            $defaultInstall = [string](Get-ItemPropertyValue -LiteralPath $installKey -Name '(default)' -ErrorAction SilentlyContinue)
            if ($defaultInstall) { Add-PythonCandidate (Join-Path $defaultInstall 'python.exe') }
        }
    }

    foreach ($parent in @(
        (Join-Path $env:LOCALAPPDATA 'Programs\Python'),
        $env:ProgramFiles,
        ${env:ProgramFiles(x86)},
        (Join-Path $env:LOCALAPPDATA 'hermes\tools')
    )) {
        if (-not $parent -or -not (Test-Path -LiteralPath $parent)) { continue }
        foreach ($directory in @(Get-ChildItem -LiteralPath $parent -Directory -ErrorAction SilentlyContinue | Where-Object {
            $_.Name -match '^(?:Python|python-)'
        })) {
            Add-PythonCandidate (Join-Path $directory.FullName 'python.exe')
        }
    }

    $pyLauncher = Find-CommandPath 'py.exe'
    if ($pyLauncher) {
        foreach ($line in @(& $pyLauncher -0p 2>$null)) {
            if ([string]$line -match '([A-Za-z]:\\.*python(?:\.exe)?)\s*$') { Add-PythonCandidate $Matches[1].Trim() }
        }
    }

    foreach ($command in @(Get-Command python.exe -All -ErrorAction SilentlyContinue)) {
        if ($command.Source) { Add-PythonCandidate ([string]$command.Source) }
    }

    foreach ($candidate in @($candidates | Select-Object -Unique)) {
        if (Test-PythonForHermesGpt $candidate $minimumVersion) {
            return [System.IO.Path]::GetFullPath($candidate)
        }
    }
    return $null
}

function Get-ReusableHermesRuntime([string]$Directory, [string]$RequestedPython, $Installed, [bool]$RequireExisting) {
    # Only inherit paths for the same checkout. A managed pair can keep its
    # interpreter outside the source tree, even when a local .venv also exists.
    $installedRoot = [string]$Installed.hermesWorkingDirectory
    if (-not $installedRoot -and $Installed.hermesServer) {
        $installedRoot = [IO.Path]::GetDirectoryName([string]$Installed.hermesServer)
    }
    $sameRoot = $installedRoot -and [IO.Path]::GetFullPath($installedRoot).TrimEnd('\') -ieq [IO.Path]::GetFullPath($Directory).TrimEnd('\')
    $server = if ($sameRoot -and $Installed.hermesServer) { [string]$Installed.hermesServer } else { Join-Path $Directory 'server.py' }
    $python = if ($RequestedPython) { $RequestedPython }
              elseif ($sameRoot -and $Installed.hermesPython) { [string]$Installed.hermesPython }
              else { Join-Path $Directory '.venv\Scripts\python.exe' }
    if ([IO.File]::Exists($server) -and [IO.File]::Exists($python)) {
        return [pscustomobject]@{ server=[IO.Path]::GetFullPath($server); python=[IO.Path]::GetFullPath($python) }
    }
    if ($RequireExisting -or ($sameRoot -and $Installed.hermesEnabled) -or ($RequestedPython -and [IO.File]::Exists($server))) {
        Fail 'The selected Hermes GPT server or Python runtime is missing.' 'Check the existing paths or explicitly supply the matching -HermesDir and -PythonPath.'
    }
    return $null
}

function Find-PythonForHermesGpt([version]$minimumVersion) {
    if ($PythonPath) {
        $explicit = [System.IO.Path]::GetFullPath($PythonPath)
        if (Test-PythonForHermesGpt $explicit $minimumVersion) {
            return $explicit
        }
        Fail "The configured Python runtime is missing or incompatible: $explicit" "Use Python $minimumVersion or newer, or omit -PythonPath for automatic discovery."
    }

    $python = Find-UsablePythonForHermesGpt $minimumVersion
    if ($python) {
        return $python
    }

    if ($InstallTools) {
        Install-WingetPackage "Python.Python.3.12" "Python 3"
        $python = Find-UsablePythonForHermesGpt $minimumVersion
        if ($python) {
            return $python
        }
        Fail "Python 3.12 was installed, but no usable Python runtime was found." "Pass -PythonPath with the full path to Python $minimumVersion or newer."
    }
    Fail "Python $minimumVersion or newer is required." "Rerun with -InstallTools or pass -PythonPath with a compatible runtime."
}

function Get-UrlOrigin([string]$Url) {
    try {
        $uri = [Uri]$Url
    } catch {
        Fail "Invalid URL: $Url" 'Use a full origin such as https://example.ngrok-free.dev. Do not pass /mcp here.'
    }
    if (-not $uri.Scheme -or -not $uri.Host) {
        Fail "Invalid URL: $Url" 'Use a full origin such as https://example.ngrok-free.dev. Do not pass /mcp here.'
    }
    return $uri.GetLeftPart([System.UriPartial]::Authority).TrimEnd("/")
}

function Join-UrlPath([string]$Origin, [string]$Path) {
    return "$($Origin.TrimEnd("/"))/$($Path.TrimStart("/"))"
}

function Join-McpRouteName([string]$BaseName, [string]$Suffix) {
    $suffixSlug = ConvertTo-Slug $Suffix
    if (-not $suffixSlug) {
        return $BaseName
    }
    return "${BaseName}_$suffixSlug"
}

function New-NgrokCloudEndpointRule([string]$MachineSlug, [string]$InternalUrl) {
    $machinePrefix = "/$MachineSlug/"
    $wellKnownPrefix = "/.well-known/oauth-authorization-server/$MachineSlug/"
    $protectedResourcePrefix = "/.well-known/oauth-protected-resource/$MachineSlug/"
@"
- name: DevSpace $MachineSlug router
  expressions:
    - req.url.path.startsWith("$machinePrefix") || req.url.path.startsWith("$wellKnownPrefix") || req.url.path.startsWith("$protectedResourcePrefix")
  actions:
    - type: forward-internal
      config:
        url: $InternalUrl
"@
}

function New-NgrokCloudEndpointPolicy([string]$MachineSlug, [string]$InternalUrl) {
    $rule = New-NgrokCloudEndpointRule $MachineSlug $InternalUrl
@"
on_http_request:
$($rule -replace "(?m)^", "  ")
"@
}

if ($InstallWatchdogTray -and $SkipStart) {
    Fail "-InstallWatchdogTray cannot be combined with -SkipStart." "Run the opt-in Tray migration only when it may start the Tray and prove readiness."
}
if ($NoLegacyPoller -and -not $InstallWatchdogTray) {
    Fail "-NoLegacyPoller requires -InstallWatchdogTray." "Tray-only mode needs the persistent Tray to own monitoring and recovery."
}
if ($NoLegacyPoller -and -not ($UserMode -or $NoElevate)) {
    Fail "-NoLegacyPoller is intended for UserMode/NoElevate installs." "Use -UserMode -InstallWatchdogTray -NoLegacyPoller on standard-user company PCs."
}
Restart-ElevatedIfNeeded

$repoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot "..\.."))
$InstallDir = [System.IO.Path]::GetFullPath($InstallDir)
$HermesDir = [System.IO.Path]::GetFullPath($HermesDir)
New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null
. (Join-Path $PSScriptRoot 'stack-operation.ps1')
$installLease = Enter-StackOperation -InstallDir $InstallDir
$installTransaction = $null
$priorControlRunning = $false
try {
$configPath = Join-Path $InstallDir "config.json"
$jsoncPath = Join-Path $InstallDir "config.jsonc"
$usesJsonc = [IO.File]::Exists($jsoncPath)
$hadJsonc = $usesJsonc
$hadLegacyConfig = [IO.File]::Exists($configPath)
$jsoncHelper = Join-Path $PSScriptRoot 'stack-jsonc-settings.cjs'
if ($usesJsonc) { $configPath = $jsoncPath }
$authPath = Join-Path $InstallDir "auth.json"
$watchdogConfigPath = Join-Path $InstallDir "devspace-watchdog.config.json"
if (-not [IO.File]::Exists($configPath) -and -not [IO.File]::Exists($watchdogConfigPath) -and
    ([IO.File]::Exists($authPath) -or [IO.File]::Exists((Join-Path $InstallDir 'config.json.v1.0.bak')))) {
    Fail 'Found existing DevSpace data without its configuration. Recover the settings before installing.'
}
$existingConfig = if (-not $usesJsonc) { Read-JsonFile $configPath }
$existingAuth = Read-JsonFile $authPath
$existingWatchdogConfig = Read-JsonFile $watchdogConfigPath
# Parameters omitted by the caller retain the effective installed value. Keep
# installed components even when only an additional component was selected.
$componentList = @(Get-ComponentList)
if ($existingWatchdogConfig.devspaceEnabled) { $componentList += 'DevSpace' }
if ($existingWatchdogConfig.hermesEnabled) { $componentList += 'Hermes' }
$componentList = @($componentList | Select-Object -Unique)
$installDevSpace = Test-Component 'DevSpace'
$installHermes = Test-Component 'Hermes'
$useRouter = $installDevSpace -or $installHermes
$installedParameters = @{
    Port='port'; HermesPort='hermesPort'; RouterPort='routerPort'; NodePath='nodePath'; CliPath='cliPath';
    HermesDir='hermesWorkingDirectory'; NgrokPath='ngrokPath';
    MachineName='machineSlug'; McpNameSuffix='mcpNameSuffix'; RouteAliasMachineNames='routeAliasMachineNames';
    NgrokEndpointMode='ngrokEndpointMode'; NgrokAgentBaseUrl='ngrokAgentBaseUrl'; NgrokBinding='ngrokBinding';
    CloudEndpointPolicyPath='cloudEndpointPolicyPath'; FullAccess='fullAccess'
}
foreach ($entry in $installedParameters.GetEnumerator()) {
    $property = if ($existingWatchdogConfig) { $existingWatchdogConfig.PSObject.Properties[$entry.Value] } else { $null }
    if (-not $PSBoundParameters.ContainsKey($entry.Key) -and $property -and $null -ne $property.Value -and [string]$property.Value -ne '') {
        Set-Variable -Name $entry.Key -Value $property.Value
    }
}
if (-not $PSBoundParameters.ContainsKey('HermesDir') -and -not $existingWatchdogConfig.hermesWorkingDirectory -and $existingWatchdogConfig.hermesServer) {
    $HermesDir = [IO.Path]::GetDirectoryName([string]$existingWatchdogConfig.hermesServer)
}
if ($usesJsonc) {
    if (-not $NodePath) { $NodePath = (Get-Command node.exe -ErrorAction Stop).Source }
    if ($installDevSpace -and (-not $CliPath -or -not [IO.File]::Exists($CliPath))) {
        Fail 'Existing DevSpace JSONC settings require the installed runtime path. Supply its CliPath before changing the installation.'
    }
    $existingConfig = Invoke-WatchdogNativeAndWait $NodePath @($jsoncHelper,'read',$configPath) -ReadOutput | ConvertFrom-Json
    if (-not $PSBoundParameters.ContainsKey('Port') -and -not $existingWatchdogConfig.port) { $Port = $existingConfig.port }
}
if (-not $PSBoundParameters.ContainsKey('SkipNgrok') -and $existingWatchdogConfig -and $existingWatchdogConfig.manageNgrok -eq $false) { $SkipNgrok = $true }
$pendingHermesWheel = Join-Path $HermesDir '.git\oneclick-pending-wheel'
if ($installHermes) {
    if ([IO.File]::Exists($pendingHermesWheel)) {
        if ($SkipHermesInstall) { Fail 'Cannot skip an unfinished Hermes GPT installation.' 'Rerun without -SkipHermesInstall to verify and finish the pinned installation.' }
    } else {
        $reusedHermes = Get-ReusableHermesRuntime $HermesDir $PythonPath $existingWatchdogConfig ([bool]$SkipHermesInstall)
        if ($reusedHermes) { $SkipHermesInstall = $true }
    }
}
$MachineName = if ($MachineName) { $MachineName } else { [System.Net.Dns]::GetHostName() }
$machineSlug = ConvertTo-Slug $MachineName
if (-not $machineSlug) { Fail 'Missing machine name.' 'Pass a URL-safe MachineName.' }
$capabilityParameters = @{
    DevSpaceToolMode='toolMode'; DevSpaceWidgets='widgets'; DevSpaceSkills='skills'; DevSpaceSubagents='subagents'; DevSpaceMcpTransport='mcpTransport';
    HermesBridge='bridge'; HermesReadOnlyTools='readOnlyTools'; HermesVision='vision'; HermesWeb='web'; HermesDiagnostics='diagnostics';
    HermesRunner='runner'; HermesRunnerWrite='runnerWrite'; HermesWorkspaceWrite='workspaceWrite'; HermesMemoryWrite='memoryWrite'; HermesTerminal='terminal';
    HermesOperator='operator'; HermesOperatorDirect='operatorDirect'; HermesOwnerMode='ownerMode'; HermesCron='cron'; HermesCronWrite='cronWrite';
    HermesSkillWrite='skillWrite'; HermesPrivateNetwork='privateNetwork'; HermesFilesystemScope='filesystemScope'; HermesAllowedRoots='allowedRoots'
}
foreach ($entry in $capabilityParameters.GetEnumerator()) {
    if ($PSBoundParameters.ContainsKey($entry.Key)) { continue }
    if ($hadJsonc -and $entry.Key -in @('DevSpaceSkills','DevSpaceSubagents')) {
        $nativeValue = $existingConfig.($entry.Value + 'Enabled')
        if ($null -ne $nativeValue) {
            Set-Variable -Name $entry.Key -Value $(if ($nativeValue) { 'On' } else { 'Off' })
            continue
        }
    }
    $group = if ($entry.Key.StartsWith('DevSpace')) { $existingWatchdogConfig.capabilities.devspace } else { $existingWatchdogConfig.capabilities.hermes }
    $property = if ($group) { $group.PSObject.Properties[$entry.Value] } else { $null }
    if ($property) {
        $value = if ($property.Value -is [bool]) { if ($property.Value) { 'On' } else { 'Off' } } else { $property.Value }
        Set-Variable -Name $entry.Key -Value $value
    }
}
if (-not $PSBoundParameters.ContainsKey("DevSpaceMcpTransport")) {
    $existingTransport = [string]$existingWatchdogConfig.capabilities.devspace.mcpTransport
    if ($existingTransport -in @("stateful", "stateless-json")) {
        $DevSpaceMcpTransport = $existingTransport
    }
}
if (($installDevSpace -and $Port -eq $RouterPort) -or ($installHermes -and $HermesPort -eq $RouterPort) -or
    ($installDevSpace -and $installHermes -and $Port -eq $HermesPort)) {
    Fail "DevSpace, Hermes-GPT, and router ports must be distinct." "Choose three fixed, non-overlapping ports and update their dependent routes and clients explicitly."
}
if ($installDevSpace) {
    Assert-FixedPortOwnership $Port "DevSpace" @([string]$existingWatchdogConfig.cliPath)
}
if ($installHermes) {
    Assert-FixedPortOwnership $HermesPort "Hermes-GPT" @([string]$existingWatchdogConfig.hermesServer, [string]$existingWatchdogConfig.hermesCommand)
}
if ($useRouter) {
    Assert-FixedPortOwnership $RouterPort "MCP router" @([string]$existingWatchdogConfig.routerPath)
}
foreach ($entry in (ConvertFrom-CapabilitySelection $CapabilitySelection).GetEnumerator()) {
    Set-Variable -Name $entry.Key -Value $entry.Value
}
$devspaceCapabilities = New-DevSpaceCapabilityConfig $DevSpaceToolMode $DevSpaceWidgets $DevSpaceSkills $DevSpaceSubagents $DevSpaceMcpTransport
$hermesCapabilities = New-HermesCapabilityConfig `
    $HermesBridge $HermesReadOnlyTools $HermesVision $HermesWeb $HermesDiagnostics `
    $HermesRunner $HermesRunnerWrite $HermesWorkspaceWrite $HermesMemoryWrite $HermesTerminal `
    $HermesOperator $HermesOperatorDirect $HermesOwnerMode $HermesCron $HermesCronWrite `
    $HermesSkillWrite $HermesPrivateNetwork $HermesFilesystemScope $HermesAllowedRoots

$needsNode = $installDevSpace -or $useRouter

if ($needsNode -and -not $NodePath) {
    $NodePath = Ensure-Command "node.exe" "OpenJS.NodeJS.LTS" "Node.js LTS"
}
if ($needsNode) {
    if (-not [IO.File]::Exists($NodePath)) { Fail "Configured Node.js was not found: $NodePath" }
    $nodeVersion = [version](& $NodePath -p 'process.versions.node')
    if ($LASTEXITCODE -ne 0 -or $nodeVersion -lt [version]'22.19' -or $nodeVersion -ge [version]'27.0') { Fail 'Node.js must be >=22.19 and <27.' 'Select a compatible Node installation; the existing runtime was not replaced.' }
    $policyArgs = @((Join-Path $PSScriptRoot 'stack-release-policy.cjs'))
    if ($installHermes -and -not $SkipHermesInstall) { $policyArgs += '--check-hermes-bundle' }
    $releaseOutput = & $NodePath @policyArgs
    if ($LASTEXITCODE -ne 0) { Fail 'Release component policy is missing or invalid.' }
    $releasePolicy = $releaseOutput | ConvertFrom-Json
    Write-Host "Release channel: $($releasePolicy.channel); component set: $($releasePolicy.id)"
}
if ($installDevSpace -and -not $CliPath) {
    $npmPath = Ensure-Command "npm.cmd" "OpenJS.NodeJS.LTS" "npm"
}
$hermesAgentPath = Install-HermesAgentIfNeeded
$hermesAgentWorkingDirectory = if ($hermesAgentPath) { Find-HermesAgentSourceRoot $hermesAgentPath } else { '' }

$ngrokWebAddrSupported = $false
if (-not $SkipNgrok) {
    if (-not $NgrokPath) { $NgrokPath = Find-CommandPath 'ngrok.exe' }
    if ((-not $NgrokPath -or -not (Test-NgrokEndpointFlagSupport $NgrokPath)) -and $InstallTools) {
        try {
            $NgrokPath = Install-LatestNgrokAgent -InstallRoot $InstallDir
        } catch {
            Fail "The latest stable ngrok agent could not be installed: $($_.Exception.Message)" "Check HTTPS access to bin.equinox.io, then rerun the installer. You can also download the official latest ngrok v3 binary manually and pass -NgrokPath."
        }
    }
    if (-not $NgrokPath) {
        if ($existingWatchdogConfig.ngrokPath -and (Test-Path -LiteralPath ([string]$existingWatchdogConfig.ngrokPath))) {
            $NgrokPath = [string]$existingWatchdogConfig.ngrokPath
        }
    }
    if (-not $NgrokPath) {
        $NgrokPath = Find-CommandPath "ngrok.exe"
    }
    if (-not $NgrokPath -or -not (Test-Path -LiteralPath $NgrokPath)) {
        Fail "ngrok.exe was not found." "Rerun with -InstallTools to download the official latest stable ngrok agent, or pass -NgrokPath with the full path to a current ngrok v3 binary."
    }
    if (-not (Test-NgrokEndpointFlagSupport $NgrokPath)) {
        Fail "The selected ngrok agent does not support the required --url and --binding flags: $NgrokPath" "Rerun with -InstallTools to install the official latest stable ngrok agent, or pass -NgrokPath pointing to a current ngrok v3 binary."
    }
    $ngrokWebAddrSupported = Test-NgrokWebAddrSupport $NgrokPath
    $effectiveNgrokAuthtoken = if ($NgrokAuthtoken) { $NgrokAuthtoken } elseif ($env:NGROK_AUTHTOKEN) { $env:NGROK_AUTHTOKEN } else { "" }
}

if ($installDevSpace) {
    if (-not $CliPath) {
        if ($UsePublishedPackage) {
            $pin = $releasePolicy.components.'devspace-official'
            $packagePrefix = Join-Path $InstallDir ('managed\devspace-official\' + [string]$pin.version + '-' + [guid]::NewGuid().ToString('N'))
            Invoke-Checked { & $npmPath install --prefix $packagePrefix --save-exact --no-audit --no-fund --registry=https://registry.npmjs.org ("@waishnav/devspace@" + [string]$pin.version) } 'Pinned DevSpace install failed.'
            $locked = (Get-Content -LiteralPath (Join-Path $packagePrefix 'package-lock.json') -Raw | ConvertFrom-Json).packages.'node_modules/@waishnav/devspace'
            if ($locked.version -cne $pin.version -or $locked.integrity -cne $pin.integrity) { Fail 'Installed DevSpace package does not match the release manifest.' }
            $CliPath = Join-Path $packagePrefix 'node_modules\@waishnav\devspace\dist\cli.js'
        } else {
            if (-not $SkipNpmInstall) {
                Write-Host "Installing repo dependencies..."
                Invoke-Checked { & $npmPath install --include=dev --prefix $repoRoot } "npm install failed."
            }

            Write-Host "Building DevSpace from this checkout..."
            Push-Location $repoRoot
            try {
                Invoke-Checked { & $npmPath run build } "npm run build failed."
            } finally {
                Pop-Location
            }
            $CliPath = Join-Path $repoRoot "dist\cli.js"
        }
    }

    if (-not (Test-Path -LiteralPath $CliPath)) {
        Fail "DevSpace CLI was not found: $CliPath" "Rerun without -SkipNpmInstall so the checkout can build, or pass -CliPath pointing to dist\cli.js."
    }
    $runtimeConfigName = Invoke-WatchdogNativeAndWait $NodePath @($jsoncHelper,'format',$InstallDir,$CliPath) 30000 -ReadOutput | ConvertFrom-Json
    $usesJsonc = $runtimeConfigName -ceq 'config.jsonc'
    if (($hadJsonc -and -not $usesJsonc) -or ($hadLegacyConfig -and -not $hadJsonc -and $usesJsonc)) {
        Fail 'Changing the active DevSpace settings format requires a verified data migration and rollback.'
    }
    $configPath = Join-Path $InstallDir $runtimeConfigName
}

if (-not $PublicBaseUrl) {
    $PublicBaseUrl = [string]$existingConfig.publicBaseUrl
    if (-not $PublicBaseUrl -and $usesJsonc) { $PublicBaseUrl = [string]$existingWatchdogConfig.publicBaseUrl }
}
if (-not $PublicBaseUrl) {
    Fail "Missing -PublicBaseUrl." 'Pass the stable public origin without /mcp, for example -PublicBaseUrl "https://example.ngrok-free.dev".'
}
$providedPublicBaseUrl = $PublicBaseUrl.TrimEnd("/")
$publicOrigin = Get-UrlOrigin $providedPublicBaseUrl
$devspaceRouteName = Join-McpRouteName "devspace_chatgpt" $McpNameSuffix
$hermesRouteName = Join-McpRouteName "hermes_chatgpt" $McpNameSuffix
$devspaceRoutePrefix = "/$machineSlug/devspace_chatgpt"
$hermesRoutePrefix = "/$machineSlug/hermes_chatgpt"
$devspacePublicBaseUrl = if ($installDevSpace) {
    Join-UrlPath $publicOrigin $devspaceRoutePrefix
} else {
    $providedPublicBaseUrl
}
$PublicBaseUrl = if ($installDevSpace) { $devspacePublicBaseUrl } else { $providedPublicBaseUrl }
$publicUrlChanged = $PSBoundParameters.ContainsKey('PublicBaseUrl') -or ($installDevSpace -and $PSBoundParameters.ContainsKey('MachineName'))
if (-not $NgrokEndpointMode) {
    $NgrokEndpointMode = [string]$existingWatchdogConfig.ngrokEndpointMode
}
if (-not $NgrokEndpointMode) {
    $NgrokEndpointMode = "AgentEndpoint"
}

$previousMode = if ($existingWatchdogConfig.ngrokEndpointMode) { $existingWatchdogConfig.ngrokEndpointMode } else { 'AgentEndpoint' }
$modeChanged = $existingWatchdogConfig -and $NgrokEndpointMode -ne $previousMode
$previousUrl = $null
$previousOrigin = if ([uri]::TryCreate([string]$existingWatchdogConfig.publicBaseUrl, [UriKind]::Absolute, [ref]$previousUrl)) { $previousUrl.GetLeftPart([UriPartial]::Authority) }
$deriveAgentUrl = $modeChanged -or ($NgrokEndpointMode -eq 'AgentEndpoint' -and $PSBoundParameters.ContainsKey('PublicBaseUrl') -and $publicOrigin -ne $previousOrigin)
if ($deriveAgentUrl -and -not $PSBoundParameters.ContainsKey('NgrokAgentBaseUrl')) { $NgrokAgentBaseUrl = '' }
if ($modeChanged -and -not $PSBoundParameters.ContainsKey('NgrokBinding')) { $NgrokBinding = '' }
if ($NgrokEndpointMode -eq "CloudEndpoint") {
    if (-not $NgrokAgentBaseUrl) {
        $NgrokAgentBaseUrl = "https://$machineSlug-devspace.internal"
    }
    if (-not $NgrokBinding) {
        $NgrokBinding = "internal"
    }
} else {
    if (-not $NgrokAgentBaseUrl) {
        $NgrokAgentBaseUrl = $publicOrigin
    }
    $NgrokAgentBaseUrl = Get-UrlOrigin $NgrokAgentBaseUrl
    $NgrokBinding = ""
}
$NgrokAgentBaseUrl = $NgrokAgentBaseUrl.TrimEnd("/")

$routeMachineSlugs = @($machineSlug)
foreach ($alias in @($RouteAliasMachineNames)) {
    $aliasSlug = ConvertTo-Slug $alias
    if ($aliasSlug -and $aliasSlug -ne $machineSlug) {
        $routeMachineSlugs += $aliasSlug
    }
}
$routeMachineSlugs = @($routeMachineSlugs | Select-Object -Unique)

if ($installDevSpace) {
    $allowedRootList = @()
    if ($FullAccess) {
        $allowedRootList = Get-FullAccessRoots
    } elseif ($AllowedRoots) {
        $allowedRootList = Split-Roots $AllowedRoots
    } elseif ($existingConfig.allowedRoots) {
        $allowedRootList = @($existingConfig.allowedRoots)
    } else {
        $allowedRootList = @($repoRoot)
    }

    $devspaceConfig = Merge-InstallDefaults $existingConfig ([ordered]@{
        host = "127.0.0.1"
        port = $Port
        allowedRoots = $allowedRootList
        publicBaseUrl = $PublicBaseUrl
    })
    $devspaceConfig['port'] = $Port
    if ($PSBoundParameters.ContainsKey('AllowedRoots') -or $PSBoundParameters.ContainsKey('FullAccess')) { $devspaceConfig['allowedRoots'] = $allowedRootList }
    if ($publicUrlChanged) { $devspaceConfig['publicBaseUrl'] = $PublicBaseUrl }
    if ($usesJsonc) {
        $request = @{sha256=$existingConfig.sha256; port=$Port; skillsEnabled=$devspaceCapabilities.skills; subagentsEnabled=$devspaceCapabilities.subagents}
        if ($publicUrlChanged -or -not $existingConfig.publicBaseUrl) { $request.publicBaseUrl = $PublicBaseUrl }
        if (-not $hadJsonc -or $PSBoundParameters.ContainsKey('AllowedRoots') -or $PSBoundParameters.ContainsKey('FullAccess')) { $request.allowedRoots = @($allowedRootList) }
        $prepared = & {
            $OutputEncoding = [Text.UTF8Encoding]::new($false)
            ($request | ConvertTo-Json -Compress) | & $NodePath $jsoncHelper prepare $configPath $CliPath
            if ($LASTEXITCODE -ne 0) { throw 'The configured runtime could not verify the new JSONC settings.' }
        } | ConvertFrom-Json
    }

    $ownerToken = if ($env:DEVSPACE_OWNER_TOKEN) { [string]$env:DEVSPACE_OWNER_TOKEN } else { [string]$existingAuth.ownerToken }
    if (-not $ownerToken) {
        $ownerToken = New-OwnerToken
    }
    $authConfig = ConvertTo-InstallMap $existingAuth
    $authConfig['ownerToken'] = $ownerToken
}

if ($installHermes -and $hermesCapabilities.filesystemScope -eq "full") {
    $hermesCapabilities.allowedRoots = @(Get-FullAccessRoots)
}

$hermesCommandPath = ""
if ($installHermes) {
    $minimumHermesPython = [version]'3.10'
    if (-not $SkipHermesInstall) {
        $pin = $releasePolicy.components.'hermes-gpt'
        $pinnedRepository = 'https://github.com/' + [string]$pin.repository + '.git'
        if (-not (Test-Path -LiteralPath $HermesDir)) {
            Write-Host "Cloning hermes-gpt..."
            $gitPath = Find-GitForClone
            if ($PSBoundParameters.ContainsKey('HermesRepo') -and $HermesRepo.TrimEnd('/') -ine $pinnedRepository) { Fail 'A custom Hermes repository requires its own pinned release manifest.' }
            Invoke-Checked { & $gitPath clone --no-checkout -- $pinnedRepository $HermesDir } 'git clone hermes-gpt failed.'
            [IO.File]::WriteAllText($pendingHermesWheel, [string]$pin.revision)
            Invoke-Checked { & $gitPath -C $HermesDir checkout --detach ([string]$pin.revision) } 'Pinned Hermes checkout failed.'
        } elseif (-not (Test-Path -LiteralPath (Join-Path $HermesDir 'server.py'))) { Fail "Existing Hermes directory is not a recognized Hermes-GPT installation: $HermesDir" }

        $wheel = $null
        if ([IO.File]::Exists($pendingHermesWheel)) {
            $gitPath = Find-GitForClone
            $installedHead = & $gitPath -C $HermesDir rev-parse HEAD
            if ($LASTEXITCODE -ne 0 -or $installedHead -cne $pin.revision -or [IO.File]::ReadAllText($pendingHermesWheel) -cne $pin.revision) { Fail 'Pending Hermes installation does not match the release revision.' }
            $origin = & $gitPath -C $HermesDir remote get-url origin
            if ($LASTEXITCODE -ne 0 -or $origin -cne $pinnedRepository) { Fail 'Pending Hermes installation has a different source.' }
            $changes = & $gitPath -C $HermesDir status --porcelain
            if ($LASTEXITCODE -ne 0 -or $changes) { Fail 'Pending Hermes source has local changes.' }
            $wheel = Join-Path $PSScriptRoot ("wheels\hermes_gpt-" + $pin.version + "-py3-none-any.whl")
            if ((Get-FileHash -Algorithm SHA256 -LiteralPath $wheel).Hash -ine $pin.wheelSha256) { Fail 'Bundled Hermes GPT wheel integrity check failed.' }
            if ($pin.minimumPythonVersion) { $minimumHermesPython = [version]$pin.minimumPythonVersion }
        }

        $venvPython = Join-Path $HermesDir ".venv\Scripts\python.exe"
        if (-not (Test-Path -LiteralPath $venvPython)) {
            Write-Host "Creating hermes-gpt virtual environment..."
            $PythonPath = Find-PythonForHermesGpt $minimumHermesPython
            Invoke-Checked { & $PythonPath -m venv (Join-Path $HermesDir ".venv") } "python -m venv failed."
        } elseif ($wheel -and -not (Test-PythonForHermesGpt $venvPython $minimumHermesPython)) {
            Fail "The unfinished Hermes GPT installation requires Python $minimumHermesPython or newer." "Preserve the existing directory and select a new installation directory with a compatible runtime."
        }

        $requirementsPath = Join-Path $HermesDir "requirements.txt"
        if ($wheel) {
            $checkBuild = Join-Path $PSScriptRoot 'stack_hermes_wheel.py'
            Complete-HermesWheelInstall $venvPython $HermesDir $pin $wheel $pendingHermesWheel $checkBuild
        } elseif (Test-Path -LiteralPath $requirementsPath) {
            Write-Host "Installing hermes-gpt Python dependencies..."
            Invoke-Checked { & $venvPython -m pip install -r $requirementsPath } "pip install hermes-gpt requirements failed."
        }
    }

    $hermesPython = if ($SkipHermesInstall) { $reusedHermes.python } else { $venvPython }
    if (-not [IO.File]::Exists($hermesPython)) { Fail "Hermes-GPT Python was not found: $hermesPython" }
    if (-not (Test-PythonForHermesGpt $hermesPython $minimumHermesPython)) { Fail "Hermes-GPT requires Python $minimumHermesPython or newer." }
    $hermesServer = if ($SkipHermesInstall) { $reusedHermes.server } else { Join-Path $HermesDir 'server.py' }
    if (-not [IO.File]::Exists($hermesServer)) {
        Fail "hermes-gpt server.py was not found: $hermesServer" "Remove -SkipHermesInstall so the installer can clone hermes-gpt, or pass -HermesDir to the correct repo folder."
    }

    $hermesCommandPath = Join-Path $InstallDir "run-hermes-gpt.cmd"
    $hermesWorkingDirectory = $HermesDir
    $hermesFullAccessEnabled = ([string]$hermesCapabilities.filesystemScope -eq "full")
    $hermesCommandContent = @'
@echo off
setlocal DisableDelayedExpansion
rem DevSpace Hermes config launcher v1
set "DEVSPACE_HERMES_LAUNCH_DIR=%~dp0"
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoLogo -NoProfile -Command "$ErrorActionPreference='Stop'; $directory=$env:DEVSPACE_HERMES_LAUNCH_DIR; . (Join-Path $directory 'watchdog-control-core.ps1'); $settings=Read-WatchdogJson (Join-Path $directory 'devspace-watchdog.config.json'); if (-not $settings -or -not $settings.hermesEnabled) { throw 'Hermes is not enabled in this configuration.' }; $environment=Get-WatchdogHermesEnvironment $settings; Set-Location -LiteralPath $settings.hermesWorkingDirectory; Invoke-WithWatchdogEnvironment $environment { & $settings.hermesPython $settings.hermesServer --http --host 127.0.0.1 --port ([string]$settings.hermesPort); exit $LASTEXITCODE }"
exit /b %ERRORLEVEL%
'@
}

$routerPath = ""
if ($useRouter) {
    $routerPath = Join-Path $InstallDir "mcp-router.cjs"
    if ($existingWatchdogConfig.routerPath) { $routerPath = [IO.Path]::GetFullPath([string]$existingWatchdogConfig.routerPath) }
}

$mcpRoutes = @()
foreach ($routeMachineSlug in $routeMachineSlugs) {
    $routeNameSuffix = if ($routeMachineSlug -eq $machineSlug) { "" } else { "_alias_$routeMachineSlug" }
    if ($installDevSpace) {
        $mcpRoutes += [ordered]@{
            name = "$devspaceRouteName$routeNameSuffix"
            service = "devspace"
            prefix = "/$routeMachineSlug/devspace_chatgpt"
            targetHost = "127.0.0.1"
            targetPort = $Port
        }
    }
    if ($installHermes) {
        $mcpRoutes += [ordered]@{
            name = "$hermesRouteName$routeNameSuffix"
            service = "hermes"
            prefix = "/$routeMachineSlug/hermes_chatgpt"
            targetHost = "127.0.0.1"
            targetPort = $HermesPort
        }
    }
}

$watchdogConfig = [ordered]@{
    stateDir = $InstallDir
    machineSlug = $machineSlug
    fullAccess = [bool]$FullAccess
    devspaceEnabled = $installDevSpace
    hermesEnabled = $installHermes
    mcpRoutes = $mcpRoutes
    port = $Port
    retiredPorts = @(7677)
    nodePath = if ($NodePath) { [System.IO.Path]::GetFullPath($NodePath) } else { "" }
    cliPath = if ($CliPath) { [System.IO.Path]::GetFullPath($CliPath) } else { "" }
    hermesCommand = $hermesCommandPath
    hermesAgentExe = if ($hermesAgentPath) { [System.IO.Path]::GetFullPath($hermesAgentPath) } else { "" }
    hermesAgentWorkingDirectory = $hermesAgentWorkingDirectory
    hermesPython = if ($installHermes) { [System.IO.Path]::GetFullPath($hermesPython) } else { "" }
    hermesServer = if ($installHermes) { [System.IO.Path]::GetFullPath($hermesServer) } else { "" }
    hermesWorkingDirectory = if ($installHermes) { [System.IO.Path]::GetFullPath($hermesWorkingDirectory) } else { "" }
    hermesFullAccess = if ($installHermes) { $hermesFullAccessEnabled } else { $false }
    hermesPort = if ($installHermes) { $HermesPort } else { 0 }
    routerPath = $routerPath
    routerPort = if ($useRouter) { $RouterPort } else { 0 }
    publicUpstreamPort = $RouterPort
    ngrokPath = if ($SkipNgrok) { "" } else { [System.IO.Path]::GetFullPath($NgrokPath) }
    manageNgrok = -not $SkipNgrok
    publicBaseUrl = $PublicBaseUrl
    ngrokEndpointMode = $NgrokEndpointMode
    ngrokAgentBaseUrl = $NgrokAgentBaseUrl
    ngrokBinding = $NgrokBinding
    ngrokWebAddrSupported = [bool]$ngrokWebAddrSupported
    ngrokInspectorPort = if ($SkipNgrok) { 0 } elseif (-not $ngrokWebAddrSupported) { 4040 } else {
        Find-AvailableLoopbackPort `
            $(if ($existingWatchdogConfig.ngrokInspectorPort) { [int]$existingWatchdogConfig.ngrokInspectorPort } else { 4040 }) `
            @([string]$existingWatchdogConfig.ngrokAgentBaseUrl, [string]$existingWatchdogConfig.publicBaseUrl)
    }
    mcpNameSuffix = if ($McpNameSuffix) { ConvertTo-Slug $McpNameSuffix } else { "" }
    routeAliasMachineNames = @($routeMachineSlugs | Where-Object { $_ -ne $machineSlug })
    capabilities = [ordered]@{ devspace = $devspaceCapabilities; hermes = $hermesCapabilities }
    controlCenter = if ($existingWatchdogConfig.controlCenter) { $existingWatchdogConfig.controlCenter } else { [ordered]@{
        dashboardPort = 8777
        localProbeSeconds = 5
        publicProbeSeconds = 21600
        publicProbeBackoffSeconds = @(300, 1800, 7200, 21600)
        failureThreshold = 2
        maxRecoveryAttempts = 5
        backoffSeconds = @(0, 10, 30, 60, 120)
        logMaxBytes = 2097152
        historyLimit = 500
        displayNames = [ordered]@{ devspace = "$MachineName DevSpace"; hermes = "$MachineName Hermes" }
    } }
    cloudEndpointPolicyPath = ""
}

if ($existingWatchdogConfig) {
    $candidate = $watchdogConfig
    $watchdogConfig = Merge-InstallDefaults $existingWatchdogConfig $candidate
    $watchdogConfig['devspaceEnabled'] = $installDevSpace
    $watchdogConfig['hermesEnabled'] = $installHermes
    $fieldParameters = @{
        port='Port'; hermesPort='HermesPort'; routerPort='RouterPort'; publicUpstreamPort='RouterPort'; nodePath='NodePath'; cliPath='CliPath';
        fullAccess='FullAccess'; machineSlug='MachineName'; mcpNameSuffix='McpNameSuffix'; ngrokEndpointMode='NgrokEndpointMode';
        ngrokAgentBaseUrl='NgrokAgentBaseUrl'; ngrokBinding='NgrokBinding'; ngrokPath='NgrokPath'; manageNgrok='SkipNgrok'
    }
    foreach ($entry in $fieldParameters.GetEnumerator()) {
        if ($PSBoundParameters.ContainsKey($entry.Value)) { $watchdogConfig[$entry.Key] = $candidate[$entry.Key] }
    }
    if ($publicUrlChanged) { $watchdogConfig['publicBaseUrl'] = $PublicBaseUrl }
    if ($deriveAgentUrl) { $watchdogConfig['ngrokAgentBaseUrl'] = $NgrokAgentBaseUrl }
    if ($modeChanged) { $watchdogConfig['ngrokBinding'] = $NgrokBinding }
    foreach ($field in @('cliPath','nodePath','ngrokPath','routerPath','routerPort','hermesCommand','hermesAgentExe','hermesAgentWorkingDirectory','hermesPython','hermesServer','hermesWorkingDirectory','hermesPort')) {
        if (-not $watchdogConfig[$field]) { $watchdogConfig[$field] = $candidate[$field] }
    }
    if ($PSBoundParameters.ContainsKey('HermesDir') -or $PSBoundParameters.ContainsKey('PythonPath')) {
        foreach ($field in @('hermesPython','hermesServer','hermesWorkingDirectory')) { $watchdogConfig[$field] = $candidate[$field] }
    }
    $existingRoutes = @($existingWatchdogConfig.mcpRoutes)
    foreach ($route in $mcpRoutes) {
        if (@($existingRoutes | Where-Object { [string]$_.prefix -eq [string]$route.prefix }).Count -eq 0) { $existingRoutes += $route }
    }
    $watchdogConfig['mcpRoutes'] = @($existingRoutes | ForEach-Object {
        $route = ConvertTo-InstallMap $_
        if ($route.service -eq 'devspace' -and $PSBoundParameters.ContainsKey('Port')) { $route['targetPort'] = $Port }
        if ($route.service -eq 'hermes' -and $PSBoundParameters.ContainsKey('HermesPort')) { $route['targetPort'] = $HermesPort }
        $route
    })
    if ($PSBoundParameters.ContainsKey('RouteAliasMachineNames')) { $watchdogConfig['routeAliasMachineNames'] = $candidate.routeAliasMachineNames }
    $preservedCapabilities = ConvertTo-InstallMap $existingWatchdogConfig.capabilities
    foreach ($group in @('devspace','hermes')) {
        $capabilities = ConvertTo-InstallMap $preservedCapabilities[$group]
        foreach ($key in $candidate.capabilities[$group].Keys) { $capabilities[$key] = $candidate.capabilities[$group][$key] }
        $preservedCapabilities[$group] = $capabilities
    }
    $watchdogConfig['capabilities'] = $preservedCapabilities
    if ($installHermes) { $watchdogConfig['hermesFullAccess'] = $candidate.hermesFullAccess }
}
$ManagementPackageRoot = if ($ManagementPackageRoot) { [IO.Path]::GetFullPath($ManagementPackageRoot) } elseif ($existingWatchdogConfig.managementPackageRoot) { [IO.Path]::GetFullPath([string]$existingWatchdogConfig.managementPackageRoot) } else { $repoRoot }
if ($installHermes -and $watchdogConfig.hermesHome) {
    [void](Get-WatchdogHermesEnvironment $watchdogConfig)
    if ([IO.File]::Exists([string]$watchdogConfig.hermesCommand) -and
        [IO.File]::ReadAllText([string]$watchdogConfig.hermesCommand).Replace("`r`n","`n").Trim() -ne $hermesCommandContent.Replace("`r`n","`n").Trim()) {
        Fail 'Configured Hermes home requires the configuration-aware launcher; the existing wrapper is preserved. Migrate it before reinstalling.'
    }
}
if (-not [IO.File]::Exists((Join-Path $ManagementPackageRoot 'scripts\windows\devspace-stack-setup.cjs'))) { throw 'ManagementPackageRoot does not contain the Setup manager.' }
$watchdogConfig['managementPackageRoot'] = $ManagementPackageRoot

# Everything needed by the new configuration is prepared before activation.
if ($watchdogConfig.hermesEnabled) {
    $sourceArgs = @([string]$watchdogConfig.hermesServer, [string]$watchdogConfig.hermesAgentWorkingDirectory)
    if ($existingWatchdogConfig.hermesEnabled -and -not $existingWatchdogConfig.hermesAgentWorkingDirectory) {
        $legacyHome = if ($existingWatchdogConfig.hermesHome) { $existingWatchdogConfig.hermesHome } else { Join-Path $env:LOCALAPPDATA 'hermes' }
        $sourceArgs += @('--legacy-home', $legacyHome)
    }
    & ([string]$watchdogConfig.hermesPython) -I -B (Join-Path $PSScriptRoot 'stack-hermes-source.py') @sourceArgs
    if ($LASTEXITCODE -ne 0) { throw 'Hermes GPT/Agent source or dependencies are incompatible; installation is blocked before stopping services.' }
}
$taskSnapshots = @(Get-InstallTaskSnapshots $InstallDir)
$legacyProcessSnapshots = @(Get-InstallLegacyProcessSnapshots $InstallDir)
$backendFiles = @('devspace-watchdog.ps1','devspace-watchdog-legacy.ps1','run-devspace-watchdog-hidden.vbs')
# An existing Tray receipt owns its shared scripts. The nested installer verifies and updates them.
if (-not $InstallWatchdogTray -or -not [IO.File]::Exists((Join-Path $InstallDir 'watchdog-tray-install.json'))) {
    $backendFiles += @('watchdog-control-core.ps1','stack-operation.ps1')
}
$transactionNames = @([IO.Path]::GetFileName($configPath),'auth.json','ngrok-auth.dpapi.json','devspace-watchdog.config.json','run-hermes-gpt.cmd','mcp-router.cjs','restart-devspace.flag','legacy-watchdog-poller.disabled','watchdog-tray-state.json') + $backendFiles
$transactionPaths = @($transactionNames | ForEach-Object { Join-Path $InstallDir $_ })
if ($NgrokEndpointMode -eq 'CloudEndpoint') {
    if (-not $CloudEndpointPolicyPath) { $CloudEndpointPolicyPath = Join-Path $InstallDir "ngrok-cloud-endpoint-$machineSlug.policy.yml" }
    $transactionPaths += [IO.Path]::GetFullPath($CloudEndpointPolicyPath)
    $transactionPaths += Join-Path (Split-Path $CloudEndpointPolicyPath -Parent) "ngrok-cloud-endpoint-$machineSlug.rule.yml"
}
if ($hadJsonc -ne [IO.File]::Exists($jsoncPath) -or $hadLegacyConfig -ne [IO.File]::Exists((Join-Path $InstallDir 'config.json')) -or
    ($hadJsonc -and (Get-WatchdogFileSha256 $jsoncPath) -ne $existingConfig.sha256)) {
    Fail 'DevSpace settings changed during installation. Refresh Setup before applying.'
}
$installTransaction = Start-InstallTransaction $InstallDir $transactionPaths $taskSnapshots $legacyProcessSnapshots
Disable-InstallLegacyTasks $installTransaction
Stop-InstallLegacyProcesses $installTransaction
if ($existingWatchdogConfig -and $InstallWatchdogTray) {
    try { & (Join-Path $PSScriptRoot 'devspace-watchdog-bootstrap.ps1') -Mode CheckStopped -ConfigPath $watchdogConfigPath -RuntimeDirectory $InstallDir }
    catch { $priorControlRunning = $true }
    & (Join-Path $PSScriptRoot 'devspace-watchdog-bootstrap.ps1') -Mode Stop -ConfigPath $watchdogConfigPath -RuntimeDirectory $InstallDir
    & (Join-Path $PSScriptRoot 'devspace-watchdog-bootstrap.ps1') -Mode CheckStopped -ConfigPath $watchdogConfigPath -RuntimeDirectory $InstallDir
}
if ($installDevSpace) {
    if (-not $usesJsonc) { Write-JsonFile $configPath $devspaceConfig }
    elseif ($prepared.changed) { Write-WatchdogAtomicBytes $configPath ([Convert]::FromBase64String($prepared.bytes)) }
    if ($ownerToken -cne $existingAuth.ownerToken) { Write-JsonFile $authPath $authConfig }
}
foreach ($name in $backendFiles) { Copy-Item -LiteralPath (Join-Path $PSScriptRoot $name) -Destination (Join-Path $InstallDir $name) -Force }
if ($installHermes -and (-not $SkipHermesInstall -or -not [IO.File]::Exists([string]$existingWatchdogConfig.hermesCommand))) {
    [IO.File]::WriteAllText($hermesCommandPath, $hermesCommandContent, [Text.Encoding]::ASCII)
}
if ($useRouter -and -not [IO.File]::Exists($routerPath)) { Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'mcp-router.cjs') -Destination $routerPath }
if ($effectiveNgrokAuthtoken) {
    . (Join-Path $PSScriptRoot 'watchdog-control-core.ps1')
    [void](Set-WatchdogNgrokCredential $watchdogConfig $effectiveNgrokAuthtoken)
    $credentialRoundTrip = Get-WatchdogNgrokCredential $watchdogConfig
    if (-not $credentialRoundTrip -or $credentialRoundTrip -cne $effectiveNgrokAuthtoken) {
        Fail "ngrok Auth Token could not be persisted for the current Windows user." "Return to Setup, enter the ngrok Auth Token again, and retry."
    }
    $credentialRoundTrip = $null
    $effectiveNgrokAuthtoken = $null
}

if ($NgrokEndpointMode -eq "CloudEndpoint" -and (-not $existingWatchdogConfig.cloudEndpointPolicyPath -or $PSBoundParameters.ContainsKey('CloudEndpointPolicyPath') -or $PSBoundParameters.ContainsKey('NgrokAgentBaseUrl') -or $PSBoundParameters.ContainsKey('MachineName'))) {
    if (-not $CloudEndpointPolicyPath) {
        $CloudEndpointPolicyPath = Join-Path $InstallDir "ngrok-cloud-endpoint-$machineSlug.policy.yml"
    }
    $CloudEndpointPolicyPath = [System.IO.Path]::GetFullPath($CloudEndpointPolicyPath)
    $CloudEndpointRulePath = Join-Path (Split-Path $CloudEndpointPolicyPath -Parent) "ngrok-cloud-endpoint-$machineSlug.rule.yml"
    $policy = New-NgrokCloudEndpointPolicy $machineSlug $NgrokAgentBaseUrl
    $rule = New-NgrokCloudEndpointRule $machineSlug $NgrokAgentBaseUrl
    [System.IO.File]::WriteAllText($CloudEndpointPolicyPath, $policy + [Environment]::NewLine, [System.Text.Encoding]::ASCII)
    [System.IO.File]::WriteAllText($CloudEndpointRulePath, $rule + [Environment]::NewLine, [System.Text.Encoding]::ASCII)
    $watchdogConfig["cloudEndpointPolicyPath"] = $CloudEndpointPolicyPath
    $watchdogConfig["cloudEndpointRulePath"] = [System.IO.Path]::GetFullPath($CloudEndpointRulePath)
}
Write-JsonFile $watchdogConfigPath $watchdogConfig
$restartFlagPath = Join-Path $InstallDir "restart-devspace.flag"
[System.IO.File]::WriteAllText($restartFlagPath, "installer updated config at $(Get-Date -Format o)" + [Environment]::NewLine, [System.Text.Encoding]::ASCII)

$legacyTaskName = "DevSpaceNgrokWatchdog"
$taskName = if ($UserMode -or $NoElevate) { "DevSpaceNgrokWatchdogUserPoller" } else { "DevSpaceNgrokWatchdogPoller" }
$runLevel = if ($UserMode -or $NoElevate) { "Limited" } else { "Highest" }
$modeName = if ($UserMode -or $NoElevate) { "standard user" } else { "administrator" }
$taskActionSpec = Get-DevSpaceWatchdogTaskActionSpec -TaskLauncher $TaskLauncher -InstallDir $InstallDir
$taskCommand = $taskActionSpec.TaskCommand

if ($NoLegacyPoller) {
    $legacyPollerDisableMarker = Join-Path $InstallDir "legacy-watchdog-poller.disabled"
    [System.IO.File]::WriteAllText($legacyPollerDisableMarker, "Tray-only install at $([DateTimeOffset]::UtcNow.ToString('o'))" + [Environment]::NewLine, [System.Text.Encoding]::ASCII)
} else {
    Remove-Item -LiteralPath (Join-Path $InstallDir "legacy-watchdog-poller.disabled") -Force -ErrorAction SilentlyContinue
    if ($taskSnapshots.Count) {
        # Reuse the exact existing task definition and its enabled/running state.
        foreach ($snapshot in $taskSnapshots) {
            if ($snapshot.enabled) { Enable-ScheduledTask -TaskName $snapshot.name -TaskPath $snapshot.path -ErrorAction Stop | Out-Null }
            if ($snapshot.running -and $snapshot.enabled -and -not $SkipStart) { Start-ScheduledTask -TaskName $snapshot.name -TaskPath $snapshot.path -ErrorAction Stop }
        }
    } else {
    $action = New-ScheduledTaskAction -Execute $taskActionSpec.Execute -Argument $taskActionSpec.Arguments
    $logonTrigger = New-ScheduledTaskTrigger -AtLogOn
    $pollTrigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 1) -RepetitionDuration (New-TimeSpan -Days 3650)
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 5) -MultipleInstances IgnoreNew -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) -StartWhenAvailable
    $settings.Hidden = $true
    $useSchtasks = $UserMode -or $NoElevate
    if ($useSchtasks) {
        & schtasks.exe /Create /TN $taskName /SC MINUTE /MO 1 /TR $taskCommand | Out-Null
        if ($LASTEXITCODE -ne 0) {
            Fail "schtasks.exe failed to register $taskName." "Use -UserMode -InstallWatchdogTray -NoLegacyPoller on PCs where an old elevated task cannot be replaced."
        }
        $installTransaction.createdTasks += [pscustomobject]@{name=$taskName;path='\'}
    } else {
        $principal = New-ScheduledTaskPrincipal -UserId ([System.Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel ($runLevel)
        try {
            Register-ScheduledTask -TaskName $taskName -Action $action -Trigger @($logonTrigger, $pollTrigger) -Settings $settings -Principal $principal -Description "Runs the DevSpace watchdog every minute in the background as $modeName." | Out-Null
            $installTransaction.createdTasks += [pscustomobject]@{name=$taskName;path='\'}
        } catch {
            Fail "Register-ScheduledTask failed for ${taskName}: $($_.Exception.Message)" "Approve UAC and rerun, or use -UserMode -InstallWatchdogTray -NoLegacyPoller."
        }
    }
    if (-not $SkipStart) {
        try { Start-ScheduledTask -TaskName $taskName }
        catch { Fail "Scheduled task was created but could not be started: $($_.Exception.Message)" "Start it from Task Scheduler, or use Tray-only UserMode." }
    }
    }
}

if ($InstallWatchdogTray) {
    & (Join-Path $PSScriptRoot "install-devspace-watchdog-tray.ps1") -InstallDir $InstallDir -SkipStart:$SkipStart -OriginalTransactionPath (Join-Path $installTransaction.backupPath 'transaction.json') -Confirm:$false
}
elseif (-not $SkipStart) { Restart-InstallLegacyProcesses $installTransaction }
$installTransaction.completed = $true

Write-Host "DevSpace watchdog installed."
Write-Host "Mode: $modeName"
Write-Host "Machine: $machineSlug"
Write-Host "Scheduled task: $(if ($NoLegacyPoller) { 'none (Tray-only)' } else { $taskName })"
Write-Host "Task launcher: $(if ($NoLegacyPoller) { 'none' } else { $taskActionSpec.Launcher })"
Write-Host "Task action: $(if ($NoLegacyPoller) { 'none' } else { $taskCommand })"
Write-Host "Config: $configPath"
Write-Host "ngrok endpoint mode: $NgrokEndpointMode"
Write-Host "Public router base URL: $publicOrigin"
Write-Host "DevSpace MCP name: $devspaceRouteName"
Write-Host "Hermes MCP name: $hermesRouteName"
if ($installDevSpace) {
    Write-Host "Auth: $authPath"
    Write-Host 'Owner authentication: configured (preserved in auth.json)'
    Write-Host "Local DevSpace MCP URL: http://127.0.0.1:$Port/mcp"
    Write-Host "Public DevSpace MCP URL: $devspacePublicBaseUrl/mcp"
}
if ($installHermes) {
    Write-Host "Hermes Agent: $hermesAgentPath"
    Write-Host "Local Hermes MCP URL: http://127.0.0.1:$HermesPort/mcp"
    Write-Host "Public Hermes MCP URL: $(Join-UrlPath $publicOrigin "$hermesRoutePrefix/mcp")"
}
if ($NgrokAgentBaseUrl) {
    Write-Host "ngrok Agent Endpoint URL: $NgrokAgentBaseUrl"
}
if (-not $SkipNgrok) {
    Write-Host "ngrok local inspection URL: http://127.0.0.1:$($watchdogConfig.ngrokInspectorPort)"
}
if ($NgrokEndpointMode -eq "CloudEndpoint" -and $CloudEndpointPolicyPath) {
    Write-Host "Cloud Endpoint policy file: $CloudEndpointPolicyPath"
    Write-Host "Cloud Endpoint merge rule: $CloudEndpointRulePath"
    Write-Host "Next: paste or merge the policy/rule into the ngrok Cloud Endpoint Traffic Policy."
}
Write-Host "Watchdog log: $(Join-Path $InstallDir "devspace-watchdog.log")"
Write-Host "ngrok error log: $(Join-Path $InstallDir "ngrok-watchdog.err.log")"
Write-Host "Troubleshooting: $script:InstallDocsPath"
} catch {
    $failure = $_
    if ($installTransaction -and -not $installTransaction.completed) {
        if ($failure.Exception.Data['TrayFileRecoveryRequired']) { throw "ROLLBACK_FAILED: $($failure.Exception.Message) Parent transaction backup: $($installTransaction.backupPath)" }
        try {
            if ($InstallWatchdogTray -and [IO.File]::Exists($watchdogConfigPath)) {
                & (Join-Path $PSScriptRoot 'devspace-watchdog-bootstrap.ps1') -Mode Stop -ConfigPath $watchdogConfigPath -RuntimeDirectory $InstallDir
                & (Join-Path $PSScriptRoot 'devspace-watchdog-bootstrap.ps1') -Mode CheckStopped -ConfigPath $watchdogConfigPath -RuntimeDirectory $InstallDir
            }
            Undo-InstallTransaction $installTransaction
            Restart-InstallLegacyProcesses $installTransaction
            if ($priorControlRunning -and [IO.File]::Exists((Join-Path $InstallDir 'devspace-watchdog-bootstrap.ps1'))) {
                & (Join-Path $InstallDir 'devspace-watchdog-bootstrap.ps1') -Mode Run -ConfigPath $watchdogConfigPath
            }
        } catch { throw "ROLLBACK_FAILED: $($_.Exception.Message). Original failure: $($failure.Exception.Message). Recovery: $($installTransaction.backupPath)" }
        throw "Installation failed; original configuration and task state restored. $($failure.Exception.Message). Recovery: $($installTransaction.backupPath)"
    }
    throw
} finally { Exit-StackOperation $installLease }
