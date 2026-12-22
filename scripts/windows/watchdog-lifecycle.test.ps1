[CmdletBinding()]
param()
$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "watchdog-control-core.ps1")

function Assert-True([string]$Name, [bool]$Value) { if (-not $Value) { throw "$Name failed." } }
function Assert-Throws([string]$Name, [scriptblock]$Action, [string]$Pattern) {
    try { & $Action; throw "$Name did not throw." }
    catch { if ($_.Exception.Message -notmatch $Pattern) { throw } }
}
function Read-TestAst([string]$Name) {
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot $Name), [ref]$null, [ref]$errors)
    if ($errors.Count) { throw $errors[0].Message }
    return $ast
}

$bootstrapAst = Read-TestAst "devspace-watchdog-bootstrap.ps1"
$nativeStart = $bootstrapAst.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq "Start-HiddenNativeProcess" }, $true)
$launchStatement = $nativeStart.Body.EndBlock.Statements | Where-Object { $_.Extent.Text.Contains('[System.Diagnostics.Process]::Start($psi)') } | Select-Object -First 1
$savedOperationToken = $env:DEVSPACE_STACK_OPERATION_TOKEN
try {
    $env:DEVSPACE_STACK_OPERATION_TOKEN = "fixture-supervisor-token"
    $FilePath = "fixture.exe"; $Arguments = @(); $RuntimeDirectory = $PSScriptRoot
    foreach ($statement in $nativeStart.Body.EndBlock.Statements) {
        if ($statement.Extent.StartOffset -ge $launchStatement.Extent.StartOffset) { break }
        Invoke-Expression $statement.Extent.Text
    }
    Assert-True "persistent role and interactive launcher environment excludes manager token" (-not $psi.EnvironmentVariables.ContainsKey("DEVSPACE_STACK_OPERATION_TOKEN"))
    Assert-True "bootstrap keeps its own token until lease release" ($env:DEVSPACE_STACK_OPERATION_TOKEN -eq "fixture-supervisor-token")
} finally { $env:DEVSPACE_STACK_OPERATION_TOKEN = $savedOperationToken }
foreach ($name in @("Convert-NativeArgument", "Read-RoleHeartbeat", "Get-RoleProcesses", "Get-RoleHeartbeatStatus", "Test-RoleHeartbeatFresh", "Test-RoleMutexExists", "Test-RoleRunning", "Assert-RoleStopped", "Remove-StaleHeartbeat", "Recover-StaleRole", "Stop-RoleFromHeartbeat", "Stop-RoleReliably", "Invoke-HostRepair", "Invoke-BootstrapRun")) {
    $definition = $bootstrapAst.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name }, $true)
    if (-not $definition) { throw "Missing function $name" }
    Invoke-Expression $definition.Extent.Text
}
$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ("devspace-lifecycle-test-" + [guid]::NewGuid().ToString("N"))
$heldMutex = $null
try {
    [void][IO.Directory]::CreateDirectory($tempRoot)
    $ConfigPath = Join-Path $tempRoot "devspace-watchdog.config.json"
    $hostScript = Join-Path $tempRoot "devspace-watchdog-tray.ps1"
    $trayScript = Join-Path $tempRoot "devspace-watchdog-tray-ui.ps1"
    $hostHeartbeatPath = Join-Path $tempRoot "watchdog-host-heartbeat.json"
    $trayHeartbeatPath = Join-Path $tempRoot "watchdog-tray-heartbeat.json"
    $powershell = Join-Path $env:WINDIR "System32\WindowsPowerShell\v1.0\powershell.exe"
    $freshHeartbeatSeconds = 15
    $script:alive = $false
    $script:signals = 0
    $script:kills = 0
    $script:killError = $false
    $script:exitAfterKill = $true
    $script:inventory = @()
    $script:cimReads = 0
    $script:populateUnreadableAfterRead = $false
    function Get-CimInstance {
        param($ClassName, $Filter)
        $script:cimReads++
        if ($script:populateUnreadableAfterRead -and $script:cimReads -ge 2 -and $script:inventory.Count -gt 1 -and -not [string]$script:inventory[1].CommandLine) {
            $script:inventory[1].CommandLine = 'powershell.exe -NoProfile -Command unrelated'
        }
        if (-not $script:alive) { return @() }
        if ($Filter -match 'ProcessId\s*=\s*(\d+)') {
            $requestedId = [int]$Matches[1]
            return @($script:inventory | Where-Object { $_.ProcessId -eq $requestedId })
        }
        return $script:inventory
    }
    $script:childModes = @()
    function Start-HiddenWatchdogProcess { param($ScriptPath, $ChildMode) $script:signals++; $script:childModes += $ChildMode }
    function Get-Process { param($Id) if ($Id -eq 999) { return $null }; return $script:fakeProcess }
    function Write-TestHeartbeat([bool]$Busy = $false) {
        Write-WatchdogAtomicJson $hostHeartbeatPath ([pscustomobject]@{pid=42;processStartUtc=([DateTimeOffset]$started).ToString('o');timestamp=[DateTimeOffset]::UtcNow.ToString("o");sessionId=0;mutationInProgress=$Busy}) 5
    }
    function Write-WatchdogEvent { }

    $sha = [Security.Cryptography.SHA256]::Create()
    try { $hash = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($ConfigPath.ToLowerInvariant()))).Replace("-", "").Substring(0,20) }
    finally { $sha.Dispose() }
    $heldMutex = New-Object Threading.Mutex($true, "Local\DevSpaceWatchdogHost-$hash")
    Assert-True "role mutex proves liveness without heartbeat" (Test-RoleRunning $hostHeartbeatPath)
    Assert-True "live mutex defers recovery without heartbeat" (Recover-StaleRole $hostHeartbeatPath)
    Assert-True "missing heartbeat recovery never signals or launches" ($script:signals -eq 0)
    $heldMutex.ReleaseMutex(); $heldMutex.Dispose(); $heldMutex = $null

    $started = [datetime]::UtcNow.AddMinutes(-1)
    $script:inventory = @([pscustomobject]@{ProcessId=42;SessionId=0;ExecutablePath=$powershell;CreationDate=$started;CommandLine=('powershell.exe -File "' + $hostScript + '" -Mode Host -ConfigPath "' + $ConfigPath + '"')})
    $script:fakeProcess = [pscustomobject]@{StartTime=$started}
    $script:fakeProcess | Add-Member ScriptMethod Kill { $script:kills++; if ($script:killError) { throw "fixture access denied" }; if ($script:exitAfterKill) { $script:alive=$false } }
    $script:fakeProcess | Add-Member ScriptMethod WaitForExit { param($Timeout) return -not $script:alive }
    $script:fakeProcess | Add-Member ScriptMethod Dispose { }
    $script:alive = $true
    Write-TestHeartbeat
    Assert-True "cross-session exact Host identity is recognized" ((Get-RoleProcesses $hostHeartbeatPath).ProcessId -eq 42)
    Assert-True "Host does not count as Tray" (@(Get-RoleProcesses $trayHeartbeatPath).Count -eq 0)
    $originalCommand = $script:inventory[0].CommandLine
    $script:inventory += [pscustomobject]@{ProcessId=999;CommandLine=$null}
    Assert-True "exited unreadable CIM row does not block role discovery" (@(Get-RoleProcesses $hostHeartbeatPath).Count -eq 1)
    $script:inventory[1].ProcessId=998
    $script:cimReads = 0
    $script:populateUnreadableAfterRead = $true
    Assert-True "transient unreadable live process is retried then ignored when unrelated" (@(Get-RoleProcesses $hostHeartbeatPath).Count -eq 1)
    Assert-True "transient unreadable process triggered a bounded CIM retry" ($script:cimReads -ge 2)
    $script:populateUnreadableAfterRead = $false
    $script:inventory[1].CommandLine = $null
    $script:cimReads = 0
    Assert-Throws "live unreadable process still blocks recovery" { Get-RoleProcesses $hostHeartbeatPath } 'Cannot verify PowerShell process 998'
    Write-TestHeartbeat
    Assert-True "fresh verified Host heartbeat is independent of unrelated unreadable processes" (Test-RoleHeartbeatFresh $hostHeartbeatPath)
    Assert-Throws "unreadable process still prevents proof of exit" { Assert-RoleStopped $hostHeartbeatPath } 'Cannot verify PowerShell process 998'
    $script:inventory[0].CreationDate = $started.AddMinutes(-5)
    Assert-True "reused heartbeat PID cannot prove health" (-not (Test-RoleHeartbeatFresh $hostHeartbeatPath))
    $script:inventory[0].CreationDate = $started
    $script:inventory = @($script:inventory[0])

    # Use production argument serialization so the fixture matches actual launches.
    $quotedHostCommand = (@($powershell, "-File", $hostScript, "-Mode", "Host", "-ConfigPath", $ConfigPath) | ForEach-Object { Convert-NativeArgument $_ }) -join " "
    $script:inventory[0].CommandLine = $quotedHostCommand
    Assert-True "production quoted Host is recognized" ((Get-RoleProcesses $hostHeartbeatPath).ProcessId -eq 42)
    Assert-True "quoted Host heartbeat is fresh" (Test-RoleHeartbeatFresh $hostHeartbeatPath)
    Assert-True "quoted Host is live" (Test-RoleRunning $hostHeartbeatPath)
    Assert-Throws "quoted Host prevents stopped proof" { Assert-RoleStopped $hostHeartbeatPath } 'still running'
    Assert-True "fresh quoted Host needs no recovery" (Recover-StaleRole $hostHeartbeatPath)
    Assert-True "fresh Host recovery never signals stop" ($script:signals -eq 0)

    foreach ($invalidStart in @($null,'not-a-date',([DateTimeOffset]$started.AddSeconds(-1)).ToString('o'))) {
        $oldHeartbeat=Read-WatchdogJson $hostHeartbeatPath
        $oldHeartbeat.processStartUtc=$invalidStart
        Write-WatchdogAtomicJson $hostHeartbeatPath $oldHeartbeat 5
        Assert-True "invalid or previous generation heartbeat is not fresh" (-not (Test-RoleHeartbeatFresh $hostHeartbeatPath))
        $beforeKills=$script:kills
        Assert-Throws "invalid or previous generation heartbeat cannot authorize termination" { Stop-RoleFromHeartbeat $hostHeartbeatPath } 'without a valid heartbeat|heartbeat process identity'
        Assert-True "unproven heartbeat leaves live process and file intact" ($script:kills -eq $beforeKills -and $script:alive -and [IO.File]::Exists($hostHeartbeatPath))
        Write-TestHeartbeat
    }
    $preciseHeartbeat=Read-WatchdogJson $hostHeartbeatPath
    $preciseHeartbeat.processStartUtc=([DateTimeOffset]$started.AddTicks(1)).ToString('o')
    Write-WatchdogAtomicJson $hostHeartbeatPath $preciseHeartbeat 5
    Assert-True "CIM sub-microsecond precision difference is accepted" (Test-RoleHeartbeatFresh $hostHeartbeatPath)
    Write-TestHeartbeat

    foreach ($parameter in @('-Mode', '"-Mode"')) {
        foreach ($quoteValue in @($false, $true)) {
            foreach ($roleMode in @("Host", "Stop", "StopHost")) {
                $valueToken = if ($quoteValue) { Convert-NativeArgument $roleMode } else { $roleMode }
                $script:inventory[0].CommandLine = $originalCommand.Replace('-Mode Host', "$parameter $valueToken")
                Assert-True "Host classification for $parameter $valueToken" (@(Get-RoleProcesses $hostHeartbeatPath).Count -eq [int]($roleMode -eq "Host"))
                Assert-True "Host and stop helpers never count as Tray for $parameter $valueToken" (@(Get-RoleProcesses $trayHeartbeatPath).Count -eq 0)
            }
        }
    }
    foreach ($roleScript in @($hostScript, $trayScript)) {
        foreach ($roleMode in @("Run", "Stop")) {
            $script:inventory[0].CommandLine = (@($powershell, "-File", $roleScript, "-Mode", $roleMode, "-ConfigPath", $ConfigPath) | ForEach-Object { Convert-NativeArgument $_ }) -join " "
            Assert-True "quoted $roleMode on $roleScript has correct Tray classification" (@(Get-RoleProcesses $trayHeartbeatPath).Count -eq [int]($roleMode -eq "Run"))
            Assert-True "Tray and stop helper never count as Host" (@(Get-RoleProcesses $hostHeartbeatPath).Count -eq 0)
        }
    }
    $script:inventory[0].CommandLine = $originalCommand.Replace(' -Mode Host', '')
    Assert-True "legacy default Run remains Tray" (@(Get-RoleProcesses $trayHeartbeatPath).Count -eq 1)
    foreach ($invalidMode in @('-Mode HostOther', '-ModeOther Host', '-Mode Run -Other Host')) {
        $script:inventory[0].CommandLine = $originalCommand.Replace('-Mode Host', $invalidMode)
        Assert-True "unrelated Host token does not match: $invalidMode" (@(Get-RoleProcesses $hostHeartbeatPath).Count -eq 0)
    }
    $script:inventory[0].CommandLine = $quotedHostCommand.Replace($hostScript, "$hostScript.other")
    Assert-True "sibling script path does not match either role" (@(Get-RoleProcesses $hostHeartbeatPath).Count -eq 0 -and @(Get-RoleProcesses $trayHeartbeatPath).Count -eq 0)
    $script:inventory[0].CommandLine = $quotedHostCommand
    $script:inventory[0].ExecutablePath = "$powershell.other"
    Assert-Throws "wrong executable cannot claim quoted Host" { Get-RoleProcesses $hostHeartbeatPath } 'Cannot verify watchdog process identity'
    $script:inventory[0].ExecutablePath = $powershell
    $script:inventory[0].CreationDate = $null
    Assert-Throws "missing creation time cannot claim quoted Host" { Get-RoleProcesses $hostHeartbeatPath } 'Cannot verify watchdog process identity'
    $script:inventory[0].CreationDate = $started
    $originalCommand = $quotedHostCommand
    $script:inventory[0].CommandLine = $originalCommand.Replace($ConfigPath, "$ConfigPath.other")
    Assert-True "different configuration does not match" (@(Get-RoleProcesses $hostHeartbeatPath).Count -eq 0)
    $script:inventory[0].CommandLine = $originalCommand
    $script:killError = $true
    Assert-Throws "failed kill propagates through graceful stop" { Stop-RoleReliably $hostHeartbeatPath $hostScript "StopHost" } 'fixture access denied'
    Assert-True "failed stop retains heartbeat and live process" ([IO.File]::Exists($hostHeartbeatPath) -and $script:alive)
    Assert-Throws "failed recovery cannot authorize relaunch" { Recover-StaleRole $hostHeartbeatPath 99 } 'fixture access denied'
    Assert-True "failed recovery preserves evidence" ([IO.File]::Exists($hostHeartbeatPath) -and $script:alive)
    $script:killError = $false
    $script:exitAfterKill = $false
    Assert-Throws "termination timeout is not exit proof" { Stop-RoleFromHeartbeat $hostHeartbeatPath } 'did not exit'
    Assert-True "termination timeout retains heartbeat" ([IO.File]::Exists($hostHeartbeatPath))
    Write-TestHeartbeat $true
    $beforeKills = $script:kills
    Assert-Throws "active mutation blocks forced stop" { Stop-RoleFromHeartbeat $hostHeartbeatPath } 'mutation is still draining'
    Assert-True "active mutation is not killed" ($script:kills -eq $beforeKills -and [IO.File]::Exists($hostHeartbeatPath))
    Write-TestHeartbeat
    $script:fakeProcess.StartTime = $started.AddSeconds(1)
    Assert-Throws "PID reuse blocks forced stop" { Stop-RoleFromHeartbeat $hostHeartbeatPath } 'PID was reused'
    Assert-True "PID reuse does not kill" ($script:kills -eq $beforeKills)
    $script:fakeProcess.StartTime = $started
    $script:exitAfterKill = $true
    Stop-RoleReliably $hostHeartbeatPath $hostScript "StopHost"
    Assert-True "proven exit removes heartbeat" (-not $script:alive -and -not [IO.File]::Exists($hostHeartbeatPath))

    $script:alive = $true
    $beforeKills = $script:kills
    Assert-Throws "missing heartbeat does not authorize a kill" { Stop-RoleFromHeartbeat $hostHeartbeatPath } 'without a valid heartbeat'
    $script:fakeProcess | Add-Member ScriptMethod WaitForExit { param($Timeout) $script:alive=$false; return $true } -Force
    Stop-RoleFromHeartbeat $hostHeartbeatPath
    Assert-True "heartbeat teardown race waits for exit without kill" (-not $script:alive -and $script:kills -eq $beforeKills)
    $script:fakeProcess | Add-Member ScriptMethod WaitForExit { param($Timeout) return -not $script:alive } -Force

    $script:alive = $true
    Write-TestHeartbeat
    $beforeKills = $script:kills
    Assert-True "wrong-session quoted Host is recovered" (-not (Recover-StaleRole $hostHeartbeatPath 99))
    Assert-True "quoted recovery stops the verified Host and removes heartbeat" ($script:kills -eq $beforeKills + 1 -and -not $script:alive -and -not [IO.File]::Exists($hostHeartbeatPath))

    # Execute the same locked RepairHost branch used by the queued Tray action.
    $script:lockBusy=$true; $script:leasesReleased=0
    function Enter-StackOperation { param($InstallDir) if ($script:lockBusy) { throw "fixture management is busy" }; return [pscustomobject]@{fixture=$true} }
    function Exit-StackOperation { param($Lease) if ($Lease) { $script:leasesReleased++ } }
    function Start-InteractiveWatchdogTray { throw "RepairHost must never touch Thin Tray" }
    $beforeSignals=$script:signals
    Assert-Throws "busy manager blocks repair before role mutation" { Invoke-BootstrapRun "RepairHost" } 'fixture management is busy'
    Assert-True "busy repair never signals or launches" ($script:signals -eq $beforeSignals)
    $script:lockBusy=$false; $script:alive=$true
    Write-TestHeartbeat $true
    $script:childModes=@()
    Assert-Throws "repair cannot relaunch while active mutation drains" { Invoke-BootstrapRun "RepairHost" } 'mutation is still draining'
    Assert-True "failed repair only signals Host and preserves evidence" ($script:childModes.Count -eq 1 -and $script:childModes[0] -eq "StopHost" -and $script:alive -and [IO.File]::Exists($hostHeartbeatPath))
    Assert-True "failed repair releases management lease" ($script:leasesReleased -eq 1)
    Write-TestHeartbeat
    $script:childModes=@()
    Invoke-BootstrapRun "RepairHost"
    Assert-True "repair starts Host only after proven exit" (($script:childModes -join ",") -eq "StopHost,Host" -and -not $script:alive -and -not [IO.File]::Exists($hostHeartbeatPath))
    Assert-True "successful repair releases management lease" ($script:leasesReleased -eq 2)
    $stopBranch = @($bootstrapAst.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.IfStatementAst] -and $_.Clauses[0].Item1.Extent.Text -eq '$Mode -eq "Stop"' })[0]
    $lockedStop = @($stopBranch.Clauses[0].Item2.Statements | Where-Object { $_ -is [System.Management.Automation.Language.TryStatementAst] })[0]
    Assert-True "direct Stop owns a management lease" ($null -ne $lockedStop)
    $script:lockBusy=$true; $beforeSignals=$script:signals
    Assert-Throws "busy manager blocks direct Stop" { Invoke-Expression $lockedStop.Extent.Text } 'fixture management is busy'
    Assert-True "blocked direct Stop never signals roles" ($script:signals -eq $beforeSignals)
    $script:lockBusy=$false

    $installerAst = Read-TestAst "install-devspace-watchdog-tray.ps1"
    foreach ($parent in @('stack-activate.ps1','install-devspace-watchdog.ps1')) {
        $parentAst = Read-TestAst $parent
        $catch = $parentAst.Find({param($node) $node -is [Management.Automation.Language.CatchClauseAst] -and $node.Extent.Text.Contains('Undo-InstallTransaction')}, $true)
        $installTransaction = $transaction = @{completed=$false; backupPath='parent backup'}
        $conflict = [IO.InvalidDataException]::new('conflicting Tray bytes')
        $conflict.Data['TrayFileRecoveryRequired'] = $true
        Assert-Throws "$parent propagates unresolved file recovery" {
            try { throw $conflict } catch { Invoke-Expression $catch.Body.Extent.Text.Substring(1,$catch.Body.Extent.Text.Length-2) }
        } 'ROLLBACK_FAILED: conflicting Tray bytes.*parent backup'
    }
    foreach ($helper in @('Copy-InstallerFileWithRetry','Get-InstallerTargetHash','Set-InstallerFile','Undo-InstallerFileChanges')) {
        $definition = $installerAst.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $helper }, $true)
        Invoke-Expression $definition.Extent.Text
    }
    $InstallDir = Join-Path $tempRoot "install"
    $backupPath = Join-Path $InstallDir "configuration-backups\fixture"
    $payloadPath = Join-Path $backupPath "payload"
    [void][IO.Directory]::CreateDirectory($payloadPath)
    $files = @("run-devspace-watchdog-tray-hidden.vbs")
    $retiredFiles = @("devspace-watchdog-tray-launcher.exe")
    [IO.File]::WriteAllText((Join-Path $InstallDir $files[0]), "old launcher calls native exe")
    [IO.File]::WriteAllText((Join-Path $InstallDir $retiredFiles[0]), "original native payload")
    $overwritten=@(); $createdTargets=@(); $fileChanges=@()
    $backupLoop = $installerAst.Find({ param($node) $node -is [System.Management.Automation.Language.ForEachStatementAst] -and $node.Variable.VariablePath.UserPath -eq "name" -and $node.Condition.Extent.Text -eq '@($files) + @($retiredFiles)' }, $true)
    Assert-True "installer backup loop found" ($null -ne $backupLoop)
    Invoke-Expression $backupLoop.Extent.Text
    Assert-True "retired payload is hash-backed before deletion" ($overwritten.Count -eq 2 -and $createdTargets.Count -eq 0)
    $retireLoop = $installerAst.Find({ param($node) $node -is [System.Management.Automation.Language.ForEachStatementAst] -and $node.Variable.VariablePath.UserPath -eq "retiredName" }, $true)
    Invoke-Expression $retireLoop.Extent.Text
    $retiredTarget = Join-Path $InstallDir $retiredFiles[0]
    Assert-True "retirement removes only backed-up payload" (-not [IO.File]::Exists($retiredTarget))
    $retiredBackups = @($overwritten | Where-Object { $_.name -in $retiredFiles })
    foreach ($scriptName in @("uninstall-devspace-watchdog-tray.ps1", "restore-old-watchdog.ps1")) {
        $consumerAst = Read-TestAst $scriptName
        $hashFunction = $consumerAst.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -match '^Get-(Tray|Restore)FileSha256$' }, $true)
        Invoke-Expression $hashFunction.Extent.Text
        $runningFunction = $consumerAst.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -match '^Test-(Restore)?TrayProcessRunning$' }, $true)
        Invoke-Expression $runningFunction.Extent.Text
        $checkBootstrap = Join-Path $InstallDir "devspace-watchdog-bootstrap.ps1"
        [IO.File]::WriteAllText($checkBootstrap, 'param($Mode, $ConfigPath) if ($Mode -ne "CheckStopped") { throw "wrong check mode" }; throw "fixture role remains live"')
        Assert-Throws "$scriptName independently checks role without heartbeat" { & $runningFunction.Name $InstallDir } 'fixture role remains live'
        [IO.File]::Delete($checkBootstrap)
        $restoreLoop = $consumerAst.Find({ param($node) $node -is [System.Management.Automation.Language.ForEachStatementAst] -and $node.Variable.VariablePath.UserPath -eq "original" -and $node.Body.Extent.Text.Contains('[System.IO.File]::Copy') }, $true)
        Assert-True "$scriptName retired restore loop found" ($null -ne $restoreLoop)
        Invoke-Expression $restoreLoop.Extent.Text
        Assert-True "$scriptName restores original launcher" ([IO.File]::ReadAllText($retiredTarget) -eq "original native payload")
        [IO.File]::WriteAllText($retiredTarget, "later unrelated file")
        Assert-Throws "$scriptName refuses later replacement" { Invoke-Expression $restoreLoop.Extent.Text } 'refusing to overwrite'
        Assert-True "$scriptName preserves later replacement" ([IO.File]::ReadAllText($retiredTarget) -eq "later unrelated file")
        [IO.File]::Delete($retiredTarget)
        $retiredBackupPath = Join-Path $payloadPath $retiredFiles[0]
        [IO.File]::WriteAllText($retiredBackupPath, "corrupt backup")
        Assert-Throws "$scriptName refuses corrupt backup" { Invoke-Expression $restoreLoop.Extent.Text } 'backup is missing or corrupt'
        [IO.File]::WriteAllText($retiredBackupPath, "original native payload")
    }
    Undo-InstallerFileChanges $fileChanges $backupPath
    Assert-True "installer catch restores retired payload" ([IO.File]::ReadAllText($retiredTarget) -eq "original native payload")

    & {
        $publish = $installerAst.Find({param($node) $node -is [System.Management.Automation.Language.ForEachStatementAst] -and $node.Condition.Extent.Text -eq '$files' -and $node.Body.Extent.Text.Contains('$installed +=')}, $true)
        $publishBody = $publish.Extent.Text.Replace('$PSScriptRoot', '$candidateDir')
        $candidateDir = Join-Path $tempRoot 'candidate-files'
        [void][IO.Directory]::CreateDirectory($candidateDir)
        $files = @('replace.txt','added.txt','untouched.txt')
        $retiredFiles = @(); $overwritten=@(); $createdTargets=@(); $installed=@(); $fileChanges=@()
        foreach ($name in $files) { [IO.File]::WriteAllText((Join-Path $candidateDir $name), 'candidate') }
        $existing = Join-Path $InstallDir 'replace.txt'
        $added = Join-Path $InstallDir 'added.txt'
        $untouched = Join-Path $InstallDir 'untouched.txt'
        [IO.File]::WriteAllText($existing, 'original')
        $priorInstall = @{installedFiles=@(@{name='replace.txt'; sha256=(Get-WatchdogFileSha256 $existing)})}
        [IO.File]::WriteAllText($existing, 'custom version')
        Assert-Throws 'existing receipt protects local edits before installing' { Invoke-Expression $backupLoop.Extent.Text } 'differs from the previous receipt'
        Assert-True 'existing local version preserved' ([IO.File]::ReadAllText($existing) -ceq 'custom version')
        [IO.File]::Delete((Join-Path $payloadPath 'replace.txt'))
        [IO.File]::WriteAllText($existing, 'original')
        Invoke-Expression $backupLoop.Extent.Text
        [IO.File]::WriteAllText($untouched, 'created after backup')
        try { Invoke-Expression $publishBody; throw 'Missing ownership rejection' } catch { if ($_.Exception.Message -notlike '*File changed*') { throw } }
        Assert-True 'only completed writes are tracked' ($fileChanges.Count -eq 2)
        [IO.File]::WriteAllText($existing, 'edited after install')
        Assert-Throws 'rollback reports the edited target' { Undo-InstallerFileChanges $fileChanges $backupPath } 'recovery needs attention'
        Assert-True 'rollback preserves edited and unowned files while removing its own addition' (([IO.File]::ReadAllText($existing) -ceq 'edited after install') -and ([IO.File]::ReadAllText($untouched) -ceq 'created after backup') -and -not [IO.File]::Exists($added))
        [IO.File]::WriteAllText($existing, 'candidate')
        Undo-InstallerFileChanges $fileChanges $backupPath
        Undo-InstallerFileChanges $fileChanges $backupPath
        Assert-True 'verified rollback can be retried' ([IO.File]::ReadAllText($existing) -ceq 'original')
    }

    $invokeFunction = $installerAst.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq "Invoke-InstalledWatchdogBootstrap" }, $true)
    Invoke-Expression $invokeFunction.Extent.Text
    $oldBootstrap = Join-Path $InstallDir "devspace-watchdog-bootstrap.ps1"
    [IO.File]::WriteAllText($oldBootstrap, '[CmdletBinding()] param([ValidateSet("Run")][string]$Mode, [string]$ConfigPath)')
    Assert-True "rollback Run supports old bootstrap without RuntimeDirectory" (Invoke-InstalledWatchdogBootstrap "Run")
    [IO.File]::Delete($oldBootstrap)

    # Evaluate the real installer guards with no dashboard/heartbeat evidence,
    # but an independent lifecycle check reporting a live thin Tray.
    $installTry = @($installerAst.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.TryStatementAst] })[0]
    $loginWriter = $installerAst.Find({param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Set-InstallTrayAutostart'}, $true)
    Assert-True 'install and rollback leave the Windows login entry alone' ($null -eq $loginWriter)
    & {
        # Run the install transaction against a disposable directory. Stop is a sentinel.
        . (Join-Path $PSScriptRoot 'watchdog-install-transaction.ps1')
        function Invoke-TestInstall {
            [CmdletBinding(SupportsShouldProcess)]param()
            Invoke-Expression $installTry.Extent.Text
        }
        function Invoke-InstalledWatchdogStop { $script:earlyStops++; return $true }
        function Test-InstalledTrayProcess { throw 'rollback reached before installation' }
        function Enter-StackOperation { if ($busy) { throw 'fixture lease busy' }; return @{fixture=$true} }
        function Exit-StackOperation { $script:earlyReleases++ }
        function Get-InstallTrayAutostart { return $registryValue }
        function Copy-InstallerFileWithRetry { throw 'fixture reached payload backup' }
        $trayInstallLease = $null
        $script:earlyStops = 0; $script:earlyReleases = 0
        $busy = $true
        Assert-Throws 'busy install keeps the original lock error' { Invoke-TestInstall } 'fixture lease busy'
        $busy = $false
        $payloadPath = Join-Path $tempRoot 'backup-parent-file\payload'
        [IO.File]::WriteAllText((Split-Path $payloadPath), 'block backup directory')
        Assert-Throws 'backup preparation keeps its original error' { Invoke-TestInstall } 'CreateDirectory'
        Assert-True 'preparation failures never stop existing roles and release only owned leases' ($script:earlyStops -eq 0 -and $script:earlyReleases -eq 1)
        $payloadPath = Join-Path $backupPath 'payload'
        $recordPath = Join-Path $InstallDir 'fixture-receipt.json'
        $runName = 'Tray'; $runValue = 'new'; $registryValue = $null
        Assert-Throws 'fresh install accepts no previous entry' { Invoke-TestInstall } 'fixture reached payload backup'
        $registryValue = $runValue
        Assert-Throws 'reinstall recognizes a retained exact entry without a receipt' { Invoke-TestInstall } 'fixture reached payload backup'
        $registryValue = 'user edit'
        Assert-Throws 'reinstall without a receipt preserves an unknown entry' { Invoke-TestInstall } 'autostart changed outside'
        $registryValue = $null
        $supervisorSpec = Get-InstallSupervisorTaskSpec $InstallDir
        $runName = $supervisorSpec.name.Replace('Supervisor','Tray')
        $receipt = $installerAst.Find({param($node) $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -eq '$manifest'}, $true)
        foreach ($existingRun in @($null, $runValue)) {
            $saved = (Invoke-Expression $receipt.Right.Extent.Text) | ConvertTo-Json -Depth 8 | ConvertFrom-Json
            if ($null -eq $existingRun) {
                Assert-True 'no login entry uses receipt version 2' ($saved.schemaVersion -eq 2)
                Assert-InstallLoginRecord $saved $supervisorSpec
            }
            else { Assert-True 'retained entry recorded as its own predecessor' ($saved.schemaVersion -eq 1 -and $saved.runValue -ceq $runValue -and $saved.previousRunValue -ceq $runValue) }
        }
        $noLogin = @{schemaVersion=2;installDir=$InstallDir;supervisorTask=$supervisorSpec.name;runName=$runName;runValue=$null;previousRunValue=$null}
        [IO.File]::WriteAllText($recordPath, ($noLogin | ConvertTo-Json))
        Assert-Throws 'reinstall keeps startup entry absent' { Invoke-TestInstall } 'fixture reached payload backup'
        $registryValue = $runValue
        Assert-Throws 'reinstall refuses even a familiar entry that appeared later' { Invoke-TestInstall } 'autostart changed outside'
        [IO.File]::WriteAllText($recordPath, (@{installDir=$InstallDir; runName=$runName; runValue='old'} | ConvertTo-Json))
        foreach ($registryValue in @('old','new')) {
            Assert-Throws 'upgrade accepts the recorded or already current entry' { Invoke-TestInstall } 'fixture reached payload backup'
        }
        foreach ($registryValue in @('user edit',$null)) {
            Assert-Throws 'upgrade preserves a changed or removed login entry' { Invoke-TestInstall } 'autostart changed outside'
        }
        Assert-True 'autostart preflight failures never stop roles' ($script:earlyStops -eq 0)
    }
    $stopGuard = @($installTry.Body.Statements | Where-Object { $_ -is [System.Management.Automation.Language.IfStatementAst] -and $_.Extent.Text.Contains('refusing deployment.') -and $_.Extent.Text.Contains('Invoke-InstalledWatchdogStop') })[0]
    $proofGuard = @($installTry.Body.Statements | Where-Object { $_ -is [System.Management.Automation.Language.IfStatementAst] -and $_.Extent.Text.Contains('refusing deployment.') -and $_.Extent.Text.Contains('CheckStopped') })[0]
    Assert-True "stop and proof are unconditional top-level deployment guards" ($null -ne $stopGuard -and $null -ne $proofGuard)
    $script:stopCalls=0; $script:proofFails=$true; $script:deployReached=$false
    function Invoke-InstalledWatchdogStop { $script:stopCalls++; return $true }
    function Invoke-InstalledWatchdogBootstrap { param($Mode) if ($script:proofFails) { throw "fixture thin Tray remains live" }; return $true }
    $existingTrayWasRunning=$false
    Assert-Throws "live thin Tray blocks deploy without dashboard owner" {
        Invoke-Expression $stopGuard.Extent.Text
        Invoke-Expression $proofGuard.Extent.Text
        $script:deployReached=$true
    } 'fixture thin Tray remains live'
    Assert-True "host absence never skips stop or permits deployment" ($script:stopCalls -eq 1 -and -not $script:deployReached)
    $script:proofFails=$false
    Invoke-Expression $stopGuard.Extent.Text
    Invoke-Expression $proofGuard.Extent.Text

    $rollbackGuard = $installerAst.Find({ param($node) $node -is [System.Management.Automation.Language.IfStatementAst] -and $node.Clauses[0].Item1.Extent.Text.Contains('$rolesStopped -and') }, $true)
    Assert-True "rollback has independent exit proof guard" ($null -ne $rollbackGuard)
    $rolesStopped=$false; $trayStillRunning=$false; $hostStillRunning=$false; $remainingDashboardOwners=@()
    $script:autostartWrites=0
    function Enable-ScheduledTask { $script:autostartWrites++ }
    function Set-ItemProperty { $script:autostartWrites++ }
    function Remove-ItemProperty { $script:autostartWrites++ }
    [IO.File]::WriteAllText($retiredTarget, "live Tray payload must remain")
    Invoke-Expression $rollbackGuard.Extent.Text
    Assert-True "missing heartbeat and listener cannot permit rollback writes" ([IO.File]::ReadAllText($retiredTarget) -eq "live Tray payload must remain")
    Assert-True "failed stop does not restore old autostart or task" ($script:autostartWrites -eq 0)
    $rollbackCatch = $installTry.CatchClauses[0].Body
    $taskRestore = $rollbackCatch.Find({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq "Enable-ScheduledTask" }, $true)
    Assert-True "task restoration is inside proven-exit branch" ($taskRestore.Extent.StartOffset -gt $rollbackGuard.Extent.StartOffset -and $taskRestore.Extent.EndOffset -lt $rollbackGuard.Extent.EndOffset)

    # Execute the actual VBS parser with fake COM objects; Run only prints, never launches.
    $vbs = [IO.File]::ReadAllText((Join-Path $PSScriptRoot "run-devspace-watchdog-tray-hidden.vbs"))
    $vbs = $vbs.Replace('CreateObject("WScript.Shell")', 'New TestShell').Replace('CreateObject("Scripting.FileSystemObject")', 'New TestFileSystem')
    $vbs += @'

Class TestShell
  Function ExpandEnvironmentStrings(value)
    ExpandEnvironmentStrings = "C:\Windows"
  End Function
  Function Run(command, style, wait)
    WScript.Echo command
    Run = 7
  End Function
End Class
Class TestFileSystem
  Function GetParentFolderName(value)
    GetParentFolderName = "C:\fixture"
  End Function
  Function FileExists(value)
    FileExists = True
  End Function
End Class
'@
    $vbsPath = Join-Path $tempRoot "launcher-fixture.vbs"
    [IO.File]::WriteAllText($vbsPath, $vbs)
    $output = & cscript.exe //NoLogo $vbsPath -Stop
    Assert-True "VBS Stop reaches bootstrap and propagates exit" ($LASTEXITCODE -eq 7 -and $output -match ' -Mode Stop -ConfigPath ')
    $output = & cscript.exe //NoLogo $vbsPath
    Assert-True "VBS starts persistent supervisor" ($LASTEXITCODE -eq 7 -and $output -match ' -Mode Watch -ConfigPath ')
    $output = & cscript.exe //NoLogo $vbsPath -Supervisor
    Assert-True "VBS starts scheduled supervisor without a console" ($LASTEXITCODE -eq 7 -and $output -match ' -Mode Watch -ScheduledSupervisor -ConfigPath ')
    $output = & cscript.exe //NoLogo $vbsPath -Invalid
    Assert-True "VBS rejects invalid mode without launch" ($LASTEXITCODE -eq 5 -and -not $output)
    $global:LASTEXITCODE = 0
    & {
        $fixtureRoot = Join-Path $tempRoot 'autostart'
        $backup = Join-Path $fixtureRoot 'configuration-backups\original'
        [void][IO.Directory]::CreateDirectory($backup)
        $manifest = @{installDir=$fixtureRoot; backupPath=$backup; runName='DevSpaceWatchdogTray-0123456789ab'
            runValue='recorded launcher'; previousRunValue='previous launcher'; installedFiles=@(); overwrittenFiles=@(); configBackups=@()}
        $json = $manifest | ConvertTo-Json
        [IO.File]::WriteAllText((Join-Path $backup 'manifest.json'), $json)
        [IO.File]::WriteAllText((Join-Path $fixtureRoot 'watchdog-tray-install.json'), $json)
        $bootstrap = Join-Path $fixtureRoot 'devspace-watchdog-bootstrap.ps1'
        $stopSentinel = 'param($Mode,$ConfigPath) throw "fixture bootstrap called: $Mode"'
        $fixtureKey = [pscustomobject]@{value='changed launcher';kind='String'}
        $fixtureKey | Add-Member ScriptMethod GetValue { param($name,$fallback,$options) return $this.value }
        $fixtureKey | Add-Member ScriptMethod GetValueKind { param($name) return $this.kind }
        $fixtureKey | Add-Member ScriptMethod Dispose {}
        function Get-Item {
            [CmdletBinding()]param($LiteralPath)
            if ($LiteralPath -ne 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run') { throw "Unexpected registry path: $LiteralPath" }
            return $fixtureKey
        }
        function Set-ItemProperty { throw 'Unexpected registry write' }
        function Remove-ItemProperty { throw 'Unexpected registry removal' }
        $recoveryScripts = @('uninstall-devspace-watchdog-tray.ps1','restore-old-watchdog.ps1')
        [IO.File]::WriteAllText($bootstrap, $stopSentinel)
        foreach ($name in $recoveryScripts) {
            $path = Join-Path $PSScriptRoot $name
            $fixtureKey.value = 'changed launcher'
            Assert-Throws "$name previews a conflicting login command" { & $path -InstallDir $fixtureRoot -WhatIf } 'autostart.*changed'
            $fixtureKey.value = $manifest.runValue
            & $path -InstallDir $fixtureRoot -WhatIf
        }
        Assert-True 'recovery previews do not create a lease directory' (-not [IO.Directory]::Exists((Join-Path $fixtureRoot 'stack-management')))
        foreach ($name in $recoveryScripts) {
            [IO.File]::WriteAllText($bootstrap, $stopSentinel)
            $path = Join-Path $PSScriptRoot $name
            foreach ($value in @('changed launcher','',$null)) {
                $fixtureKey.value = $value
                Assert-Throws "$name preserves changed or removed autostart before Stop" { & $path -InstallDir $fixtureRoot -Confirm:$false } 'autostart.*changed'
            }
            $fixtureKey.value = $manifest.runValue
            $fixtureKey.kind = 'ExpandString'
            Assert-Throws "$name refuses a changed registry type" { & $path -InstallDir $fixtureRoot -Confirm:$false } 'autostart.*changed'
            $fixtureKey.kind = 'String'
            Assert-Throws "$name accepts the recorded launcher" { & $path -InstallDir $fixtureRoot -Confirm:$false } 'fixture bootstrap called: Stop'
            [IO.File]::WriteAllText($bootstrap, 'param($Mode,$ConfigPath) if ($Mode -eq "Stop") { $fixtureKey.value = "changed during stop" }')
            Assert-Throws "$name rechecks the launcher before writing" { & $path -InstallDir $fixtureRoot -Confirm:$false } 'autostart.*changed'
        }
        . (Join-Path $PSScriptRoot 'watchdog-install-transaction.ps1')
        $fixtureKey.value = $null
        $manifest.previousRunValue = $null
        Assert-InstallTrayAutostart $manifest 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
    }
    Write-Host "watchdog lifecycle tests passed (mocked processes; temporary payload files only)."
} finally {
    if ($heldMutex) { $heldMutex.ReleaseMutex(); $heldMutex.Dispose() }
    $resolvedTemp = [IO.Path]::GetFullPath($tempRoot)
    $expectedParent = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\'
    if ($resolvedTemp.StartsWith($expectedParent, [StringComparison]::OrdinalIgnoreCase) -and [IO.Path]::GetFileName($resolvedTemp).StartsWith("devspace-lifecycle-test-")) { Remove-Item -LiteralPath $resolvedTemp -Recurse -Force }
}
