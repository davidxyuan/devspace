# Installer-only helpers. Keep runtime state and secrets out of public inventory.
Import-Module (Join-Path $PSHOME 'Modules\Microsoft.PowerShell.Security\Microsoft.PowerShell.Security.psd1') -ErrorAction Stop
. (Join-Path $PSScriptRoot 'watchdog-control-core.ps1')

function Get-InstallTrayAutostart([string]$RunPath, [string]$Name) {
    $key = $null
    try {
        try { $key = Get-Item -LiteralPath $RunPath -ErrorAction Stop }
        catch [System.Management.Automation.ItemNotFoundException] { }
        if (-not $key) { return $null }
        $value = $key.GetValue($Name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        if ($null -ne $value -and ($value -isnot [string] -or $key.GetValueKind($Name) -ne 'String')) {
            throw 'Tray autostart type changed; refusing to overwrite it.'
        }
        return $value
    } finally { if ($key) { $key.Dispose() } }
}

function Assert-InstallLoginRecord($Record, $Spec) {
    $version = $Record.schemaVersion
    if ($null -ne $version -and (($version -isnot [int] -and $version -isnot [long]) -or $version -notin 1,2)) {
        throw 'Unsupported Tray autostart record version.'
    }
    if ($version -ne 2) {
        if ($Record.runValue -isnot [string] -or [string]::IsNullOrWhiteSpace($Record.runValue) -or
            ($null -ne $Record.previousRunValue -and $Record.previousRunValue -isnot [string])) {
            throw 'Invalid Tray autostart record for this installation.'
        }
        return
    }
    # Only v2 records explicit absence. Missing fields do not establish absence.
    if (!$Spec) { $Spec = Get-InstallSupervisorTaskSpec $Record.installDir }
    if (-not [object]::Equals($Record.supervisorTask, $Spec.name) -or
        -not [object]::Equals($Record.runName, $Spec.name.Replace('Supervisor','Tray')) -or
        -not $Record.PSObject.Properties['runValue'] -or $null -ne $Record.runValue -or
        -not $Record.PSObject.Properties['previousRunValue'] -or $null -ne $Record.previousRunValue) {
        throw 'Invalid Tray autostart record for this installation.'
    }
}

function Assert-InstallTrayAutostart($Record, [string]$RunPath, [switch]$PassThru) {
    # Unversioned recovery records can predate both command fields.
    if ($null -ne $Record.schemaVersion) { Assert-InstallLoginRecord $Record }
    $value = Get-InstallTrayAutostart $RunPath $Record.runName
    if ($null -eq $value -and $null -eq $Record.previousRunValue) { return }
    if ($null -eq $value -or -not [object]::Equals($value, $Record.runValue)) { throw 'Tray autostart changed after installation; refusing to overwrite it.' }
    if ($PassThru) { return $value }
}

# Read-only compatibility check for the exact transition in 58d5439.
# Never use this when changing, removing or restoring a login entry.
function Test-InstallHistoricalLogin($Record, [string]$InstallDir, [string]$SourceDir, $Current) {
    if (-not $SourceDir -or $InstallDir -notmatch '^[a-z]:\\' -or
        -not [object]::Equals($Record.installDir,$InstallDir) -or
        ($Record.schemaVersion -isnot [int] -and $Record.schemaVersion -isnot [long]) -or $Record.schemaVersion -ne 1 -or
        -not [object]::Equals($Record.previousRunValue,$Record.runValue) -or $Record.backupPath -isnot [string]) { return $false }
    $launcher = 'run-devspace-watchdog-tray-hidden.vbs'
    $target = Join-Path $InstallDir $launcher
    $old = '"' + (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') + '" -NoLogo -NoProfile -NonInteractive -WindowStyle Hidden -File "' + (Join-Path $InstallDir 'devspace-watchdog-bootstrap.ps1') + '" -Mode Watch -ConfigPath "' + (Join-Path $InstallDir 'devspace-watchdog.config.json') + '"'
    $new = '"' + (Join-Path $env:SystemRoot 'System32\wscript.exe') + '" //B //NoLogo "' + $target + '"'
    if (-not [object]::Equals($Record.runValue,$old) -or -not [object]::Equals($Current,$new)) { return $false }
    $parent = Join-Path $InstallDir 'configuration-backups'
    $leaf = [IO.Path]::GetFileName($Record.backupPath)
    if ($leaf -cnotmatch '^tray-install-[0-9]{8}-[0-9]{6}-[a-f0-9]{8}\z' -or
        -not [object]::Equals($Record.backupPath,(Join-Path $parent $leaf))) { return $false }
    try {
        foreach ($dir in @($InstallDir,$parent,$Record.backupPath)) {
            if (-not [IO.Directory]::Exists($dir) -or ([IO.File]::GetAttributes($dir) -band [IO.FileAttributes]::ReparsePoint)) { return $false }
        }
        $original = Join-Path $Record.backupPath 'manifest.json'
        $source = Join-Path $SourceDir $launcher
        foreach ($file in @($original,$target,$source)) {
            if (-not (Test-InstallTransactionFile $file)) { return $false }
        }
        $saved = Read-WatchdogJson $original
        foreach ($field in @('schemaVersion','installDir','backupPath','runName','runValue','previousRunValue')) {
            if (-not [object]::Equals($saved.$field,$Record.$field)) { return $false }
        }
        $entries = @($Record.installedFiles | Where-Object { $_.name -eq $launcher })
        $digest = Get-WatchdogFileSha256 $target
        # The pinned Git blob with LF or CRLF. Never update this launcher in this mode.
        $pinned = @('A4308DA946A4A6F6667A6DE1891387162684B450080E9A5ADAD765E88CB22C64',
                    '02CD05D3F1405F4B38908ACDE3A87711BC15A19927F9B31FC13ADFFE40E438AF')
        return ($entries.Count -eq 1 -and [object]::Equals($entries[0].name,$launcher) -and
            $entries[0].sha256 -is [string] -and [string]::Equals($entries[0].sha256,$digest,[StringComparison]::OrdinalIgnoreCase) -and
            $digest -in $pinned -and (Get-WatchdogFileSha256 $source) -ceq $digest)
    } catch { return $false }
}

function Get-InstallUpdateAutostart($Record, [string]$InstallDir, [string]$RunPath, $Expected, [string]$SourceDir) {
    $spec = Get-InstallSupervisorTaskSpec $InstallDir
    $name = 'DevSpaceWatchdogTray-' + $spec.name.Substring('DevSpaceWatchdogSupervisor-'.Length)
    Assert-InstallLoginRecord $Record $spec
    if (-not [object]::Equals($name, $Record.runName)) {
        throw 'Invalid Tray autostart record for this installation.'
    }
    # Recovery deliberately leaves a missing entry alone if it has no predecessor.
    # Still reject a removal or reappearance between planning and downtime.
    $current = Get-InstallTrayAutostart $RunPath $Record.runName
    if (-not [object]::Equals($current,$Record.runValue) -and
        -not ($null -eq $current -and $null -eq $Record.previousRunValue) -and
        -not (Test-InstallHistoricalLogin $Record $InstallDir $SourceDir $current)) {
        throw 'Tray autostart changed after installation; refusing to overwrite it.'
    }
    if ($PSBoundParameters.ContainsKey('Expected') -and -not [object]::Equals($current, $Expected)) {
        throw 'Tray autostart changed during backup. The current entry was preserved.'
    }
    return $current
}

function Set-InstallTrayAutostart([string]$RunPath, [string]$Name, $Expected, $Value) {
    $current = Get-InstallTrayAutostart $RunPath $Name
    if ($null -eq $current -and $null -eq $Value) { return $false }
    if (-not [object]::Equals($current, $Expected)) { throw 'Tray autostart changed; leaving the current entry intact.' }
    if ([object]::Equals($current, $Value)) { return $false }
    if ($null -eq $Value) { Remove-ItemProperty -LiteralPath $RunPath -Name $Name -ErrorAction Stop }
    else { Set-ItemProperty -LiteralPath $RunPath -Name $Name -Value $Value -ErrorAction Stop }
    return $true
}

function Get-InstallSupervisorTaskSpec([string]$InstallDir) {
    $root = [IO.Path]::GetFullPath($InstallDir)
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $hash = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($root.ToLowerInvariant()))).Replace('-', '').Substring(0,12).ToLowerInvariant() }
    finally { $sha.Dispose() }
    $workerExecutable = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $workerArguments = '-NoLogo -NoProfile -NonInteractive -WindowStyle Hidden -File "' + (Join-Path $root 'devspace-watchdog-bootstrap.ps1') + '" -Mode Watch -ScheduledSupervisor -ConfigPath "' + (Join-Path $root 'devspace-watchdog.config.json') + '"'
    $bridgeExecutable = Join-Path $env:WINDIR 'System32\wscript.exe'
    $bridgeArguments = '//B //NoLogo "' + (Join-Path $root 'run-devspace-watchdog-tray-hidden.vbs') + '" -supervisor'
    return [pscustomobject]@{
        name = "DevSpaceWatchdogSupervisor-$hash"
        executable = Join-Path $env:WINDIR 'System32\conhost.exe'
        arguments = '--headless "' + $workerExecutable + '" ' + $workerArguments
        workerExecutable = $workerExecutable
        workerArguments = $workerArguments
        legacyExecutable = $workerExecutable
        legacyArguments = $workerArguments
        bridgeExecutable = $bridgeExecutable
        bridgeArguments = $bridgeArguments
        user = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    }
}

