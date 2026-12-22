[CmdletBinding()]
param(
    [string]$ConfigPath,
    [string]$RuntimeDirectory,
    [ValidateSet("Run", "Watch", "Stop", "CheckStopped", "RepairHost", "RepairOpenCodexTray")]
    [string]$Mode = "Run",
    [switch]$ScheduledSupervisor
)

$ErrorActionPreference = "Stop"
if (-not $ConfigPath) { $ConfigPath = Join-Path $PSScriptRoot "devspace-watchdog.config.json" }
$ConfigPath = [System.IO.Path]::GetFullPath($ConfigPath)
if (-not $RuntimeDirectory) { $RuntimeDirectory = $PSScriptRoot }
$RuntimeDirectory = [System.IO.Path]::GetFullPath($RuntimeDirectory)
$hostScript = Join-Path $RuntimeDirectory "devspace-watchdog-tray.ps1"
$trayScript = Join-Path $RuntimeDirectory "devspace-watchdog-tray-ui.ps1"
$powershell = Join-Path $env:WINDIR "System32\WindowsPowerShell\v1.0\powershell.exe"
$freshHeartbeatSeconds = 15
. (Join-Path $PSScriptRoot "watchdog-control-core.ps1")
. (Join-Path $PSScriptRoot "stack-operation.ps1")

if (-not [System.IO.File]::Exists($ConfigPath)) { throw "Missing watchdog configuration: $ConfigPath" }
$config = Read-WatchdogJson $ConfigPath
$stateDirValue = [string]$config.stateDir
if ([string]::IsNullOrWhiteSpace($stateDirValue)) { throw "Watchdog configuration has no stateDir." }
$stateDir = [System.IO.Path]::GetFullPath($stateDirValue)
$hostHeartbeatPath = Join-Path $stateDir "watchdog-host-heartbeat.json"
$trayHeartbeatPath = Join-Path $stateDir "watchdog-tray-heartbeat.json"

if ($Mode -eq 'Watch' -and -not $ScheduledSupervisor) {
    $installRecord = Join-Path $stateDir 'watchdog-tray-install.json'
    if ([IO.File]::Exists($installRecord)) {
        $record = Read-WatchdogJson $installRecord
        if (Get-WatchdogProperty $record 'supervisorTask' '') {
            . (Join-Path $PSScriptRoot 'watchdog-install-transaction.ps1')
            $spec = Get-InstallSupervisorTaskSpec $stateDir
            if ($record.supervisorTask -ne $spec.name -or [IO.Path]::GetFullPath([string]$record.installDir) -ne $stateDir) { throw 'Supervisor installation identity mismatch.' }
            $task = Get-ScheduledTask -TaskName $spec.name -TaskPath '\' -ErrorAction Stop
            Assert-InstallSupervisorTask $task $spec
            $port = [int](Get-WatchdogControlSettings $config).dashboardPort
            [IO.File]::Delete((Join-Path $stateDir 'watchdog-manual-stop.flag'))
            Start-ScheduledTask -TaskName $spec.name -TaskPath '\' -ErrorAction Stop
            # Supervisor ownership may take 20 seconds and each role has a 45-second startup window.
            if (-not (Wait-WatchdogRolesReady $stateDir $ConfigPath $port 120)) {
                throw 'Supervisor task accepted the request, but Host, Tray, Supervisor or dashboard readiness was not confirmed.'
            }
            return
        }
    }
}

function Convert-NativeArgument([string]$Value) {
    if ($null -eq $Value -or $Value.Contains("`r") -or $Value.Contains("`n") -or $Value.Contains([char]0)) { throw "Invalid native process argument." }
    $builder = New-Object System.Text.StringBuilder
    $slash = [char]92
    $quote = [char]34
    [void]$builder.Append($quote)
    $backslashes = 0
    foreach ($character in $Value.ToCharArray()) {
        if ($character -eq $slash) { $backslashes++; continue }
        if ($character -eq $quote) {
            if ($backslashes -gt 0) { [void]$builder.Append(($slash.ToString() * ($backslashes * 2))) }
            [void]$builder.Append($slash)
            [void]$builder.Append($quote)
            $backslashes = 0
            continue
        }
        if ($backslashes -gt 0) { [void]$builder.Append(($slash.ToString() * $backslashes)); $backslashes = 0 }
        [void]$builder.Append($character)
    }
    if ($backslashes -gt 0) { [void]$builder.Append(($slash.ToString() * ($backslashes * 2))) }
    [void]$builder.Append($quote)
    return $builder.ToString()
}

