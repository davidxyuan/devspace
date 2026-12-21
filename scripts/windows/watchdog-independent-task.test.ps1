$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'watchdog-install-transaction.ps1')
$spec = Get-InstallSupervisorTaskSpec (Join-Path $env:TEMP 'devspace task test')
if ([IO.Path]::GetFileName([string]$spec.executable) -ne 'conhost.exe' -or [string]$spec.arguments -notmatch '^--headless ' -or [string]$spec.arguments -notmatch 'ScheduledSupervisor') { throw 'Supervisor task is not using headless conhost.' }
$script:task = [pscustomobject]@{TaskName=$spec.name;TaskPath='\';Actions=@([pscustomobject]@{Execute=$spec.executable;Arguments=$spec.arguments});Principal=[pscustomobject]@{UserId=$spec.user;LogonType='Interactive';RunLevel='Limited'};Triggers=@();Settings=[pscustomobject]@{Enabled=$true;AllowDemandStart=$true;MultipleInstances='IgnoreNew';ExecutionTimeLimit='PT0S'}}
$script:removed = 0
function Get-ScheduledTask { param($TaskName,$TaskPath) return $script:task }
function Stop-ScheduledTask { param($TaskName,$TaskPath) if ($TaskName -ne $spec.name) { throw 'Wrong task stopped' } }
function Unregister-ScheduledTask { param($TaskName,$TaskPath,$Confirm) $script:removed++ }
Assert-InstallSupervisorTask $script:task $spec
$script:task.Actions[0].Execute=$spec.legacyExecutable; $script:task.Actions[0].Arguments=$spec.legacyArguments
Assert-InstallSupervisorTask $script:task $spec -AllowLegacyAction
$script:task.Actions[0].Execute=$spec.bridgeExecutable; $script:task.Actions[0].Arguments=$spec.bridgeArguments
Assert-InstallSupervisorTask $script:task $spec -AllowLegacyAction
$script:task.Actions[0].Execute=$spec.executable; $script:task.Actions[0].Arguments=$spec.arguments
$script:task.Settings | Add-Member -NotePropertyName RestartCount -NotePropertyValue 3
$script:task.Settings | Add-Member -NotePropertyName RestartInterval -NotePropertyValue 'PT1M'
$script:task.Triggers=@([pscustomobject]@{Enabled=$true;DaysInterval=1;StartBoundary='2020-01-01T00:00:00';CimClass=[pscustomobject]@{CimClassName='MSFT_TaskDailyTrigger'};Repetition=[pscustomobject]@{Interval='PT1M';Duration='P1D';StopAtDurationEnd=$false}})
function Assert-RejectedSupervisorChange($Target, $Field, $Value) {
    $oldValue = $Target.$Field
    $Target | Add-Member -NotePropertyName $Field -NotePropertyValue $Value -Force
    try {
        try { Assert-InstallSupervisorTask $script:task $spec -AllowLegacyAction }
        catch { if ($_.Exception.Message -like 'Supervisor scheduled task identity/settings changed*') { return }; throw }
        throw "Unexpected supervisor $Field accepted"
    } finally { $Target.$Field = $oldValue }
}
Assert-RejectedSupervisorChange $script:task.Triggers[0] EndBoundary ([datetime]::Today.AddDays(-1).ToString('s'))
Assert-RejectedSupervisorChange $script:task.Triggers[0] EndBoundary ([datetime]::Today.AddDays(1).ToString('s'))
Assert-RejectedSupervisorChange $script:task.Triggers[0] StartBoundary ([datetime]::Today.AddDays(1).ToString('s'))
Assert-RejectedSupervisorChange $script:task.Triggers[0] StartBoundary 'invalid'
Assert-RejectedSupervisorChange $script:task.Triggers[0] RandomDelay 'PT15M'
Assert-RejectedSupervisorChange $script:task.Settings AllowDemandStart $false
Assert-RejectedSupervisorChange $script:task.Actions[0] WorkingDirectory $env:TEMP
$script:task.Triggers[0].RandomDelay = 'PT0S'
if (-not (Test-InstallSupervisorRecoveryPolicy $script:task)) { throw 'Minute recovery trigger was not recognized.' }
Assert-InstallSupervisorTask $script:task $spec
$script:task.Triggers[0].Repetition.Interval='PT2M'
try { Assert-InstallSupervisorTask $script:task $spec; throw 'Foreign recovery trigger accepted' } catch { if ($_.Exception.Message -eq 'Foreign recovery trigger accepted') { throw } }
$script:task.Triggers[0].Repetition.Interval='PT1M'
Remove-InstallSupervisorTask (Join-Path $env:TEMP 'devspace task test')
if ($script:removed -ne 1) { throw 'Owned task was not removed' }
foreach ($field in @('Arguments','Execute')) {
    $saved = $script:task.Actions[0].$field
    $script:task.Actions[0].$field += ' foreign'
    $rejected = $false
    try { Remove-InstallSupervisorTask (Join-Path $env:TEMP 'devspace task test') } catch { $rejected = $true }
    if (-not $rejected -or $script:removed -ne 1) { throw 'Changed task was removed' }
    $script:task.Actions[0].$field = $saved
}
$script:task.Principal.UserId = 'S-1-5-18'
try { Assert-InstallSupervisorTask $script:task $spec; throw 'Foreign user accepted' } catch { if ($_.Exception.Message -eq 'Foreign user accepted') { throw } }
$script:task = $null
Remove-InstallSupervisorTask (Join-Path $env:TEMP 'devspace task test')
if ($script:removed -ne 1) { throw 'Absent task was removed' }
Write-Host 'Independent supervisor task: exact identity, cleanup, changed action/user rejection and absent task passed.'
# Exercise legacy supervisor recovery-policy migration without registering a real task.
$script:task = [pscustomobject]@{TaskName=$spec.name;TaskPath='\';Actions=@([pscustomobject]@{Execute=$spec.executable;Arguments=$spec.arguments});Principal=[pscustomobject]@{UserId=$spec.user;LogonType='Interactive';RunLevel='Limited'};Triggers=@();Settings=[pscustomobject]@{Enabled=$true;AllowDemandStart=$true;MultipleInstances='IgnoreNew';ExecutionTimeLimit='PT0S';RestartCount=0;RestartInterval=$null}}
$script:migrationXml=''
function Export-ScheduledTask {
    param($TaskName,$TaskPath)
    if ($script:migrationXml) { return $script:migrationXml }
    return '<Task version="1.3" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task"><RegistrationInfo><Description>original</Description></RegistrationInfo><Triggers /><Settings><ExecutionTimeLimit>PT0S</ExecutionTimeLimit><MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy></Settings><Actions><Exec><Command>fixture.exe</Command></Exec></Actions></Task>'
}
function Register-ScheduledTask { param($TaskName,$TaskPath,$Xml,[switch]$Force) $script:migrationXml=$Xml; $script:task.Settings.RestartCount=3; $script:task.Settings.RestartInterval='PT1M'; $script:task.Triggers=@([pscustomobject]@{Enabled=$true;DaysInterval=1;StartBoundary='2020-01-01T00:00:00';CimClass=[pscustomobject]@{CimClassName='MSFT_TaskDailyTrigger'};Repetition=[pscustomobject]@{Interval='PT1M';Duration='P1D';StopAtDurationEnd=$false}}); return $script:task }
$originalXml=Export-ScheduledTask
& {
    $root = Join-Path ([IO.Path]::GetTempPath()) ('watchdog-preview-' + [guid]::NewGuid().ToString('N'))
    $backup = Join-Path $root 'configuration-backups\original'
    [void][IO.Directory]::CreateDirectory($backup)
    $record = @{installDir=$root; backupPath=$backup; runName='DevSpaceWatchdogTray-' + [guid]::NewGuid().ToString('N').Substring(0,12)
        runValue='fixture'; previousRunValue=$null; installedFiles=@(); overwrittenFiles=@(); configBackups=@(); supervisorTask=$spec.name}
    try {
        $json = $record | ConvertTo-Json
        [IO.File]::WriteAllText((Join-Path $root 'watchdog-tray-install.json'), $json)
        [IO.File]::WriteAllText((Join-Path $backup 'manifest.json'), $json)
        foreach ($tool in 'uninstall-devspace-watchdog-tray.ps1','restore-old-watchdog.ps1') {
            try {
                & (Join-Path $PSScriptRoot $tool) -InstallDir $root -WhatIf
                throw "$tool preview accepted another installation's supervisor."
            } catch { if ($_.Exception.Message -ne 'Supervisor task record mismatch.') { throw } }
        }
        if ([IO.Directory]::Exists((Join-Path $root 'stack-management'))) { throw 'Preview acquired a lease.' }
    } finally {
        if ([IO.Path]::GetDirectoryName($root) -eq ([IO.Path]::GetTempPath()).TrimEnd('\') -and [IO.Path]::GetFileName($root) -match '^watchdog-preview-[0-9a-f]{32}$') {
            [IO.Directory]::Delete($root,$true)
        }
    }
}
& {
    $dir = Join-Path $env:TEMP 'devspace task test'
    $record = [pscustomobject]@{supervisorTask=$spec.name}
    $savedTask = $script:task
    $before = $script:removed
    try {
        $script:task | Add-Member -NotePropertyName State -NotePropertyValue 'Running' -Force
        $plan = Get-InstallSupervisorRemovalPlan $record $dir
        if ($plan.expectedXml -cne $originalXml) { throw 'Running supervisor definition not captured.' }
        $script:task.State = 'Ready'
        $script:migrationXml = $originalXml.Replace('>original<','>user edit<')
        try {
            Remove-InstallSupervisorTask $dir -ExpectedXml $plan.expectedXml
            throw 'Supervisor edited after preview was removed.'
        } catch { if ($_.Exception.Message -notlike 'Supervisor task definition changed*') { throw } }
        $script:migrationXml = ''
        $script:task = $null
        $absent = Get-InstallSupervisorRemovalPlan $record $dir
        Remove-InstallSupervisorTask $dir -ExpectedXml $absent.expectedXml
        $script:task = $savedTask
        try {
            Remove-InstallSupervisorTask $dir -ExpectedXml $absent.expectedXml
            throw 'Supervisor added after preview was removed.'
        } catch { if ($_.Exception.Message -notlike 'Supervisor task appeared*') { throw } }
        $script:task.Actions[0].Arguments += ' changed'
        try {
            [void](Get-InstallSupervisorRemovalPlan $record $dir)
            throw 'Changed action accepted for recovery.'
        } catch { if ($_.Exception.Message -notlike 'Supervisor scheduled task identity*') { throw } }
        if ($script:removed -ne $before) { throw 'Unexpected supervisor removal.' }
        function Get-ScheduledTask { throw 'Scheduler unavailable.' }
        try {
            [void](Get-InstallSupervisorRemovalPlan $record $dir)
            throw 'Scheduler error interpreted as absent.'
        } catch { if ($_.Exception.Message -ne 'Scheduler unavailable.') { throw } }
    } finally {
        $script:task = $savedTask
        $script:task.Actions[0].Arguments = $spec.arguments
        $script:migrationXml = ''
    }
}
Write-Host 'Supervisor recovery previews, failed query, edited and newly appeared tasks passed.'
$change=@{expectedXml=$originalXml;changed=$false}
$migrated=Ensure-InstallSupervisorRecoveryPolicy (Join-Path $env:TEMP 'devspace task test') $change
if (-not $migrated.changed -or -not (Test-InstallSupervisorRecoveryPolicy $migrated.task) -or $script:migrationXml -notmatch '<RestartOnFailure>' -or $script:migrationXml -notmatch '<CalendarTrigger>') { throw 'Legacy supervisor recovery policy migration failed.' }
Write-Host 'Supervisor recovery policy migration to minute trigger passed.'
$managedXml=$script:migrationXml
$script:migrationXml=$managedXml.Replace('>original<','>edited<')
$beforeRemoval=$script:removed
try {
    Remove-InstallSupervisorTask (Join-Path $env:TEMP 'devspace task test') -ExpectedXml @($change.expectedXml,$change.previousXml)
    throw 'Edited task accepted for removal.'
} catch { if ($_.Exception.Message -notlike 'Supervisor task definition changed*') { throw } }
if ($script:removed -ne $beforeRemoval) { throw 'Cleanup removed the edited task.' }
$script:migrationXml=$managedXml
Restore-InstallSupervisorTaskXml $spec.name $originalXml $change
if ($script:migrationXml -cne $originalXml) { throw 'Recovery policy rollback lost the original task.' }
# Exercise actual installer registration and record rollback branches without scheduling anything.
$tokens=$null; $errors=$null
$ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'install-devspace-watchdog-tray.ps1'),[ref]$tokens,[ref]$errors)
if ($errors.Count) { throw $errors[0] }
& {
    $backupLoop = $ast.Find({param($n) $n -is [Management.Automation.Language.ForEachStatementAst] -and $n.Body.Extent.Text.Contains('$legacyTaskBackups +=')}, $true)
    $legacyName = 'fixture-task'
    $legacySnapshots = @(@{name=$legacyName; path='\'; xml=(Export-ScheduledTask); enabled=$true; running=$false})
    $legacyTaskBackups = @()
    $backupPath = Join-Path ([IO.Path]::GetTempPath()) ('watchdog-xml-' + [guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($backupPath)
    try {
        . ([scriptblock]::Create($backupLoop.Extent.Text))
        $saved = Join-Path $backupPath $taskXmlName
        $parsed = [xml]::new()
        $parsed.Load($saved)
        if ($parsed.OuterXml -cne ([xml]$legacySnapshots[0].xml).OuterXml -or (Get-WatchdogFileSha256 $saved) -ne $taskXmlSha256) {
            throw 'Saved legacy task XML differs from its export or recorded hash.'
        }
    } finally {
        [IO.File]::Delete((Join-Path $backupPath ($legacyName + '.xml')))
        [IO.Directory]::Delete($backupPath, $false)
    }
}
$create=$ast.Find({param($n) $n -is [Management.Automation.Language.IfStatementAst] -and $n.Clauses[0].Item1.Extent.Text -eq '-not $supervisorTask'},$true)
$supervisorSpec=$spec; $supervisorTask=$null; $supervisorTaskCreated=$false; $script:registrations=0; $script:failRegistration=$false
$supervisorChange=@{expectedXml=$null;changed=$false}
function New-ScheduledTaskAction { param($Execute,$Argument) if ($Execute -ne $spec.executable -or $Argument -cne $spec.arguments) { throw 'Wrong action' }; return @{} }
function New-ScheduledTaskPrincipal { param($UserId,$LogonType,$RunLevel) if ($UserId -ne $spec.user -or $LogonType -ne 'Interactive' -or $RunLevel -ne 'Limited') { throw 'Wrong principal' }; return @{} }
function New-ScheduledTaskSettingsSet { param($ExecutionTimeLimit,$MultipleInstances,[switch]$AllowStartIfOnBatteries,[switch]$DontStopIfGoingOnBatteries,$RestartCount,$RestartInterval) if ($ExecutionTimeLimit -ne [TimeSpan]::Zero -or $MultipleInstances -ne 'IgnoreNew' -or -not $AllowStartIfOnBatteries -or -not $DontStopIfGoingOnBatteries -or $RestartCount -ne 3 -or $RestartInterval -ne (New-TimeSpan -Minutes 1)) { throw 'Wrong settings' }; return @{} }
function Register-ScheduledTask { param($TaskName,$TaskPath,$Action,$Principal,$Settings) if ($script:failRegistration) { throw 'Injected registration failure' }; $script:registrations++ }
Invoke-Expression $create.Extent.Text
if (-not $supervisorTaskCreated -or $script:registrations -ne 1) { throw 'Creation not tracked for rollback' }
$supervisorTask=@{existing=$true}; $supervisorTaskCreated=$false
Invoke-Expression $create.Extent.Text
if ($supervisorTaskCreated -or $script:registrations -ne 1) { throw 'Existing task overwritten' }
$supervisorTask=$null; $script:failRegistration=$true
try { Invoke-Expression $create.Extent.Text; throw 'Failure ignored' } catch { if ($_.Exception.Message -eq 'Failure ignored') { throw } }
if ($supervisorTaskCreated) { throw 'Failed registration marked owned' }
& {
    foreach ($name in @('Copy-InstallerFileWithRetry','Get-InstallerTargetHash','Set-InstallerFile','Undo-InstallerFileChanges')) {
        $fn=$ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name},$true)
        Invoke-Expression $fn.Extent.Text
    }
    $backupPath=Join-Path ([IO.Path]::GetTempPath()) ('watchdog-receipt-'+[guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($backupPath)
    $recordPath=Join-Path $backupPath 'watchdog-tray-install.json'
    $savedRecord=Join-Path $backupPath 'previous-install-record.json'
    [IO.File]::WriteAllText((Join-Path $backupPath 'manifest.json'),'{"candidate":true}')
    $steps=@($ast.EndBlock.Statements | Where-Object { $_ -is [Management.Automation.Language.TryStatementAst] })[0].Body.Statements
    $start=$steps.Extent.Text.IndexOf('$recordSource = Join-Path $backupPath ''manifest.json''')
    $end=$steps.Extent.Text.IndexOf('$supervisorStartedAt = [DateTimeOffset]::UtcNow')
    if ($start -lt 0 -or $end -le $start) { throw 'Missing receipt publication' }
    try {
        foreach ($existing in @($false,$true)) {
            $fileChanges=@()
            if ($existing) {
                [IO.File]::WriteAllText($recordPath,'{"previous":true}')
                [IO.File]::Copy($recordPath,$savedRecord)
            }
            $recordBaseline=Get-InstallerTargetHash $savedRecord
            foreach ($step in $steps[$start..($end-1)]) { Invoke-Expression $step.Extent.Text }
            if ($fileChanges.Count -ne 1 -or [IO.File]::ReadAllText($recordPath) -ne '{"candidate":true}') { throw 'Receipt publication was not tracked' }
            Undo-InstallerFileChanges $fileChanges $backupPath
            if ((Get-InstallerTargetHash $recordPath) -ne $recordBaseline) { throw 'Previous receipt state not restored' }
        }
    } finally {
        $resolved=[IO.Path]::GetFullPath($backupPath)
        if ((Split-Path $resolved -Parent) -eq ([IO.Path]::GetTempPath()).TrimEnd('\') -and (Split-Path $resolved -Leaf) -match '^watchdog-receipt-[0-9a-f]{32}$') {
            for ($attempt=1; [IO.Directory]::Exists($resolved); $attempt++) {
                try { [IO.Directory]::Delete($resolved,$true) }
                catch [IO.IOException] { if ($attempt -ge 10) { throw }; Start-Sleep -Milliseconds 150 }
            }
        }
    }
}
Write-Host 'Installer task creation/reuse/failure and installation-record rollback passed.'
# Exercise the real Watch dispatch: clear manual pause and start only the verified task.
$dispatchAst=[Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'devspace-watchdog-bootstrap.ps1'),[ref]$tokens,[ref]$errors)
$dispatch=$dispatchAst.Find({param($n) $n -is [Management.Automation.Language.IfStatementAst] -and $n.Clauses[0].Item1.Extent.Text -eq "$('$Mode') -eq 'Watch' -and -not $('$ScheduledSupervisor')"},$true)
$stateDir=[IO.Path]::GetFullPath((Join-Path $env:TEMP ('devspace-dispatch-test-'+[guid]::NewGuid().ToString('N'))))
[void][IO.Directory]::CreateDirectory($stateDir)
$spec=Get-InstallSupervisorTaskSpec $stateDir
$script:task=[pscustomobject]@{TaskName=$spec.name;TaskPath='\';Actions=@([pscustomobject]@{Execute=$spec.executable;Arguments=$spec.arguments});Principal=[pscustomobject]@{UserId=$spec.user;LogonType='Interactive';RunLevel='Limited'};Triggers=@();Settings=[pscustomobject]@{Enabled=$true;AllowDemandStart=$true;MultipleInstances='IgnoreNew';ExecutionTimeLimit='PT0S'}}
$script:starts=0
function Start-ScheduledTask {
    param($TaskName,$TaskPath)
    if ($TaskName -ne $spec.name -or $TaskPath -ne '\') { throw 'Wrong task started' }
    $script:starts++
    # Simulate task acceptance separately from the real readiness tests in the runtime suite.
    function script:Wait-WatchdogRolesReady {
        param($StateDir,$ConfigPath,$DashboardPort,$TimeoutSeconds)
        if ($ConfigPath -cne (Join-Path $StateDir 'devspace-watchdog.config.json') -or $DashboardPort -ne 18777 -or $TimeoutSeconds -ne 120) { throw 'Wrong readiness target' }
        $script:waits++
        return $script:ready
    }
}
$configPath=Join-Path $stateDir 'devspace-watchdog.config.json'
$config=[pscustomobject]@{controlCenter=[pscustomobject]@{dashboardPort=18777}}
$script:waits=0
$script:ready=$true
$Mode='Watch'; $ScheduledSupervisor=$false
try {
    [IO.File]::WriteAllText((Join-Path $stateDir 'watchdog-tray-install.json'), (@{installDir=$stateDir;supervisorTask=$spec.name} | ConvertTo-Json))
    [IO.File]::WriteAllText((Join-Path $stateDir 'watchdog-manual-stop.flag'),'pause')
    $script:task.Settings.AllowDemandStart=$false
    try {
        Invoke-Expression ($dispatch.Extent.Text.Replace('$PSScriptRoot', ("'" + $PSScriptRoot.Replace("'", "''") + "'")))
        throw 'Watch accepted a task that cannot start on demand'
    } catch { if ($_.Exception.Message -notlike 'Supervisor scheduled task identity/settings changed*') { throw } }
    if ($script:starts -or -not [IO.File]::Exists((Join-Path $stateDir 'watchdog-manual-stop.flag'))) { throw 'Rejected resume changed pause state' }
    $script:task.Settings.AllowDemandStart=$true
    $config.controlCenter.dashboardPort=0
    try {
        Invoke-Expression ($dispatch.Extent.Text.Replace('$PSScriptRoot', ("'" + $PSScriptRoot.Replace("'", "''") + "'")))
        throw 'Watch accepted invalid dashboard settings'
    } catch { if ($_.Exception.Message -notlike 'Dashboard Port must be*') { throw } }
    if ($script:starts -or -not [IO.File]::Exists((Join-Path $stateDir 'watchdog-manual-stop.flag'))) { throw 'Invalid settings changed pause state' }
    $config.controlCenter.dashboardPort=18777
    Invoke-Expression ($dispatch.Extent.Text.Replace('$PSScriptRoot', ("'" + $PSScriptRoot.Replace("'", "''") + "'")))
    if ($script:starts -ne 1 -or [IO.File]::Exists((Join-Path $stateDir 'watchdog-manual-stop.flag'))) { throw 'Watch did not resume independent task' }
    $ScheduledSupervisor=$true
    Invoke-Expression ($dispatch.Extent.Text.Replace('$PSScriptRoot', ("'" + $PSScriptRoot.Replace("'", "''") + "'")))
    if ($script:starts -ne 1) { throw 'Scheduled Watch recursively dispatched itself' }
    $ScheduledSupervisor=$false
    $script:ready=$false
    try {
        Invoke-Expression ($dispatch.Extent.Text.Replace('$PSScriptRoot', ("'" + $PSScriptRoot.Replace("'", "''") + "'")))
        throw 'Watch reported success after dispatch without ready services'
    } catch { if ($_.Exception.Message -notlike 'Supervisor task accepted*') { throw } }
    if ($script:starts -ne 2 -or $script:waits -ne 2) { throw 'Unexpected readiness checks or retries' }
} finally {
    [IO.File]::Delete((Join-Path $stateDir 'watchdog-tray-install.json'))
    [IO.File]::Delete((Join-Path $stateDir 'watchdog-manual-stop.flag'))
    [IO.Directory]::Delete($stateDir,$false)
}
Write-Host 'Watch dispatch, manual resume and recursion guard passed.'

# Run/RepairHost launches must not inherit an interactive caller's kill-on-close job.
& {
    $bootstrapAst=[Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'devspace-watchdog-bootstrap.ps1'),[ref]$null,[ref]$null)
    $fn=$bootstrapAst.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Start-HiddenWatchdogProcess'},$true)
    Invoke-Expression $fn.Extent.Text
    $powershell=Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $hostScript=Join-Path $PSScriptRoot 'devspace-watchdog-tray.ps1'
    $trayScript=Join-Path $PSScriptRoot 'devspace-watchdog-tray-ui.ps1'
    $hostHeartbeatPath='host-heartbeat'; $trayHeartbeatPath='tray-heartbeat'
    $ScheduledSupervisor=$false; $script:launches=@(); $script:nativeStarts=0
    function Start-ScheduledWatchdogRole { param($ScriptPath,$ChildMode,$HeartbeatPath,$ExpectedSessionId=-1) $script:launches+=@{path=$ScriptPath;mode=$ChildMode;heartbeat=$HeartbeatPath} }
    function Start-HiddenNativeProcess { $script:nativeStarts++; return 0 }
    Start-HiddenWatchdogProcess $hostScript 'Host'
    Start-HiddenWatchdogProcess $trayScript 'Run'
    if ($script:launches.Count -ne 2 -or $script:nativeStarts -ne 0 -or $script:launches[0].heartbeat -ne $hostHeartbeatPath -or $script:launches[1].heartbeat -ne $trayHeartbeatPath) { throw 'Long-lived roles still inherit the caller job.' }
    Start-HiddenWatchdogProcess $hostScript 'StopHost'
    $ScheduledSupervisor=$true
    Start-HiddenWatchdogProcess $hostScript 'Host'
    if ($script:launches.Count -ne 2 -or $script:nativeStarts -ne 2) { throw 'Stop helper or independent supervisor launch regressed.' }
}

& {
    foreach ($name in @('Convert-NativeArgument','Start-ScheduledWatchdogRole')) {
        $fn=$dispatchAst.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name},$true)
        Invoke-Expression ($fn.Extent.Text.Replace('$PSScriptRoot', ("'" + $PSScriptRoot.Replace("'", "''") + "'")))
    }
    $RuntimeDirectory=Join-Path $env:TEMP 'role launch fixture'
    $ConfigPath=Join-Path $RuntimeDirectory 'config.json'
    $powershell=Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $script:roleTask=$null; $script:deletes=0; $script:failure=''; $script:probeSession=-2
    function New-ScheduledTaskAction { param($Execute,$Argument) return [pscustomobject]@{Execute=$Execute;Arguments=$Argument} }
    function New-ScheduledTaskPrincipal { param($UserId,$LogonType,$RunLevel) return [pscustomobject]@{UserId=$UserId;LogonType=$LogonType;RunLevel=$RunLevel} }
    function New-ScheduledTaskSettingsSet { param($ExecutionTimeLimit,$MultipleInstances,[switch]$AllowStartIfOnBatteries,[switch]$DontStopIfGoingOnBatteries) return [pscustomobject]@{Enabled=$true;AllowDemandStart=$true;ExecutionTimeLimit='PT0S';MultipleInstances=$MultipleInstances;RestartCount=0;RestartInterval=''} }
    function Register-ScheduledTask {
        param($TaskName,$TaskPath,$Action,$Principal,$Settings,[switch]$Force)
        if ($Force) { throw 'A launch must never overwrite an existing task.' }
        if ($script:failure -eq 'register') { throw 'fixture registration failed' }
        $script:roleTask=[pscustomobject]@{TaskName=$TaskName;TaskPath=$TaskPath;Actions=@($Action);Principal=$Principal;Settings=$Settings;Triggers=@()}
    }
    function Get-ScheduledTask { return $script:roleTask }
    function Start-ScheduledTask {
        if ($script:failure -eq 'start') { throw 'fixture start failed' }
        if ($script:failure -eq 'changed') { $script:roleTask.Actions[0].Arguments+=' foreign' }
    }
    function Unregister-ScheduledTask { param($TaskName,$TaskPath,$Confirm) if ($TaskName -ne $script:roleTask.TaskName -or $TaskPath -ne '\') { throw 'Wrong task cleanup' }; $script:deletes++ }
    function Start-Sleep {}
    function Test-RoleHeartbeatFresh { param($Path,$ExpectedSessionId) $script:probeSession=$ExpectedSessionId; return $true }
    function Read-RoleHeartbeat { return [pscustomobject]@{pid=123;timestamp=[DateTimeOffset]::UtcNow} }
    function Write-WatchdogCaptureEvent {}
    Start-ScheduledWatchdogRole (Join-Path $RuntimeDirectory 'tray.ps1') 'Run' 'heartbeat' 7
    if ($script:deletes -ne 1 -or $script:probeSession -ne 7 -or $script:roleTask.Actions[0].Execute -notmatch 'conhost.exe$' -or $script:roleTask.Actions[0].Arguments -notmatch '^--headless ' -or $script:roleTask.Actions[0].Arguments -notmatch '"-STA"') { throw 'Independent role action, session or cleanup failed.' }
    foreach ($failure in @('register','start','changed')) {
        $script:failure=$failure; $before=$script:deletes; $rejected=$false
        try { Start-ScheduledWatchdogRole 'host.ps1' 'Host' 'heartbeat' } catch { $rejected=$true }
        $expected=if ($failure -eq 'start') {1} else {0}
        if (-not $rejected -or $script:deletes -ne ($before+$expected)) { throw "Unsafe launch failure cleanup: $failure" }
    }
}
Write-Host 'Role launch: independent caller handoff, supervisor/stop-helper bypass, exact task cleanup and failure rejection passed.'