function Test-InstallSupervisorMinuteTrigger($Task) {
    $triggers = @($Task.Triggers | Where-Object { $null -ne $_ })
    if ($triggers.Count -ne 1) { return $false }
    $trigger = $triggers[0]
    # A one-minute repetition alone does not mean the trigger is active.
    try {
        $start = [Xml.XmlConvert]::ToDateTime([string]$trigger.StartBoundary, [Xml.XmlDateTimeSerializationMode]::Local)
    } catch { return $false }
    return [string]$trigger.CimClass.CimClassName -eq 'MSFT_TaskDailyTrigger' -and
        [bool]$trigger.Enabled -and [int]$trigger.DaysInterval -eq 1 -and
        $start.TimeOfDay -eq [TimeSpan]::Zero -and $start -le [DateTime]::Today -and
        [string]::IsNullOrEmpty($trigger.EndBoundary) -and [string]$trigger.RandomDelay -cin @('', 'PT0S') -and
        [string]$trigger.Repetition.Interval -eq 'PT1M' -and [string]$trigger.Repetition.Duration -eq 'P1D' -and
        -not [bool]$trigger.Repetition.StopAtDurationEnd
}

function Test-InstallSupervisorRecoveryPolicy($Task) {
    if (-not $Task) { return $false }
    return [int]$Task.Settings.RestartCount -eq 3 -and [string]$Task.Settings.RestartInterval -eq 'PT1M' -and
        (Test-InstallSupervisorMinuteTrigger $Task)
}

function Test-InstallSupervisorKnownRecoveryPolicy($Task) {
    if (-not $Task) { return $false }
    if (Test-InstallSupervisorRecoveryPolicy $Task) { return $true }
    $triggers = @($Task.Triggers | Where-Object { $null -ne $_ })
    if ($triggers.Count -ne 0) { return $false }
    $restartCount = [int]$Task.Settings.RestartCount
    $restartInterval = [string]$Task.Settings.RestartInterval
    return ($restartCount -eq 0 -and [string]::IsNullOrWhiteSpace($restartInterval)) -or
        ($restartCount -eq 3 -and $restartInterval -eq 'PT1M')
}

function Test-InstallSupervisorTaskAction($Task, $Spec, [switch]$AllowLegacyAction) {
    $actions = @($Task.Actions)
    if ($actions.Count -ne 1) { return $false }
    $action = $actions[0]
    if (-not [string]::IsNullOrEmpty($action.WorkingDirectory)) { return $false }
    if ([string]$action.Execute -eq [string]$Spec.executable -and [string]$action.Arguments -ceq [string]$Spec.arguments) { return $true }
    if ($AllowLegacyAction) {
        if ([string]$action.Execute -eq [string]$Spec.legacyExecutable -and [string]$action.Arguments -ceq [string]$Spec.legacyArguments) { return $true }
        if ([string]$action.Execute -eq [string]$Spec.bridgeExecutable -and [string]$action.Arguments -ceq [string]$Spec.bridgeArguments) { return $true }
    }
    return $false
}

function Assert-InstallSupervisorTask($Task, $Spec, [switch]$AllowLegacyAction) {
    $taskUser = [string]$Task.Principal.UserId
    if ($taskUser -and $taskUser -notmatch '^S-1-') {
        try { $taskUser = ([Security.Principal.NTAccount]::new($taskUser)).Translate([Security.Principal.SecurityIdentifier]).Value }
        catch { throw 'Cannot resolve supervisor task account identity.' }
    }
    if (-not $Task -or $Task.TaskPath -ne '\' -or $Task.TaskName -ne $Spec.name -or
        -not (Test-InstallSupervisorTaskAction $Task $Spec -AllowLegacyAction:$AllowLegacyAction) -or $taskUser -ne $Spec.user -or
        [string]$Task.Principal.LogonType -ne 'Interactive' -or [string]$Task.Principal.RunLevel -ne 'Limited' -or
        -not $Task.Settings.Enabled -or -not $Task.Settings.AllowDemandStart -or
        [string]$Task.Settings.MultipleInstances -ne 'IgnoreNew' -or
        [string]$Task.Settings.ExecutionTimeLimit -ne 'PT0S' -or -not (Test-InstallSupervisorKnownRecoveryPolicy $Task)) {
        throw 'Supervisor scheduled task identity/settings changed; refusing to use or remove it.'
    }
}

function Start-InstallSupervisorTask($Spec, [switch]$Restored) {
    $task = Get-ScheduledTask -TaskName $Spec.name -TaskPath '\' -ErrorAction Stop
    Assert-InstallSupervisorTask $task $Spec -AllowLegacyAction:$Restored
    if ($task.Actions[0].Execute -eq $Spec.bridgeExecutable) {
        throw 'Restored supervisor uses the legacy script launcher. No start was requested.'
    }
    if ([string]$task.State -eq 'Running') { return }
    if ([string]$task.State -ne 'Ready') { throw 'Supervisor task is not ready to start.' }
    Start-ScheduledTask -TaskName $Spec.name -TaskPath '\' -ErrorAction Stop
}

function Get-InstallSupervisorTaskXml([string]$Name, [string[]]$ExpectedXml) {
    $current = Export-ScheduledTask -TaskName $Name -TaskPath '\' -ErrorAction Stop
    if ([string]::IsNullOrWhiteSpace($current)) { throw "Supervisor task definition is empty: $Name" }
    if (-not $PSBoundParameters.ContainsKey('ExpectedXml') -or $ExpectedXml -ccontains $current) { return $current }
    # Windows can reorder settings and materialize defaults when it registers a definition.
    $scheduler = New-Object -ComObject Schedule.Service
    $scheduler.Connect()
    $definition = $scheduler.NewTask(0)
    $definition.XmlText = $current
    $normalized = $definition.XmlText
    foreach ($expected in $ExpectedXml) {
        if ([string]::IsNullOrWhiteSpace($expected)) { continue }
        $definition.XmlText = $expected
        if ($definition.XmlText -ceq $normalized) { return $current }
    }
    throw "Supervisor task definition changed; preserving the current task: $Name"
}

function Set-InstallSupervisorTaskXml([string]$Name, [string]$FromXml, [string]$ToXml, [hashtable]$Change) {
    [void](Get-InstallSupervisorTaskXml $Name $FromXml)
    # Keep both possible outcomes if registration or the following readiness check fails.
    $Change.previousXml = $FromXml
    $Change.expectedXml = $ToXml
    $Change.changed = $true
    Register-ScheduledTask -TaskName $Name -TaskPath '\' -Xml $ToXml -Force -ErrorAction Stop | Out-Null
    $Change.expectedXml = Get-InstallSupervisorTaskXml $Name $ToXml
}