function Start-HiddenNativeProcess([string]$FilePath, [string[]]$Arguments, [int]$WaitMilliseconds = 0, [switch]$StopHelper) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = (@($Arguments) | ForEach-Object { Convert-NativeArgument ([string]$_) }) -join " "
    $psi.WorkingDirectory = $RuntimeDirectory
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Hidden
    # Host, Thin Tray, and the interactive task bridge must not retain a manager's lease token.
    $psi.EnvironmentVariables.Remove("DEVSPACE_STACK_OPERATION_TOKEN")
    $process = [System.Diagnostics.Process]::Start($psi)
    if (-not $process) { throw "Failed to start $FilePath" }
    try {
        Write-WatchdogCaptureEvent $ConfigPath 'child_started' @{parentMode=$Mode; childPid=$process.Id; executable=[IO.Path]::GetFileName($FilePath); arguments=@($Arguments | Where-Object {$_ -in @('Host','StopHost','Run','Stop','RepairHost','Watch')})}
        if ($WaitMilliseconds -gt 0) {
            if (-not $process.WaitForExit($WaitMilliseconds)) {
                # A late stop sender must not survive into the next Host/Tray generation.
                if ($StopHelper) {
                    if (-not $process.HasExited) { $process.Kill() }
                    if (-not $process.WaitForExit(5000)) { throw "Stop helper $($process.Id) did not exit; refusing role recovery." }
                }
                throw "$FilePath did not finish within $WaitMilliseconds ms."
            }
            return [int]$process.ExitCode
        }
        return 0
    } finally { $process.Dispose() }
}

function Start-HiddenWatchdogProcess([string]$ScriptPath, [string]$ChildMode) {
    if (-not [System.IO.File]::Exists($ScriptPath)) { throw "Missing watchdog script: $ScriptPath" }
    if (-not [System.IO.File]::Exists($powershell)) { throw "Windows PowerShell is missing: $powershell" }
    $stopHelper = $ChildMode -in @('Stop', 'StopHost')
    # A console/agent may own a kill-on-close job; CreateNoWindow does not detach it.
    if (-not $stopHelper -and -not $ScheduledSupervisor) {
        if ($ScriptPath -eq $hostScript -and $ChildMode -eq 'Host') {
            Start-ScheduledWatchdogRole $ScriptPath $ChildMode $hostHeartbeatPath
            return
        }
        if ($ScriptPath -eq $trayScript -and $ChildMode -eq 'Run') {
            Start-ScheduledWatchdogRole $ScriptPath $ChildMode $trayHeartbeatPath
            return
        }
        throw 'Refusing an unknown long-lived Watchdog role.'
    }
    $waitMilliseconds = if ($stopHelper) { 10000 } else { 0 }
    $exitCode = Start-HiddenNativeProcess $powershell @(
        "-NoLogo", "-NoProfile", "-NonInteractive", "-STA",
        "-WindowStyle", "Hidden",
        "-File", $ScriptPath, "-Mode", $ChildMode, "-ConfigPath", $ConfigPath
    ) $waitMilliseconds -StopHelper:$stopHelper
    if ($stopHelper -and $exitCode -ne 0) { throw "Watchdog stop helper failed with exit code $exitCode; refusing role recovery." }
}