function Restore-InstallSupervisorTaskXml([string]$Name, [string]$OriginalXml, [hashtable]$Change) {
    $current = Get-InstallSupervisorTaskXml $Name @($OriginalXml,$Change.previousXml,$Change.expectedXml)
    if ($current -cne $OriginalXml) {
        Register-ScheduledTask -TaskName $Name -TaskPath '\' -Xml $OriginalXml -Force -ErrorAction Stop | Out-Null
        [void](Get-InstallSupervisorTaskXml $Name $OriginalXml)
    }
}

function Convert-InstallSupervisorTaskAction([string]$InstallDir, [hashtable]$Change = @{}) {
    $spec = Get-InstallSupervisorTaskSpec $InstallDir
    $task = Get-ScheduledTask -TaskName $spec.name -TaskPath '\' -ErrorAction Stop
    Assert-InstallSupervisorTask $task $spec -AllowLegacyAction
    $xmlText = if ($Change.expectedXml) { Get-InstallSupervisorTaskXml $spec.name $Change.expectedXml } else { Get-InstallSupervisorTaskXml $spec.name }
    if (Test-InstallSupervisorTaskAction $task $spec) { return [pscustomobject]@{ task=$task; changed=$false } }
    if ([string]$task.State -in @('Running','Queued')) { throw 'Supervisor task must be stopped before migrating its hidden launcher action.' }
    [xml]$xml = $xmlText
    $namespace = New-Object System.Xml.XmlNamespaceManager($xml.NameTable)
    $namespace.AddNamespace('t', 'http://schemas.microsoft.com/windows/2004/02/mit/task')
    $exec = $xml.SelectSingleNode('//t:Actions/t:Exec', $namespace)
    if (-not $exec) { throw 'Supervisor task action XML is missing.' }
    $exec.Command = [string]$spec.executable
    $exec.Arguments = [string]$spec.arguments
    Set-InstallSupervisorTaskXml $spec.name $xmlText $xml.OuterXml $Change
    $updated = Get-ScheduledTask -TaskName $spec.name -TaskPath '\' -ErrorAction Stop
    Assert-InstallSupervisorTask $updated $spec
    return [pscustomobject]@{ task=$updated; changed=$true }
}

function Ensure-InstallSupervisorRecoveryPolicy([string]$InstallDir, [hashtable]$Change = @{}) {
    $spec = Get-InstallSupervisorTaskSpec $InstallDir
    $task = Get-ScheduledTask -TaskName $spec.name -TaskPath '\' -ErrorAction Stop
    Assert-InstallSupervisorTask $task $spec
    $fromXml = if ($Change.expectedXml) { Get-InstallSupervisorTaskXml $spec.name $Change.expectedXml } else { Get-InstallSupervisorTaskXml $spec.name }
    if (Test-InstallSupervisorRecoveryPolicy $task) { return [pscustomobject]@{ task=$task; changed=$false } }
    $xml = $fromXml
    if (-not $xml.Contains('<Triggers />')) { throw 'Supervisor task has an unexpected trigger representation.' }
    if (-not $xml.Contains('<RestartOnFailure>')) {
        $marker = '<MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>'
        if (-not $xml.Contains($marker)) { throw 'Supervisor task settings XML is missing the multiple-instance policy.' }
        $restartXml = $marker + "`r`n    <RestartOnFailure>`r`n      <Count>3</Count>`r`n      <Interval>PT1M</Interval>`r`n    </RestartOnFailure>"
        $xml = $xml.Replace($marker, $restartXml)
    }
    $start = [DateTime]::Today.ToString('s', [Globalization.CultureInfo]::InvariantCulture)
    $triggerXml = '<Triggers><CalendarTrigger><Repetition><Interval>PT1M</Interval><Duration>P1D</Duration><StopAtDurationEnd>false</StopAtDurationEnd></Repetition><StartBoundary>' + $start + '</StartBoundary><Enabled>true</Enabled><ScheduleByDay><DaysInterval>1</DaysInterval></ScheduleByDay></CalendarTrigger></Triggers>'
    $xml = $xml.Replace('<Triggers />', $triggerXml)
    Set-InstallSupervisorTaskXml $spec.name $fromXml $xml $Change
    $updated = Get-ScheduledTask -TaskName $spec.name -TaskPath '\' -ErrorAction Stop
    Assert-InstallSupervisorTask $updated $spec
    if (-not (Test-InstallSupervisorRecoveryPolicy $updated)) { throw 'Supervisor recovery policy did not activate after task update.' }
    return [pscustomobject]@{ task=$updated; changed=$true }
}

function Get-InstallOwnedSupervisorTask($Spec) {
    # A scheduler error must not be interpreted as a missing task.
    $task = Get-ScheduledTask -TaskPath '\' -ErrorAction Stop | Where-Object { $_.TaskName -eq $Spec.name }
    if ($task) {
        Assert-InstallSupervisorTask $task $Spec -AllowLegacyAction
        return $task
    }
}

function Get-InstallSupervisorRemovalPlan($Record, [string]$InstallDir) {
    $name = Get-WatchdogProperty $Record 'supervisorTask' ''
    if (-not $name) { return }
    $spec = Get-InstallSupervisorTaskSpec $InstallDir
    if ($name -isnot [string] -or $name -ne $spec.name) { throw 'Supervisor task record mismatch.' }
    # Inspect a running task without waiting for it to stop. Keep an empty
    # expectation when the task is absent so later cleanup cannot adopt it.
    $task = Get-InstallOwnedSupervisorTask $spec
    $expectedXml = @(if ($task) { Get-InstallSupervisorTaskXml $spec.name })
    return [pscustomobject]@{expectedXml=$expectedXml}
}

function Wait-InstallSupervisorTaskStopped([string]$InstallDir) {
    $spec = Get-InstallSupervisorTaskSpec $InstallDir
    # Already-running legacy supervisors observe generation changes only after their 15-second sleep.
    $deadline = [DateTimeOffset]::UtcNow.AddSeconds(20)
    do {
        $task = Get-InstallOwnedSupervisorTask $spec
        if (-not $task) { return }
        if ([string]$task.State -notin @('Running','Queued')) { return }
        Start-Sleep -Milliseconds 250
    } while ([DateTimeOffset]::UtcNow -lt $deadline)
    throw 'Supervisor task has not exited after lifecycle stop; retaining task and payload.'
}

function Remove-InstallSupervisorTask([string]$InstallDir, [string[]]$ExpectedXml) {
    Wait-InstallSupervisorTaskStopped $InstallDir
    $spec = Get-InstallSupervisorTaskSpec $InstallDir
    $task = Get-InstallOwnedSupervisorTask $spec
    if (-not $task) { return }
    if ([string]$task.State -in @('Running','Queued')) { throw 'Supervisor task restarted; preserving the current task.' }
    if ($PSBoundParameters.ContainsKey('ExpectedXml')) {
        if (-not $ExpectedXml.Count) { throw 'Supervisor task appeared after the initial check; preserving the current task.' }
        [void](Get-InstallSupervisorTaskXml $spec.name $ExpectedXml)
    }
    Unregister-ScheduledTask -TaskName $spec.name -TaskPath '\' -Confirm:$false -ErrorAction Stop
}

function Resolve-InstallApprovedExecutable([string]$Executable) {
    if (-not $Executable) { return '' }
    $name = [IO.Path]::GetFileName($Executable)
    $approved = @()
    if ($name -eq 'powershell.exe') {
        $approved = @((Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'), (Join-Path $env:WINDIR 'SysWOW64\WindowsPowerShell\v1.0\powershell.exe'))
    } elseif ($name -in @('wscript.exe','cscript.exe')) { $approved = @((Join-Path $env:WINDIR "System32\$name"), (Join-Path $env:WINDIR "SysWOW64\$name")) }
    elseif ($name -eq 'pwsh.exe') {
        $command = Get-Command pwsh.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($command) { $approved = @([string]$command.Source) }
    }
    if (-not [IO.Path]::IsPathRooted($Executable)) {
        if ($Executable -ne $name) { return '' }
        $command = Get-Command $Executable -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $command) { return '' }
        $Executable = [string]$command.Source
    }
    $resolved = [IO.Path]::GetFullPath($Executable)
    if ($resolved -in $approved) { return $resolved }
    return ''
}
function ConvertTo-InstallMap($Value) {
    $result = [ordered]@{}
    if ($null -eq $Value) { return $result }
    if ($Value -is [System.Collections.IDictionary]) {
        foreach ($key in $Value.Keys) { $result[$key] = $Value[$key] }
    } else {
        foreach ($property in $Value.PSObject.Properties) { $result[$property.Name] = $property.Value }
    }
    return $result
}

function Merge-InstallDefaults($Existing, $Defaults) {
    $result = ConvertTo-InstallMap $Existing
    foreach ($key in $Defaults.Keys) {
        if (-not $result.Contains($key)) { $result[$key] = $Defaults[$key] }
    }
    return $result
}

function Test-InstallTaskIdentity($Task, [string]$InstallDir) {
    $actions = @($Task.Actions)
    if ($actions.Count -ne 1) { return $false }
    $action = $actions[0]
    $approvedExecutable = Resolve-InstallApprovedExecutable ([string]$action.Execute)
    if (-not $approvedExecutable) { return $false }
    $exe = [IO.Path]::GetFileName($approvedExecutable)
    $arguments = [string]$action.Arguments
    $root = [IO.Path]::GetFullPath($InstallDir)
    $scriptPath = [regex]::Escape((Join-Path $root 'devspace-watchdog.ps1'))
    $configPath = [regex]::Escape((Join-Path $root 'devspace-watchdog.config.json'))
    $vbsPath = [regex]::Escape((Join-Path $root 'run-devspace-watchdog-hidden.vbs'))
    if ($exe -in @('powershell.exe', 'pwsh.exe')) {
        return $arguments -notmatch '(?i)(?:^|\s)"?-(?:Command|EncodedCommand)"?(?=\s|$)' -and
            $arguments -match ('(?i)(?:^|\s)(?:"-File"|-File)\s+(?:"' + $scriptPath + '"|' + $scriptPath + ')(?=\s|$)') -and
            $arguments -match ('(?i)(?:^|\s)(?:"-ConfigPath"|-ConfigPath)\s+(?:"' + $configPath + '"|' + $configPath + ')(?=\s|$)')
    }
    return $exe -in @('wscript.exe', 'cscript.exe') -and
        $arguments -match ('(?i)^\s*(?:(?://B|//NoLogo)\s+)*(?:"' + $vbsPath + '"|' + $vbsPath + ')(?:\s+(?:"?-(?:Once|NgrokOnly)"?))*\s*$')
}

function Get-InstallLegacyProcessSnapshots([string]$InstallDir) {
    $scriptPath = Join-Path ([IO.Path]::GetFullPath($InstallDir)) 'devspace-watchdog.ps1'
    $configPath = Join-Path ([IO.Path]::GetFullPath($InstallDir)) 'devspace-watchdog.config.json'
    foreach ($process in @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe' OR Name='pwsh.exe'" -ErrorAction Stop)) {
        $command = [string]$process.CommandLine
        if (-not $command) { throw "Cannot inspect PowerShell PID $($process.ProcessId) to exclude an active legacy watchdog." }
        if (-not (Test-WatchdogCommandToken $command $scriptPath)) { continue }
        $approved = Resolve-InstallApprovedExecutable ([string]$process.ExecutablePath)
        $commandTask = [pscustomobject]@{Actions=@([pscustomobject]@{Execute=[string]$process.ExecutablePath;Arguments=$command})}
        if (-not $approved -or -not $process.CreationDate -or -not (Test-WatchdogCommandToken $command $configPath) -or -not (Test-InstallTaskIdentity $commandTask $InstallDir)) {
            throw "Legacy watchdog PID $($process.ProcessId) has incomplete executable/configuration identity; stop it explicitly before migration."
        }
        if ([int]$process.ProcessId -eq $PID) { throw 'Installer cannot own the legacy watchdog process identity.' }
        [pscustomobject]@{ pid=[int]$process.ProcessId; executable=$approved; creationUtc=([datetime]$process.CreationDate).ToUniversalTime().ToString('o'); once=(Test-WatchdogCommandToken $command '-Once'); ngrokOnly=(Test-WatchdogCommandToken $command '-NgrokOnly') }
    }
}

function Stop-InstallLegacyProcesses($Transaction) {
    foreach ($snapshot in @($Transaction.legacyProcesses)) {
        $matches = @(Get-InstallLegacyProcessSnapshots $Transaction.installDir | Where-Object pid -EQ $snapshot.pid)
        if (-not $matches.Count) { continue }
        if ($matches.Count -ne 1 -or $matches[0].creationUtc -ne $snapshot.creationUtc -or $matches[0].executable -ne $snapshot.executable) { throw 'Legacy watchdog PID was reused; migration is blocked.' }
        $process = Get-Process -Id $snapshot.pid -ErrorAction Stop
        try {
            if ([Math]::Abs(($process.StartTime.ToUniversalTime() - ([datetime]$snapshot.creationUtc).ToUniversalTime()).Ticks) -ge 10) { throw 'Legacy watchdog process creation time changed.' }
            $process.Kill()
            if (-not $process.WaitForExit(3000)) { throw 'Legacy watchdog did not exit.' }
            $Transaction.stoppedLegacyProcesses += $snapshot
        } finally { $process.Dispose() }
    }
    if (@(Get-InstallLegacyProcessSnapshots $Transaction.installDir).Count) { throw 'Legacy watchdog remains active; migration cannot continue.' }
}

function Restart-InstallLegacyProcesses($Transaction) {
    foreach ($snapshot in @($Transaction.stoppedLegacyProcesses)) {
        if ($snapshot.once) { continue } # A completed one-shot poll is not a persistent service.
        if (-not (Resolve-InstallApprovedExecutable ([string]$snapshot.executable))) { throw 'Legacy watchdog restart executable is not approved.' }
        if (@(Get-InstallLegacyProcessSnapshots $Transaction.installDir | Where-Object { -not $_.once -and $_.ngrokOnly -eq $snapshot.ngrokOnly }).Count) { continue }
        $arguments = @('-NoProfile','-ExecutionPolicy','Bypass','-WindowStyle','Hidden','-File',(Join-Path $Transaction.installDir 'devspace-watchdog.ps1'),'-ConfigPath',(Join-Path $Transaction.installDir 'devspace-watchdog.config.json'))
        if ($snapshot.ngrokOnly) { $arguments += '-NgrokOnly' }
        $nativeArguments = @($arguments | ForEach-Object { ConvertTo-WatchdogNativeArgument $_ }) -join ' '
        $child = Start-Process -FilePath $snapshot.executable -ArgumentList $nativeArguments -WindowStyle Hidden -PassThru -ErrorAction Stop
        if (-not $child) { throw 'Previous legacy watchdog could not be restarted.' }
        if ($child.WaitForExit(250)) { $code=$child.ExitCode; $child.Dispose(); throw "Previous legacy watchdog exited during rollback startup (exit $code)." }
        $child.Dispose()
    }
}

function Get-InstallTaskSnapshots([string]$InstallDir) {
    $names = @('DevSpaceNgrokWatchdog', 'DevSpaceNgrokWatchdogPoller', 'DevSpaceNgrokWatchdogUserPoller', 'DevSpace Serve Watchdog')
    $tasks = @(Get-ScheduledTask -ErrorAction Stop | Where-Object TaskName -In $names)
    if (@($tasks | Group-Object TaskName | Where-Object Count -gt 1).Count) { throw 'Duplicate supported watchdog task names are ambiguous; no task was changed.' }
    foreach ($task in $tasks) {
        if (-not (Test-InstallTaskIdentity $task $InstallDir)) {
            throw "Scheduled task '$($task.TaskPath)$($task.TaskName)' does not belong to this installation; no task was changed."
        }
        [pscustomobject]@{ name=[string]$task.TaskName; path=[string]$task.TaskPath; enabled=[bool]$task.Settings.Enabled; running=([string]$task.State -eq 'Running'); xml=(Export-ScheduledTask -TaskName $task.TaskName -TaskPath $task.TaskPath) }
    }
}

function Test-InstallTransactionFile([string]$Path) {
    try { $attributes = [IO.File]::GetAttributes($Path) }
    catch [IO.FileNotFoundException] { return $false }
    catch [IO.DirectoryNotFoundException] { return $false }
    if ($attributes -band ([IO.FileAttributes]::Directory -bor [IO.FileAttributes]::ReparsePoint)) {
        throw "Expected a regular file at $Path."
    }
    return $true
}

function Test-InstallFileAccessMatch([string]$Actual, [string]$Expected) {
    # File.Replace can set SE_DACL_AUTO_INHERITED on an unprotected DACL.
    # Compare every ACE (including order and inheritance) and all other flags.
    return ($Actual -creplace '^D:AI\(', 'D:(') -ceq ($Expected -creplace '^D:AI\(', 'D:(')
}

function Assert-InstallFileAccess([string]$Path, [string]$ExpectedSddl) {
    $access = Get-Acl -LiteralPath $Path -ErrorAction Stop
    if ($ExpectedSddl) {
        if (Test-InstallFileAccessMatch $access.GetSecurityDescriptorSddlForm('Access') $ExpectedSddl) { return }
    } else {
        # Without historical access rules, accept only a private current-user file.
        $rules = $access.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])
        if ($access.AreAccessRulesProtected -and $rules.Count -eq 1 -and
            $rules[0].IdentityReference -eq [Security.Principal.WindowsIdentity]::GetCurrent().User -and
            $rules[0].AccessControlType -eq 'Allow' -and $rules[0].FileSystemRights -eq 'FullControl') { return }
    }
    throw "File permissions changed; cannot confirm safe access: $Path"
}