if (-not ("DevSpaceWatchdogSessionNative" -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class DevSpaceWatchdogSessionNative {
    [DllImport("kernel32.dll")]
    public static extern uint WTSGetActiveConsoleSessionId();
}
"@
}

function Get-ActiveConsoleSessionId {
    $value = [uint32][DevSpaceWatchdogSessionNative]::WTSGetActiveConsoleSessionId()
    if ($value -eq [uint32]::MaxValue) { return -1 }
    return [int]$value
}

function Start-InteractiveWatchdogTray([int]$ExpectedSessionId) {
    if ($ExpectedSessionId -lt 0 -or [System.Diagnostics.Process]::GetCurrentProcess().SessionId -eq $ExpectedSessionId) {
        Start-HiddenWatchdogProcess $trayScript "Run"
        return
    }
    Start-ScheduledWatchdogRole $trayScript 'Run' $trayHeartbeatPath $ExpectedSessionId
}

function Start-ScheduledWatchdogRole([string]$ScriptPath, [string]$ChildMode, [string]$HeartbeatPath, [int]$ExpectedSessionId = -1) {
    . (Join-Path $PSScriptRoot 'watchdog-install-transaction.ps1')
    $spec = Get-InstallSupervisorTaskSpec $RuntimeDirectory
    $spec.name = 'DevSpaceWatchdogLaunch-' + [guid]::NewGuid().ToString('N')
    $spec.arguments = '--headless ' + ((@($powershell, '-NoLogo', '-NoProfile', '-NonInteractive', '-STA', '-WindowStyle', 'Hidden', '-File', $ScriptPath, '-Mode', $ChildMode, '-ConfigPath', $ConfigPath) | ForEach-Object { Convert-NativeArgument $_ }) -join ' ')
    $created = $false
    try {
        $action = New-ScheduledTaskAction -Execute $spec.executable -Argument $spec.arguments
        $principal = New-ScheduledTaskPrincipal -UserId $spec.user -LogonType Interactive -RunLevel Limited
        $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
        Register-ScheduledTask -TaskName $spec.name -TaskPath '\' -Action $action -Principal $principal -Settings $settings -ErrorAction Stop | Out-Null
        $created = $true
        Assert-InstallSupervisorTask (Get-ScheduledTask -TaskName $spec.name -TaskPath '\' -ErrorAction Stop) $spec
        $startedAt = [DateTimeOffset]::UtcNow
        Start-ScheduledTask -TaskName $spec.name -TaskPath '\' -ErrorAction Stop
        $deadline = [DateTimeOffset]::UtcNow.AddSeconds(45)
        do {
            Start-Sleep -Milliseconds 200
            if (Test-RoleHeartbeatFresh $HeartbeatPath $ExpectedSessionId) {
                $heartbeat = Read-RoleHeartbeat $HeartbeatPath
                if ($heartbeat -and $heartbeat.timestamp -ge $startedAt) {
                    Write-WatchdogCaptureEvent $ConfigPath 'scheduled_role_started' @{childMode=$ChildMode; childPid=$heartbeat.pid; taskName=$spec.name}
                    return
                }
            }
        } while ([DateTimeOffset]::UtcNow -lt $deadline)
        throw "Scheduled Watchdog $ChildMode did not publish a verified heartbeat within 45 seconds."
    } finally {
        if ($created) {
            Assert-InstallSupervisorTask (Get-ScheduledTask -TaskName $spec.name -TaskPath '\' -ErrorAction Stop) $spec
            # Unregistering removes future launches, without stopping the running role.
            Unregister-ScheduledTask -TaskName $spec.name -TaskPath '\' -Confirm:$false -ErrorAction Stop
        }
    }
}

function Start-InteractiveOpenCodexTray([int]$ExpectedSessionId) {
    $openCodexHome = [string]$config.openCodexHome
    if ([string]::IsNullOrWhiteSpace($openCodexHome)) { $openCodexHome = Join-Path $env:USERPROFILE ".opencodex" }
    $openCodexTrayLauncherExe = Join-Path $openCodexHome "opencodex-tray-launcher.exe"
    $openCodexTrayLauncherVbs = Join-Path $openCodexHome "opencodex-tray.vbs"
    $launcherExe = $null
    $launcherArgs = @()
    if ([System.IO.File]::Exists($openCodexTrayLauncherExe)) {
        $launcherExe = $openCodexTrayLauncherExe
    } elseif ([System.IO.File]::Exists($openCodexTrayLauncherVbs)) {
        $wscript = Join-Path $env:WINDIR "System32\wscript.exe"
        if (-not [System.IO.File]::Exists($wscript)) { throw "Windows Script Host is missing: $wscript" }
        $launcherExe = $wscript
        $launcherArgs = @("//B","//NoLogo",$openCodexTrayLauncherVbs)
    } else {
        throw "OpenCodex Tray launcher is missing under $openCodexHome"
    }
    if ($ExpectedSessionId -lt 0 -or [System.Diagnostics.Process]::GetCurrentProcess().SessionId -eq $ExpectedSessionId) {
        [void](Start-HiddenNativeProcess $launcherExe $launcherArgs)
        return
    }
    $schtasks = Join-Path $env:WINDIR "System32\schtasks.exe"
    if (-not [System.IO.File]::Exists($schtasks)) { throw "Task Scheduler CLI is missing: $schtasks" }
    $taskName = "DevSpaceWatchdogOpenCodexInteractive-" + [Guid]::NewGuid().ToString("N")
    $taskCommand = Convert-NativeArgument $launcherExe
    foreach ($launcherArg in @($launcherArgs)) { $taskCommand += " " + (Convert-NativeArgument $launcherArg) }
    if ($taskCommand.Length -gt 240) { throw "OpenCodex interactive Tray task command is unexpectedly long ($($taskCommand.Length) characters)." }
    $startAt = (Get-Date).AddMinutes(2).ToString("HH:mm")
    try {
        $created = Start-HiddenNativeProcess $schtasks @("/Create","/TN",$taskName,"/TR",$taskCommand,"/SC","ONCE","/ST",$startAt,"/RL","LIMITED","/IT","/F") 10000
        if ($created -ne 0) { throw "Could not create interactive OpenCodex Tray launch task (exit $created)." }
        $ran = Start-HiddenNativeProcess $schtasks @("/Run","/TN",$taskName) 10000
        if ($ran -ne 0) { throw "Could not run interactive OpenCodex Tray launch task (exit $ran)." }
        Start-Sleep -Milliseconds 500
    } finally {
        try { [void](Start-HiddenNativeProcess $schtasks @("/Delete","/TN",$taskName,"/F") 5000) } catch { }
    }
}

function Read-RoleHeartbeat([string]$Path) {
    if (-not [System.IO.File]::Exists($Path)) { return $null }
    try {
        $value = Read-WatchdogJson $Path
        $rolePid = 0
        if (-not [int]::TryParse([string]$value.pid, [ref]$rolePid) -or $rolePid -le 0) { return $null }
        $timestamp = [DateTimeOffset]::MinValue
        if (-not [DateTimeOffset]::TryParse([string]$value.timestamp, [ref]$timestamp)) { return $null }
        $processStartUtc = [DateTimeOffset]::MinValue
        if (-not [DateTimeOffset]::TryParse([string]$value.processStartUtc, [ref]$processStartUtc)) { return $null }
        $sessionId = -1
        [void][int]::TryParse([string](Get-WatchdogProperty $value "sessionId" "-1"), [ref]$sessionId)
        return [pscustomobject]@{ pid=$rolePid; processStartUtc=$processStartUtc; timestamp=$timestamp; sessionId=$sessionId; mutationInProgress=((Get-WatchdogProperty $value "mutationInProgress" $false) -eq $true) }
    } catch {
        Write-WatchdogCaptureEvent $ConfigPath 'heartbeat_read_failed' @{path=$Path; hresult=$_.Exception.GetBaseException().HResult; error=(Protect-WatchdogText $_.Exception.Message)}
        return $null
    }
}

function Test-RoleHeartbeatFresh([string]$Path, [int]$ExpectedSessionId = -1) {
    return (Get-RoleHeartbeatStatus $Path $ExpectedSessionId).state -eq "healthy"
}

function Get-RoleHeartbeatStatus([string]$Path, [int]$ExpectedSessionId = -1) {
    $status = [pscustomobject]@{ state="unknown"; reason="heartbeat_unreadable"; identity=""; ageSeconds=$null; sessionId=-1; timestamp=$null }
    $heartbeat = Read-RoleHeartbeat $Path
    if (-not $heartbeat) { return $status }
    $matches = @(Get-RoleProcesses $Path -ExpectedProcessId $heartbeat.pid)
    # CIM has microsecond precision; PID alone can match a later process generation.
    if ($matches.Count -ne 1 -or [Math]::Abs((([datetime]$matches[0].CreationDate).ToUniversalTime() - $heartbeat.processStartUtc.UtcDateTime).Ticks) -ge 10) { $status.reason="process_identity_unavailable"; return $status }
    $status.identity = "$($heartbeat.pid):$(([datetime]$matches[0].CreationDate).ToUniversalTime().Ticks)"
    $status.sessionId = [int]$matches[0].SessionId
    # Process discovery can be slow. Judge the latest heartbeat, not the one read before CIM.
    $latest = Read-RoleHeartbeat $Path
    if (-not $latest -or $latest.pid -ne $heartbeat.pid -or $latest.processStartUtc -ne $heartbeat.processStartUtc) { $status.reason="heartbeat_changed_or_unreadable"; return $status }
    $status.ageSeconds = ([DateTimeOffset]::UtcNow - $latest.timestamp.ToUniversalTime()).TotalSeconds
    if ($status.ageSeconds -lt -5) { $status.reason="heartbeat_clock_ahead"; return $status }
    if ($status.ageSeconds -gt $freshHeartbeatSeconds) {
        if ($latest.timestamp -ne $heartbeat.timestamp) { $status.reason="heartbeat_changed_or_unreadable"; return $status }
        $status.timestamp = $latest.timestamp
        $status.state="stale"; $status.reason="heartbeat_expired"; return $status
    }
    if ($ExpectedSessionId -ge 0 -and $status.sessionId -ne $ExpectedSessionId) { $status.state="stale"; $status.reason="session_mismatch"; return $status }
    $status.state="healthy"; $status.reason="fresh"
    return $status
}

function Get-RoleProcesses([string]$HeartbeatPath, [int]$ExpectedProcessId = 0) {
    $isHost = $HeartbeatPath -eq $hostHeartbeatPath
    $filter = "Name='powershell.exe'"
    # A heartbeat identifies one process. Discovery before stopping or starting a role still checks every candidate.
    if ($ExpectedProcessId -gt 0) { $filter += " AND ProcessId=$ExpectedProcessId" }
    foreach ($process in @(Get-CimInstance Win32_Process -Filter $filter -ErrorAction Stop)) {
        $command = [string]$process.CommandLine
        if (-not $command) {
            # CIM can transiently expose a live PowerShell row before CommandLine
            # is populated. Retry the exact PID briefly, but remain fail-closed if
            # the live process is still unreadable after the bounded retry window.
            $remaining = Get-Process -Id ([int]$process.ProcessId) -ErrorAction SilentlyContinue
            if (-not $remaining) { continue }
            $remaining.Dispose()
            for ($attempt = 0; $attempt -lt 4 -and -not $command; $attempt++) {
                Start-Sleep -Milliseconds 75
                $refreshed = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe' AND ProcessId=$([int]$process.ProcessId)" -ErrorAction SilentlyContinue)
                if (-not $refreshed.Count) { break }
                $process = $refreshed[0]
                $command = [string]$process.CommandLine
            }
            if (-not $command) {
                $remaining = Get-Process -Id ([int]$process.ProcessId) -ErrorAction SilentlyContinue
                if (-not $remaining) { continue }
                $remaining.Dispose()
                throw "Cannot verify PowerShell process $($process.ProcessId)."
            }
        }
        if (-not (Test-WatchdogCommandToken $command $ConfigPath)) { continue }
        $matchesHost = (Test-WatchdogCommandToken $command $hostScript) -and $command -match '(?i)(?:^|\s)(?:"-Mode"|-Mode)\s+(?:"Host"|Host)(?=$|\s)'
        $matchesTray = ((Test-WatchdogCommandToken $command $trayScript) -or ((Test-WatchdogCommandToken $command $hostScript) -and -not $matchesHost)) -and
            $command -notmatch '(?i)(?:^|\s)(?:"-Mode"|-Mode)\s+(?:"Stop(?:Host)?"|Stop(?:Host)?)(?=$|\s)'
        if (($isHost -and $matchesHost) -or (-not $isHost -and $matchesTray)) {
            if (-not (Test-WatchdogExecutablePath $process $powershell) -or -not $process.CreationDate) { throw "Cannot verify watchdog process identity $($process.ProcessId)." }
            $process
        }
    }
}

function Test-RoleMutexExists([string]$HeartbeatPath) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hash = [System.BitConverter]::ToString($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($ConfigPath.ToLowerInvariant()))).Replace("-", "").Substring(0, 20)
    } finally { $sha.Dispose() }
    $roles = if ($HeartbeatPath -eq $hostHeartbeatPath) { @("Host") } else { @("TrayUi", "Tray") }
    foreach ($role in $roles) {
        $mutex = $null
        try {
            $mutex = [System.Threading.Mutex]::OpenExisting("Local\DevSpaceWatchdog$role-$hash")
            return $true
        } catch [System.Threading.WaitHandleCannotBeOpenedException] { }
        finally { if ($mutex) { $mutex.Dispose() } }
    }
    return $false
}

function Test-RoleRunning([string]$HeartbeatPath) {
    return @(Get-RoleProcesses $HeartbeatPath).Count -gt 0 -or (Test-RoleMutexExists $HeartbeatPath)
}

function Assert-RoleStopped([string]$HeartbeatPath) {
    if (Test-RoleRunning $HeartbeatPath) { throw "Watchdog role is still running; retaining $HeartbeatPath." }
}

function Remove-StaleHeartbeat([string]$Path) {
    try { if ([System.IO.File]::Exists($Path)) { [System.IO.File]::Delete($Path) } } catch { }
}

function Recover-StaleRole([string]$HeartbeatPath, [int]$ExpectedSessionId = -1) {
    $first = Get-RoleHeartbeatStatus $HeartbeatPath $ExpectedSessionId
    if ($first.state -eq "healthy") { return $true }
    if (Test-RoleRunning $HeartbeatPath) {
        $confirmed = Get-RoleHeartbeatStatus $HeartbeatPath $ExpectedSessionId
        $role = if ($HeartbeatPath -eq $hostHeartbeatPath) { "host" } else { "tray" }
        if ($confirmed.state -eq "healthy") {
            Write-WatchdogEvent $stateDir $config "supervisor" "recovery_suppressed" "$role $($first.reason)" "recheck before stop" "fresh heartbeat; role retained"
            return $true
        }
        if ($first.state -ne "stale" -or $confirmed.state -ne "stale" -or $first.identity -ne $confirmed.identity -or
            $first.reason -ne $confirmed.reason -or $first.sessionId -ne $confirmed.sessionId -or $first.timestamp -ne $confirmed.timestamp) {
            Write-WatchdogEvent $stateDir $config "supervisor" "recovery_deferred" "$role $($first.reason) -> $($confirmed.reason)" "require consistent identity and failure evidence" "role retained"
            return $true
        }
        if ($Mode -eq 'Watch' -and $confirmed.reason -eq 'heartbeat_expired') {
            # After sleep both reads can be old. Wait for a normal pass outside the management lock.
            $prior = $previousExpired[$HeartbeatPath]
            $currentExpired[$HeartbeatPath] = $confirmed
            if (-not $prior -or $prior.timestamp -ne $confirmed.timestamp -or $prior.identity -ne $confirmed.identity -or
                $prior.sessionId -ne $confirmed.sessionId) {
                Write-WatchdogEvent $stateDir $config 'supervisor' 'recovery_deferred' "$role heartbeat_expired" 'confirm next cycle' 'role retained'
                return $true
            }
        }
        Write-WatchdogEvent $stateDir $config "supervisor" "recovery_started" "$role $($confirmed.reason); identity=$($confirmed.identity); ageSeconds=$([Math]::Round($confirmed.ageSeconds,3)); session=$($confirmed.sessionId); expectedSession=$ExpectedSessionId" "stop confirmed stale role" "restart after exit proof"
        Write-WatchdogCaptureEvent $ConfigPath 'recovery_decision' @{mode=$Mode; role=$role; first=$first; confirmed=$confirmed} $HeartbeatPath
        if ($HeartbeatPath -eq $hostHeartbeatPath) { Stop-RoleReliably $HeartbeatPath $hostScript "StopHost" }
        else {
            $stopScript = if ([System.IO.File]::Exists($trayScript)) { $trayScript } else { $hostScript }
            Stop-RoleReliably $HeartbeatPath $stopScript "Stop"
        }
    }
    Assert-RoleStopped $HeartbeatPath
    Remove-StaleHeartbeat $HeartbeatPath
    return $false
}