function New-InstallFileAccess([string]$RestoreAccessSddl) {
    $access = [Security.AccessControl.FileSecurity]::new()
    if ($RestoreAccessSddl) {
        $access.SetSecurityDescriptorSddlForm($RestoreAccessSddl, 'Access')
    } else {
        $access.SetAccessRuleProtection($true, $false)
        $user = [Security.Principal.WindowsIdentity]::GetCurrent().User
        $access.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($user, 'FullControl', 'Allow'))
    }
    return $access
}

function Open-InstallPrivateFile([string]$Destination, [string]$RestoreAccessSddl) {
    # Keep the verified handle open through the write. Reapplying inherited rules can duplicate them.
    $empty = [IO.File]::Open($Destination, 'CreateNew', 'Write', 'None')
    try {
        if (!$RestoreAccessSddl -or !(Test-InstallFileAccessMatch (Get-Acl -LiteralPath $Destination -ErrorAction Stop).GetSecurityDescriptorSddlForm('Access') $RestoreAccessSddl)) {
            Set-InstallFileAccess $Destination (New-InstallFileAccess $RestoreAccessSddl)
        }
        Assert-InstallFileAccess $Destination $RestoreAccessSddl
        return $empty
    } catch { $empty.Dispose(); throw }
}

function Copy-InstallPrivateFile([string]$Source, [string]$Destination, [string]$RestoreAccessSddl = '') {
    $output = Open-InstallPrivateFile $Destination $RestoreAccessSddl
    try {
        $reader = [IO.File]::OpenRead($Source)
        try { $reader.CopyTo($output) } finally { $reader.Dispose() }
    } finally { $output.Dispose() }
}

function Write-InstallCandidateConfig($Item, $Config) {
    $path = $Item.target
    if (!$Item.existed -or !(Test-InstallTransactionFile $path) -or (Get-WatchdogFileSha256 $path) -ne $Item.sha256) {
        throw "Configuration changed during activation: $path"
    }
    Assert-InstallFileAccess $path $Item.accessSddl
    # ReplaceFile promotes inherited ACEs to explicit grants on DACLs without AI.
    # Rename a verified sibling instead. Windows PowerShell lacks File.Move(overwrite).
    $stage = "$path.$([guid]::NewGuid().ToString('N')).tmp"
    $bytes = [Text.Encoding]::UTF8.GetBytes(($Config | ConvertTo-Json -Depth 40) + [Environment]::NewLine)
    $output = Open-InstallPrivateFile $stage $Item.accessSddl
    try {
        try { $output.Write($bytes,0,$bytes.Length); $output.Flush($true) } finally { $output.Dispose() }
        if ($PSVersionTable.PSEdition -eq 'Desktop') { Add-Type -AssemblyName Microsoft.VisualBasic }
        if (!(Test-InstallTransactionFile $path) -or (Get-WatchdogFileSha256 $path) -ne $Item.sha256) { throw "Configuration changed during activation: $path" }
        Assert-InstallFileAccess $path $Item.accessSddl
        Assert-InstallFileAccess $stage $Item.accessSddl
        if ((Get-Acl -LiteralPath $path).Owner -cne (Get-Acl -LiteralPath $stage).Owner) { throw 'Configuration owner would change.' }
        if ($PSVersionTable.PSEdition -eq 'Desktop') { [Microsoft.VisualBasic.FileIO.FileSystem]::MoveFile($stage,$path,$true) }
        else { [IO.File]::Move($stage,$path,$true) }
        Assert-InstallFileAccess $path $Item.accessSddl
        if (![Linq.Enumerable]::SequenceEqual([IO.File]::ReadAllBytes($path), $bytes)) { throw 'Published configuration changed.' }
    } finally { if ([IO.File]::Exists($stage)) { [IO.File]::Delete($stage) } }
}

function New-InstallBackupDirectory([string]$InstallDir, [ValidateSet('stack-install','runtime-update','legacy-restore')][string]$Kind) {
    $parent = [IO.Directory]::CreateDirectory((Join-Path $InstallDir 'configuration-backups'))
    if ($parent.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Refusing a redirected backup directory.' }
    $prefix = if ($Kind -eq 'runtime-update') { $Kind + '-' + (Get-Date -Format 'yyyyMMdd-HHmmss') } else { $Kind }
    $backup = Join-Path $parent.FullName ($prefix + '-' + [Guid]::NewGuid().ToString('N'))
    # Protect the directory at creation, before any receipt, task or database file is written.
    $private = [Security.AccessControl.DirectorySecurity]::new()
    $private.SetAccessRuleProtection($true, $false)
    $user = [Security.Principal.WindowsIdentity]::GetCurrent().User
    $private.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($user, 'FullControl', 'ContainerInherit, ObjectInherit', 'None', 'Allow'))
    $directory = [IO.DirectoryInfo]::new($backup)
    if ($PSVersionTable.PSEdition -eq 'Desktop') { $directory.Create($private) }
    else { [IO.FileSystemAclExtensions]::Create($directory, $private) }
    $acl = Get-Acl -LiteralPath $backup -ErrorAction Stop
    $rules = $acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])
    if (($directory.Attributes -band [IO.FileAttributes]::ReparsePoint) -or -not $acl.AreAccessRulesProtected -or
        $rules.Count -ne 1 -or $rules[0].IdentityReference -ne $user -or $rules[0].AccessControlType -ne 'Allow' -or
        $rules[0].FileSystemRights -ne 'FullControl' -or $rules[0].InheritanceFlags -ne 'ContainerInherit, ObjectInherit' -or
        $rules[0].PropagationFlags -ne 'None') { throw "Cannot verify private backup directory: $backup" }
    return $backup
}

function Start-InstallTransaction([string]$InstallDir, [string[]]$Paths, [object[]]$Tasks, [object[]]$LegacyProcesses = @()) {
    $backup = New-InstallBackupDirectory $InstallDir 'stack-install'
    $files = @()
    foreach ($target in @($Paths | Select-Object -Unique)) {
        $target = [IO.Path]::GetFullPath($target)
        $exists = Test-InstallTransactionFile $target
        $saved = Join-Path $backup ('file-' + $files.Count)
        $access = $null
        if ($exists) {
            $access = (Get-Acl -LiteralPath $target -ErrorAction Stop).GetSecurityDescriptorSddlForm('Access')
            Copy-InstallPrivateFile $target $saved
        }
        $files += [pscustomobject]@{ target=$target; existed=$exists; backup=$saved; accessSddl=$access; sha256=$(if ($exists) { Get-WatchdogFileSha256 $saved } else { '' }) }
    }
    $transaction = [pscustomobject]@{ schemaVersion=1; installDir=$InstallDir; backupPath=$backup; files=$files; tasks=@($Tasks); disabledTasks=@(); createdTasks=@(); legacyProcesses=@($LegacyProcesses); stoppedLegacyProcesses=@(); completed=$false }
    [IO.File]::WriteAllText((Join-Path $backup 'transaction.json'), ($transaction | ConvertTo-Json -Depth 30), [Text.UTF8Encoding]::new($false))
    return $transaction
}