function Stop-RoleFromHeartbeat([string]$HeartbeatPath) {
    $heartbeat = Read-RoleHeartbeat $HeartbeatPath
    if (-not $heartbeat) {
        # A graceful exit removes the heartbeat before PowerShell finishes teardown.
        # Wait for the identity-checked process; never force-kill without its heartbeat.
        foreach ($observed in @(Get-RoleProcesses $HeartbeatPath)) {
            $exiting = Get-Process -Id ([int]$observed.ProcessId) -ErrorAction SilentlyContinue
            if (-not $exiting) { continue }
            try {
                if ([Math]::Abs(($exiting.StartTime.ToUniversalTime() - ([datetime]$observed.CreationDate).ToUniversalTime()).Ticks) -ge 10) { throw 'Watchdog PID was reused; refusing exit proof.' }
                if (-not $exiting.WaitForExit(3000)) { throw "Cannot force-stop watchdog without a valid heartbeat: $HeartbeatPath" }
            } finally { $exiting.Dispose() }
        }
        Assert-RoleStopped $HeartbeatPath
        return
    }
    if ($heartbeat.mutationInProgress) { throw "Watchdog mutation is still draining; retaining $HeartbeatPath." }
    $matches = @(Get-RoleProcesses $HeartbeatPath | Where-Object { [int]$_.ProcessId -eq [int]$heartbeat.pid })
    if ($matches.Count -ne 1 -or [Math]::Abs((([datetime]$matches[0].CreationDate).ToUniversalTime() - $heartbeat.processStartUtc.UtcDateTime).Ticks) -ge 10) { throw "Cannot prove watchdog heartbeat process identity: $HeartbeatPath" }
    $process = Get-Process -Id ([int]$heartbeat.pid) -ErrorAction Stop
    try {
        if ([Math]::Abs(($process.StartTime.ToUniversalTime() - ([datetime]$matches[0].CreationDate).ToUniversalTime()).Ticks) -ge 10) { throw "Watchdog PID was reused; refusing to stop it." }
        Write-WatchdogCaptureEvent $ConfigPath 'force_stop_sending' @{mode=$Mode; targetPid=$process.Id; targetStartUtc=$process.StartTime.ToUniversalTime().ToString('o')} $HeartbeatPath
        $process.Kill()
        if (-not $process.WaitForExit(3000)) {
            Write-WatchdogCaptureEvent $ConfigPath 'force_stop_timeout' @{targetPid=$process.Id}
            throw "Watchdog process did not exit after termination."
        }
        Write-WatchdogCaptureEvent $ConfigPath 'force_stop_exited' @{targetPid=$process.Id}
    } finally { $process.Dispose() }
    Assert-RoleStopped $HeartbeatPath
}

function Stop-RoleReliably([string]$HeartbeatPath, [string]$ScriptPath, [string]$ChildMode) {
    if (-not (Test-RoleRunning $HeartbeatPath)) { Remove-StaleHeartbeat $HeartbeatPath; return }
    Write-WatchdogCaptureEvent $ConfigPath 'role_stop_requested' @{mode=$Mode; childMode=$ChildMode} $HeartbeatPath
    Start-HiddenWatchdogProcess $ScriptPath $ChildMode
    # Give the role enough time to drain HTTP/runspace work after the stop event.
    # Two seconds was too aggressive on production PCs and forced an unnecessary
    # cross-process Kill fallback while the same-user role was still exiting.
    $deadline = [DateTimeOffset]::UtcNow.AddSeconds(10)
    while ((Test-RoleRunning $HeartbeatPath) -and [DateTimeOffset]::UtcNow -lt $deadline) {
        Start-Sleep -Milliseconds 100
    }
    if (Test-RoleRunning $HeartbeatPath) { Stop-RoleFromHeartbeat $HeartbeatPath }
    Assert-RoleStopped $HeartbeatPath
    Write-WatchdogCaptureEvent $ConfigPath 'role_stop_complete' @{mode=$Mode; childMode=$ChildMode}
    Remove-StaleHeartbeat $HeartbeatPath
}