function Disable-InstallLegacyTasks($Transaction, [string]$LogicalQuiesceMarkerPath = '') {
    foreach ($snapshot in $Transaction.tasks) {
        $task = Get-ScheduledTask -TaskName $snapshot.name -TaskPath $snapshot.path -ErrorAction Stop
        if (-not (Test-InstallTaskIdentity $task $Transaction.installDir) -or
            (Export-ScheduledTask -TaskName $snapshot.name -TaskPath $snapshot.path) -ne $snapshot.xml) {
            throw "Legacy task changed after inspection: $($snapshot.name)"
        }
        try {
            Disable-ScheduledTask -TaskName $snapshot.name -TaskPath $snapshot.path -ErrorAction Stop | Out-Null
            $Transaction.disabledTasks += $snapshot.name
            if ($snapshot.running) { Stop-ScheduledTask -TaskName $snapshot.name -TaskPath $snapshot.path -ErrorAction Stop }
        } catch {
            if (-not $LogicalQuiesceMarkerPath) { throw }
            $legacyScript = Join-Path $Transaction.installDir 'devspace-watchdog.ps1'
            if (-not [IO.File]::Exists($legacyScript)) { throw }
            $legacySource = [IO.File]::ReadAllText($legacyScript)
            $oldLogicalQuiesce = $legacySource.Contains('$legacyPollerDisableMarker = Join-Path $stateDir "legacy-watchdog-poller.disabled"') -and
                $legacySource.Contains('if (Test-Path -LiteralPath $legacyPollerDisableMarker) { exit 0 }')
            $tinyWrapperQuiesce = $legacySource.Contains("`$disableMarker = Join-Path `$PSScriptRoot 'legacy-watchdog-poller.disabled'") -and
                $legacySource.Contains('if ($Once -and (Test-Path -LiteralPath $disableMarker)) { exit 0 }')
            if (-not ($oldLogicalQuiesce -or $tinyWrapperQuiesce)) { throw }
            $marker = [IO.Path]::GetFullPath($LogicalQuiesceMarkerPath)
            if (-not $marker.StartsWith([IO.Path]::GetFullPath($Transaction.installDir).TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) {
                throw 'Legacy logical-quiesce marker must stay inside the installation directory.'
            }
            if (-not [IO.File]::Exists($marker)) {
                [void][IO.Directory]::CreateDirectory((Split-Path -Parent $marker))
                [IO.File]::WriteAllText($marker, 'Tray owns monitoring; scheduler ACL prevents disable.', [Text.UTF8Encoding]::new($false))
            }
        }
    }
}

function Add-InstallDatabaseSnapshot($Transaction, [string]$DatabasePath) {
    # Caller has stopped both the service and its launchers. Hold exclusive Windows
    # handles on the complete SQLite file set while copying, including a surviving
    # WAL or rollback journal. A live client blocks the update instead of producing
    # a database-only backup that silently loses committed WAL records.
    $paths = @($DatabasePath, ($DatabasePath + '-wal'), ($DatabasePath + '-shm'), ($DatabasePath + '-journal'))
    $streams = @{}
    $records = @()
    try {
        foreach ($target in $paths) {
            if (Test-InstallTransactionFile $target) { $streams[$target] = [IO.File]::Open($target, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None) }
        }
        foreach ($target in $paths) {
            # Shared-memory locks/indexes are disposable; SQLite reconstructs them
            # from the restored database/WAL. Never restore stale process locks.
            $exists = $streams.ContainsKey($target) -and -not $target.EndsWith('-shm')
            $saved = Join-Path $Transaction.backupPath ('database-' + $records.Count)
            $access = $null
            if ($exists) {
                $access = (Get-Acl -LiteralPath $target -ErrorAction Stop).GetSecurityDescriptorSddlForm('Access')
                $destination = [IO.File]::Open($saved, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
                try { $streams[$target].CopyTo($destination); $destination.Flush($true) } finally { $destination.Dispose() }
            }
            $records += [pscustomobject]@{ target=$target; existed=$exists; backup=$saved; sha256=$(if ($exists) { Get-WatchdogFileSha256 $saved } else { '' }); accessSddl=$access; database=$true }
        }
        $Transaction.files += $records
        [IO.File]::WriteAllText((Join-Path $Transaction.backupPath 'transaction.json'), ($Transaction | ConvertTo-Json -Depth 30), [Text.UTF8Encoding]::new($false))
    } finally { foreach ($stream in $streams.Values) { $stream.Dispose() } }
}

function Set-InstallFileAccess([string]$Path, [Security.AccessControl.FileSecurity]$Access) {
    # Apply only the DACL, including its inheritance flags, without requesting audit access.
    if ($PSVersionTable.PSEdition -eq 'Desktop') { [IO.File]::SetAccessControl($Path, $Access) }
    else { [IO.FileSystemAclExtensions]::SetAccessControl([IO.FileInfo]::new($Path), $Access) }
}

function Restore-InstallDatabaseSnapshot($Files) {
    $streams = @{}
    $missing = @()
    try {
        # Acquire every handle before changing any database byte. Access denied or
        # another client keeps rollback failed/closed and the old service stopped.
        foreach ($item in $Files) {
            if (Test-InstallTransactionFile $item.target) {
                $streams[$item.target] = [IO.File]::Open($item.target, 'Open', 'Write', 'None')
                if ($item.existed) { Assert-InstallFileAccess $item.target $item.accessSddl }
            } elseif ($item.existed) {
                $missing += $item
            }
        }
        foreach ($item in $missing) {
            $access = New-InstallFileAccess $item.accessSddl
            # Keep the new file empty and exclusively open until its access rules are verified.
            $streams[$item.target] = [IO.File]::Open($item.target, 'CreateNew', 'Write', 'None')
            if ($item.accessSddl -and (Test-InstallFileAccessMatch (Get-Acl -LiteralPath $item.target -ErrorAction Stop).GetSecurityDescriptorSddlForm('Access') $item.accessSddl)) {
                # A file recreated in the original directory may already inherit the saved rules.
                continue
            }
            Set-InstallFileAccess $item.target $access
            Assert-InstallFileAccess $item.target $item.accessSddl
        }
        foreach ($item in $Files) {
            if (-not $streams.ContainsKey($item.target)) { continue }
            $stream = $streams[$item.target]
            $stream.SetLength(0)
            if ($item.existed) {
                $source = [IO.File]::OpenRead($item.backup)
                try { $source.CopyTo($stream) } finally { $source.Dispose() }
            }
            $stream.Flush($true)
        }
    } finally { foreach ($stream in $streams.Values) { $stream.Dispose() } }
    foreach ($item in $Files) {
        if (-not $item.existed -and [IO.File]::Exists($item.target)) { [IO.File]::Delete($item.target) }
    }
}

function Restore-InstallTransactionFile($Item) {
    $target = [string]$Item.target
    $exists = Test-InstallTransactionFile $target
    if (-not $exists -and -not $Item.existed) { return }
    if ($exists -and $Item.existed) {
        Assert-InstallFileAccess $target $Item.accessSddl
        if ((Get-WatchdogFileSha256 $target) -eq $Item.sha256) { return }
    }

    # The transaction knows the original bytes but cannot identify the last writer.
    # Displace the actual file on its own volume, including external policy files.
    $recovery = "$target.devspace-recovery-$([guid]::NewGuid().ToString('N')).bak"
    if ($Item.existed) {
        $stage = "$recovery.tmp"
        $keepInherited = $exists -and $Item.accessSddl -clike 'D:(*'
        $stageAccess = if (-not $exists -or $keepInherited) { $Item.accessSddl } else { '' }
        Copy-InstallPrivateFile $Item.backup $stage -RestoreAccessSddl $stageAccess
        try {
            if ((Get-WatchdogFileSha256 $stage) -ne $Item.sha256) { throw "Rollback backup changed: $($Item.backup)" }
            if (-not $exists) {
                Assert-InstallFileAccess $stage $Item.accessSddl
                [IO.File]::Move($stage, $target)
                return
            }
            if (-not (Test-InstallTransactionFile $target)) { throw "File disappeared during rollback: $target" }
            Assert-InstallFileAccess $target $Item.accessSddl
            if ($keepInherited) {
                # Retain the actual displaced file without merging inherited permissions.
                Assert-InstallFileAccess $stage $Item.accessSddl
                if ((Get-Acl -LiteralPath $target).Owner -cne (Get-Acl -LiteralPath $stage).Owner) { throw 'Rollback would change file owner.' }
                [IO.File]::Move($target, $recovery)
                try { [IO.File]::Move($stage, $target) }
                catch {
                    if (!(Test-InstallTransactionFile $target)) { [IO.File]::Move($recovery, $target) }
                    throw
                }
            } else { [IO.File]::Replace($stage, $target, $recovery) }
            Assert-InstallFileAccess $target $Item.accessSddl
        } catch {
            if ([IO.File]::Exists($recovery)) { Write-Warning "Rollback retained $recovery after a restore failure." }
            throw
        } finally { if ([IO.File]::Exists($stage)) { [IO.File]::Delete($stage) } }
    } else {
        [IO.File]::Move($target, $recovery)
    }
    Write-Warning "Rollback preserved the displaced file at $recovery"
}

# Legacy recovery may replace two live configuration files. Read the full
# set in preview and retain a verified private copy before stopping Tray.
function Get-InstallConfigRestorePlan($Manifest, [string]$BackupPath, [string]$InstallDir) {
    $seen = @{}
    $configName = if (Test-InstallTransactionFile (Join-Path $InstallDir 'config.jsonc')) { 'config.jsonc' } else { 'config.json' }
    foreach ($entry in @($Manifest.configBackups)) {
        $name = $entry.targetName
        if ($name -isnot [string] -or $name -cnotin @('devspace-watchdog.config.json',$configName) -or
            -not [object]::Equals($entry.backupName,"pre-install-$name") -or $seen.ContainsKey($name)) {
            throw 'Duplicate or unsupported configuration target in restore manifest.'
        }
        $seen[$name] = $true
        $target = Join-Path $InstallDir $name
        $payload = Join-Path $BackupPath 'payload'
        if ([IO.File]::GetAttributes($payload) -band [IO.FileAttributes]::ReparsePoint) { throw 'Refusing a redirected backup payload.' }
        $source = Join-Path $payload $entry.backupName
        if ($entry.sha256 -isnot [string] -or $entry.sha256 -notmatch '^[0-9a-f]{64}\z' -or
            -not (Test-InstallTransactionFile $source) -or (Get-WatchdogFileSha256 $source) -ne $entry.sha256) {
            throw "Configuration backup is missing or corrupt: $name"
        }
        $exists = Test-InstallTransactionFile $target
        if ($exists) { [IO.File]::Open($target, 'Open', 'Read', 'None').Dispose() }
        [pscustomobject]@{
            name=$name; source=$source; expected=$entry.sha256; target=$target; existed=$exists
            sha256=$(if ($exists) { Get-WatchdogFileSha256 $target })
            accessSddl=$(if ($exists) { (Get-Acl -LiteralPath $target -ErrorAction Stop).GetSecurityDescriptorSddlForm('Access') })
        }
    }
}

function Assert-InstallConfigRestoreReady($Plan, [string]$Directory) {
    foreach ($item in $Plan) {
        if ($item.name -ceq 'config.json' -and (Test-InstallTransactionFile (Join-Path (Split-Path $item.target -Parent) 'config.jsonc'))) {
            throw 'Active DevSpace configuration changed to config.jsonc.'
        }
        if ((Test-InstallTransactionFile $item.target) -ne $item.existed) { throw "Configuration presence changed: $($item.name)" }
        if ($item.existed) {
            Assert-InstallFileAccess $item.target $item.accessSddl
            [IO.File]::Open($item.target, 'Open', 'Read', 'None').Dispose()
            if ((Get-WatchdogFileSha256 $item.target) -ne $item.sha256) { throw "Configuration changed: $($item.name)" }
            $saved = Join-Path $Directory $item.name
            if (-not (Test-InstallTransactionFile $saved) -or (Get-WatchdogFileSha256 $saved) -ne $item.sha256) {
                throw "Safety copy changed: $($item.name)"
            }
        }
        $staged = Join-Path $Directory "restore-$($item.name)"
        if (-not (Test-InstallTransactionFile $staged) -or (Get-WatchdogFileSha256 $staged) -ne $item.expected) {
            throw "Staged configuration changed: $($item.name)"
        }
    }
}

function New-InstallConfigRestoreBackup($Plan, [string]$InstallDir) {
    $directory = New-InstallBackupDirectory $InstallDir 'legacy-restore'
    foreach ($item in $Plan) {
        if ($item.existed) { Copy-InstallPrivateFile $item.target (Join-Path $directory $item.name) }
        Copy-InstallPrivateFile $item.source (Join-Path $directory "restore-$($item.name)")
    }
    $index = [pscustomobject]@{schemaVersion=1;installDir=$InstallDir;files=@($Plan)}
    [IO.File]::WriteAllText((Join-Path $directory 'config-restore.json'), ($index | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
    Assert-InstallConfigRestoreReady $Plan $directory
    return $directory
}

function Undo-InstallConfigSet($Changes, [string]$Directory, [string]$Failure) {
    $pending = @()
    foreach ($change in $Changes) {
        $item = $change.item
        try {
            if ($change.published) {
                # Only withdraw our own version. Put an intervening edit back as found.
                $failed = Join-Path $Directory "failed-$($item.name)"
                # Moving to the private backup folder can change inherited permissions.
                # Validate the actual withdrawn file under its own parent first.
                $withdrawn = "$($item.target).$([guid]::NewGuid().ToString('N')).tmp"
                [IO.File]::Move($item.target, $withdrawn)
                try {
                    Assert-InstallFileAccess $withdrawn $item.accessSddl
                    if (-not (Test-InstallTransactionFile $withdrawn) -or (Get-WatchdogFileSha256 $withdrawn) -ne $item.expected) {
                        throw "Later edit retained: $($item.name)"
                    }
                    [IO.File]::Move($withdrawn, $failed)
                } catch { [IO.File]::Move($withdrawn, $item.target); throw }
            }
            if ($change.original) { [IO.File]::Move($change.original, $item.target) }
            if ((Test-InstallTransactionFile $item.target) -ne $item.existed -or
                ($item.existed -and (Get-WatchdogFileSha256 $item.target) -ne $item.sha256)) {
                throw "Review changed original: $($item.name)"
            }
            if ($item.existed) { Assert-InstallFileAccess $item.target $item.accessSddl }
            foreach ($path in $change.siblings) {
                if (Test-InstallTransactionFile $path) { throw "Review remaining restore file: $path" }
            }
        } catch { $pending += $_.Exception.Message }
    }
    if ($pending.Count) { throw "$Failure. Configuration rollback needs review: $($pending -join ', '). Safety copies: $Directory" }
    throw "Configuration restore failed: $Failure. No pending configuration replacements. Safety copies: $Directory"
}

function Restore-InstallConfigSet($Plan, [string]$Directory) {
    Assert-InstallConfigRestoreReady $Plan $Directory
    $changes = @()
    try {
        foreach ($item in $Plan) {
            if ($item.existed -and $item.sha256 -eq $item.expected) { continue }
            Assert-InstallConfigRestoreReady @($item) $Directory
            $stage = Join-Path $Directory "restore-$($item.name)"
            $change = [pscustomobject]@{item=$item;original=$null;published=$false;siblings=@()}
            if ($item.existed) {
                # Claim the actual file, retain its ACL and never overwrite a new arrival.
                # Check the staged file before withdrawing a working configuration.
                try { [IO.File]::Open($stage,'Open','Read','None').Dispose() }
                catch [IO.IOException] { throw "Staged configuration unavailable: $($item.name). $($_.Exception.Message)" }
                $held = "$($item.target).$([guid]::NewGuid().ToString('N')).tmp"
                $previous = Join-Path $Directory "displaced-$($item.name)"
                if (Test-InstallTransactionFile $previous) { throw "Restore directory already used: $Directory" }
                [IO.File]::Move($item.target, $held)
                $change.original = $held
                $changes = @($change) + $changes
                Assert-InstallFileAccess $held $item.accessSddl
                if (-not (Test-InstallTransactionFile $held) -or (Get-WatchdogFileSha256 $held) -ne $item.sha256) {
                    throw "Configuration changed: $($item.name)"
                }
                $local = "$($item.target).$([guid]::NewGuid().ToString('N')).tmp"
                $change.siblings = @($held, $local)
                # File.Replace can duplicate inherited grants. Stage under the original parent.
                Copy-InstallPrivateFile $stage $local -RestoreAccessSddl $item.accessSddl
                if ((Get-Acl -LiteralPath $held).Owner -cne (Get-Acl -LiteralPath $local).Owner) { throw 'Restore would change file owner.' }
                Assert-InstallFileAccess $held $item.accessSddl
                [IO.File]::Move($held, $previous)
                $change.original = $previous
                if ((Get-WatchdogFileSha256 $previous) -ne $item.sha256) { throw "Concurrent edit: $($item.name)" }
                $stage = $local
            } else { $changes = @($change) + $changes }
            Assert-InstallFileAccess $stage $item.accessSddl
            if ((Get-WatchdogFileSha256 $stage) -ne $item.expected) { throw "Staged configuration changed: $($item.name)" }
            [IO.File]::Move($stage, $item.target)
            $change.published = $true
            Assert-InstallFileAccess $item.target $item.accessSddl
            if ((Get-WatchdogFileSha256 $item.target) -ne $item.expected) { throw "Restored content changed: $($item.name)" }
        }
        return $changes
    } catch { Undo-InstallConfigSet $changes $Directory $_.Exception.Message }
}

function Undo-InstallTransaction($Transaction) {
    # Reject access conflicts before changing tasks, databases or earlier files.
    foreach ($item in $Transaction.files) {
        if ($item.existed -and (-not (Test-InstallTransactionFile $item.backup) -or (Get-WatchdogFileSha256 $item.backup) -ne $item.sha256)) {
            throw "Installation rollback backup is missing or corrupt: $($item.backup)"
        }
        if ((Test-InstallTransactionFile $item.target) -and $item.existed) {
            Assert-InstallFileAccess $item.target $item.accessSddl
        }
    }
    foreach ($created in @($Transaction.createdTasks)) {
        $task = Get-ScheduledTask -TaskName $created.name -TaskPath $created.path -ErrorAction SilentlyContinue
        if (-not $task) { continue }
        if (-not (Test-InstallTaskIdentity $task $Transaction.installDir)) { throw 'New scheduled task changed owner during rollback.' }
        if ([string]$task.State -eq 'Running') { Stop-ScheduledTask -TaskName $created.name -TaskPath $created.path -ErrorAction Stop }
        Unregister-ScheduledTask -TaskName $created.name -TaskPath $created.path -Confirm:$false -ErrorAction Stop
    }
    Restore-InstallDatabaseSnapshot @($Transaction.files | Where-Object { $_.database })
    foreach ($item in @($Transaction.files | Where-Object { -not $_.database })) {
        Restore-InstallTransactionFile $item
    }
    foreach ($snapshot in $Transaction.tasks) {
        if ($snapshot.name -notin $Transaction.disabledTasks) { continue }
        $task = Get-ScheduledTask -TaskName $snapshot.name -TaskPath $snapshot.path -ErrorAction Stop
        if (-not (Test-InstallTaskIdentity $task $Transaction.installDir)) { throw "Legacy task identity changed during rollback: $($snapshot.name)" }
        if ($snapshot.enabled) { Enable-ScheduledTask -TaskName $snapshot.name -TaskPath $snapshot.path -ErrorAction Stop | Out-Null }
        else { Disable-ScheduledTask -TaskName $snapshot.name -TaskPath $snapshot.path -ErrorAction Stop | Out-Null }
        if ($snapshot.running -and $snapshot.enabled) { Start-ScheduledTask -TaskName $snapshot.name -TaskPath $snapshot.path -ErrorAction Stop }
    }
}

function Get-InstallOwnedLegacyTask([string]$Name, [string]$TaskPath, [string]$InstallDir) {
    if ($Name -notmatch '^[A-Za-z0-9 _.()-]{1,100}$') { throw 'Invalid legacy task backup identity.' }
    $query = @{ TaskName=$Name; ErrorAction='Stop' }
    if ($TaskPath) { $query.TaskPath = $TaskPath }
    try { $current = @(Get-ScheduledTask @query) }
    catch { if ($_.FullyQualifiedErrorId -like 'CmdletizationQuery_NotFound*') { return }; throw }
    if ($current.Count -eq 0) { return }
    if ($current.Count -ne 1 -or $current[0].TaskName -ne $Name -or ($TaskPath -and $current[0].TaskPath -ne $TaskPath) -or
        -not (Test-InstallTaskIdentity $current[0] $InstallDir)) { throw 'Current legacy task has an unknown owner.' }
    return $current[0]
}

function Get-InstallLegacyTaskRestorePlan($Snapshots, [string]$BackupPath, [string]$InstallDir) {
    foreach ($snapshot in $Snapshots) {
        if ([string]$snapshot.name -notmatch '^[A-Za-z0-9 _.()-]{1,100}$' -or [string]$snapshot.xml -ne "$($snapshot.name).xml") { throw 'Invalid legacy task backup identity.' }
        $xmlPath = Join-Path $BackupPath ([string]$snapshot.xml)
        if (-not [IO.File]::Exists($xmlPath)) { throw 'Legacy task backup is missing or corrupt.' }
        $handle = [IO.File]::Open($xmlPath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
        try {
            if ((Get-WatchdogFileSha256 $xmlPath) -ne [string]$snapshot.sha256) { throw 'Legacy task backup is missing or corrupt.' }
            $xmlText = [IO.File]::ReadAllText($xmlPath)
        } finally { $handle.Dispose() }
        [xml]$xml = $xmlText
        $actionNodes = @($xml.Task.Actions.ChildNodes | Where-Object NodeType -eq 'Element')
        if ($actionNodes.Count -ne 1 -or $actionNodes[0].LocalName -ne 'Exec') { throw 'Legacy task XML has unsupported actions.' }
        $actions = @($xml.Task.Actions.Exec | ForEach-Object { [pscustomobject]@{Execute=[string]$_.Command;Arguments=[string]$_.Arguments} })
        if (-not (Test-InstallTaskIdentity ([pscustomobject]@{Actions=$actions}) $InstallDir)) { throw 'Legacy task XML targets another installation.' }
        [void](Get-InstallOwnedLegacyTask $snapshot.name $snapshot.path $InstallDir)
        [pscustomobject]@{snapshot=$snapshot; xml=$xmlText}
    }
}

function Restore-InstallLegacyTasks($Plan, [string]$InstallDir, [switch]$StartPreviouslyRunning) {
    foreach ($item in $Plan) {
        $snapshot = $item.snapshot
        [void](Get-InstallOwnedLegacyTask $snapshot.name $snapshot.path $InstallDir)
        Register-ScheduledTask -TaskName $snapshot.name -TaskPath $snapshot.path -Xml $item.xml -Force -ErrorAction Stop | Out-Null
        if ($snapshot.enabled) { Enable-ScheduledTask -TaskName $snapshot.name -TaskPath $snapshot.path -ErrorAction Stop | Out-Null }
        else { Disable-ScheduledTask -TaskName $snapshot.name -TaskPath $snapshot.path -ErrorAction Stop | Out-Null }
        if ($StartPreviouslyRunning -and $snapshot.enabled -and $snapshot.running) { Start-ScheduledTask -TaskName $snapshot.name -TaskPath $snapshot.path -ErrorAction Stop }
    }
}

# Older installed Tray scripts can still call this helper during a partial runtime update.
function Restore-InstallLegacyTaskBackups($Manifest, [string]$BackupPath, [string]$InstallDir, [switch]$StartPreviouslyRunning) {
    $plan = @(Get-InstallLegacyTaskRestorePlan $Manifest.legacyTasks $BackupPath $InstallDir)
    Restore-InstallLegacyTasks $plan $InstallDir -StartPreviouslyRunning:$StartPreviouslyRunning
}