if ($Mode -eq "CheckStopped") {
    Assert-RoleStopped $trayHeartbeatPath
    Assert-RoleStopped $hostHeartbeatPath
    return
}

if ($Mode -eq "RepairOpenCodexTray") {
    Start-InteractiveOpenCodexTray (Get-ActiveConsoleSessionId)
    return
}

if ($Mode -eq "Stop") {
    $lease = $null
    try {
        $lease = Enter-StackOperation -InstallDir (Split-Path $ConfigPath -Parent)
        [IO.File]::WriteAllText((Join-Path $stateDir 'watchdog-manual-stop.flag'), 'Stopped explicitly or for maintenance')
        [IO.File]::WriteAllText((Join-Path $stateDir 'watchdog-supervisor-generation'), [guid]::NewGuid().ToString('N'))
        # Stop the Thin Tray first and prove it is gone before touching the Host.
        # Otherwise a still-running Tray can auto-repair the Host in the middle of an upgrade.
        $stopScript = if ([System.IO.File]::Exists($trayScript)) { $trayScript } else { $hostScript }
        Stop-RoleReliably $trayHeartbeatPath $stopScript "Stop"
        Stop-RoleReliably $hostHeartbeatPath $hostScript "StopHost"
    } finally { Exit-StackOperation $lease }
    return
}

function Invoke-HostRepair {
    Stop-RoleReliably $hostHeartbeatPath $hostScript "StopHost"
    Assert-RoleStopped $hostHeartbeatPath
    Start-HiddenWatchdogProcess $hostScript "Host"
}

function Invoke-BootstrapRun([string]$RequestedMode) {
    $lease = $null
    try {
        # Acquiring the lock closes the race between cached Tray busy state and a new update.
        $lease = Enter-StackOperation -InstallDir (Split-Path $ConfigPath -Parent)
        if ($RequestedMode -eq "RepairHost") { Invoke-HostRepair; return }
        if (-not (Recover-StaleRole $hostHeartbeatPath)) {
            Start-HiddenWatchdogProcess $hostScript "Host"
        }
        Start-Sleep -Milliseconds 150
        $activeConsoleSession = Get-ActiveConsoleSessionId
        if (-not (Recover-StaleRole $trayHeartbeatPath $activeConsoleSession)) {
            Start-InteractiveWatchdogTray $activeConsoleSession
        }
    } finally { Exit-StackOperation $lease }
}

function Wait-SupervisorGeneration([string]$Path, [string]$Generation) {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    # Keep the 15-second health cadence, but observe cross-session stop/upgrade requests promptly.
    do {
        $pollStart = $timer.ElapsedMilliseconds
        Start-Sleep -Milliseconds 250
        try { $current = [string](Read-WatchdogText $Path) }
        catch [IO.IOException] { return $false } # The main loop rechecks and reports unreadable state.
        if ($current -ne $Generation) { return $false }
        # A suspended poll cannot confirm a hang. Slow process discovery outside this wait can.
        if ($timer.ElapsedMilliseconds - $pollStart -ge 15000) { return $false }
    } while ($timer.ElapsedMilliseconds -lt 15000)
    return $true
}

$pausePath = Join-Path $stateDir 'watchdog-manual-stop.flag'
if ($Mode -in @('Run','Watch')) { [IO.File]::Delete($pausePath) }
if ($Mode -ne 'Watch') { Invoke-BootstrapRun $Mode; return }
$hasher = [Security.Cryptography.SHA256]::Create()
try { $guardName = 'Local\DevSpaceWatchdogSupervisor-' + [BitConverter]::ToString($hasher.ComputeHash([Text.Encoding]::UTF8.GetBytes($ConfigPath.ToLowerInvariant()))).Replace('-', '') }
finally { $hasher.Dispose() }
$guard = New-Object Threading.Mutex($false, $guardName)
$ownsGuard = $false
$generationPath = Join-Path $stateDir 'watchdog-supervisor-generation'
$generation = if ([IO.File]::Exists($generationPath)) { [IO.File]::ReadAllText($generationPath) } else { '' }
try {
    try { $ownsGuard = $guard.WaitOne(20000) } catch [Threading.AbandonedMutexException] { $ownsGuard = $true }
    if (-not $ownsGuard) { return }
    $worker = [Diagnostics.Process]::GetCurrentProcess()
    try { $supervisorStart = $worker.StartTime.ToUniversalTime().ToString('o') } finally { $worker.Dispose() }
    $currentExpired = @{}
    while ($true) {
        $previousExpired = $currentExpired
        $currentExpired = @{}
        try {
            $currentGeneration = if ([IO.File]::Exists($generationPath)) { [IO.File]::ReadAllText($generationPath) } else { '' }
            if ($currentGeneration -ne $generation) { break }
            Write-WatchdogAtomicJson (Join-Path $stateDir 'watchdog-supervisor-heartbeat.json') ([pscustomobject]@{pid=$PID;role='supervisor';timestamp=[DateTimeOffset]::UtcNow.ToString('o');processStartUtc=$supervisorStart})
            if (-not [IO.File]::Exists($pausePath) -and -not (Test-StackOperationBusy -InstallDir (Split-Path $ConfigPath -Parent))) {
                Invoke-BootstrapRun 'Run'
            }
        } catch {
            try { Write-WatchdogEvent $stateDir $config 'supervisor' 'recovery_failed' (Protect-WatchdogText $_.Exception.Message) 'retry later' 'roles preserved' } catch { }
        }
        if (-not (Wait-SupervisorGeneration $generationPath $generation)) { $currentExpired.Clear() }
    }
} finally { if ($ownsGuard) { $guard.ReleaseMutex() }; $guard.Dispose() }
