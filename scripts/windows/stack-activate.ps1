[CmdletBinding()]
param([Parameter(Mandatory)][string]$InstallDir, [Parameter(Mandatory)][string]$CandidatePath)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'watchdog-control-core.ps1')
. (Join-Path $PSScriptRoot 'watchdog-install-transaction.ps1')
. (Join-Path $PSScriptRoot 'stack-operation.ps1')

function Get-StackCandidateConfiguration($Config, $Candidate) {
    $next = ConvertTo-InstallMap $Config
    $service = ''
    $root = [IO.Path]::GetFullPath([string]$Candidate.root)
    if (-not [IO.Directory]::Exists($root)) { throw 'Staged candidate directory is missing.' }
    $runtimeRoot = if ($Candidate.runtimeRoot) { [IO.Path]::GetFullPath([string]$Candidate.runtimeRoot) } else { $root }
    if ($root -ne $runtimeRoot -and -not $root.StartsWith($runtimeRoot.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) { throw 'Candidate payload is outside its staged runtime.' }
    $pathFields = @{}
    switch ([string]$Candidate.kind) {
        'devspace' { $service='devspace'; $pathFields['cliPath']=[string]$Candidate.cliPath; if ($Candidate.nodePath) { $pathFields['nodePath']=[string]$Candidate.nodePath } }
        'management' { if ($Candidate.componentId -ne 'devspace-tray-fork') { throw 'Unknown management component.' } }
        'hermes-gpt' { $service='hermes'; $pathFields['hermesPython']=[string]$Candidate.pythonPath; $pathFields['hermesServer']=[string]$Candidate.hermesServer; $next['hermesWorkingDirectory']=$root }
        'hermes-agent' { $pathFields['hermesAgentExe']=[string]$Candidate.hermesAgentExe; $next['hermesAgentWorkingDirectory']=$root; if ($Config.hermesEnabled) { $service='hermes' } }
        default { throw "Unsupported staged component kind: $($Candidate.kind)" }
    }
    if ($Candidate.componentId -eq 'devspace-tray-fork') {
        foreach ($required in @('devspace-stack-setup.cjs','stack-management.cjs','stack-host-management.ps1','install-devspace-watchdog-tray.ps1')) {
            if (-not [IO.File]::Exists((Join-Path $root "scripts\windows\$required"))) { throw "Staged fork is missing the complete management runtime: $required" }
        }
        $next['managementPackageRoot'] = $root
    }
    foreach ($entry in $pathFields.GetEnumerator()) {
        if (-not $entry.Value -or -not [IO.File]::Exists($entry.Value)) { throw "Staged component file is missing: $($entry.Key)" }
        $resolved = [IO.Path]::GetFullPath($entry.Value)
        $expectedRoot = if ($entry.Key -in @('hermesPython','hermesAgentExe')) { $runtimeRoot } else { $root }
        if ($entry.Key -ne 'nodePath' -and -not $resolved.StartsWith($expectedRoot.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) { throw 'Staged component file is outside its candidate directory.' }
        $next[$entry.Key] = $resolved
    }
    if ($Candidate.action -eq 'install' -and $Candidate.kind -in @('devspace','hermes-gpt')) {
        $port = if ($service -eq 'devspace') { [int]$Config.port } else { [int]$Config.hermesPort }
        if ($port -lt 1 -or $port -gt 65535) { throw 'This component needs its ports and workspace settings configured in Setup first.' }
        if ($service -eq 'devspace') {
            $next['devspaceEnabled']=$true
        } else { $next['hermesEnabled']=$true }
    }
    return [pscustomobject]@{ config=$next; service=$service }
}

function Assert-StackServiceStopped([string]$Service, $Config) {
    $processes = @(Get-CimInstance Win32_Process -ErrorAction Stop)
    $layer = Get-WatchdogProcessLayer $Service $Config $processes
    if ($layer.identityConflict -or $layer.listenerFound -or @($processes | Where-Object { Test-WatchdogManagedProcess $_ $Service $Config }).Count) { throw "Service $Service has not released its verified processes and listener." }
}

function Stop-StackServiceIfPresent([string]$Service, $Config, [string]$Phase) {
    $deadline = [DateTimeOffset]::UtcNow.AddSeconds(3)
    $stoppedAny = $false
    $cleanSamples = 0
    do {
        $processes = @(Get-CimInstance Win32_Process -ErrorAction Stop)
        $layer = Get-WatchdogProcessLayer $Service $Config $processes
        $managed = @($processes | Where-Object { Test-WatchdogManagedProcess $_ $Service $Config })
        if ($layer.identityConflict) { throw "$Phase found an unrecognized process on the candidate service port." }
        if (-not $layer.listenerFound -and $managed.Count -eq 0) {
            $cleanSamples++
            if ($cleanSamples -ge 2) { return $stoppedAny }
            Start-Sleep -Milliseconds 250
            continue
        }
        $cleanSamples = 0
        $stopped = Stop-WatchdogManagedService $Service $Config
        if (-not $stopped.success) { throw $stopped.error }
        $stoppedAny = $true
        Start-Sleep -Milliseconds 250
    } while ([DateTimeOffset]::UtcNow -lt $deadline)
    Assert-StackServiceStopped $Service $Config
    return $stoppedAny
}

function Assert-StackServiceReady([string]$Service, $Config) {
    $deadline = [DateTimeOffset]::UtcNow.AddSeconds(30)
    $health = $null
    do {
        $health = Get-WatchdogServiceHealth $Service $Config @(Get-CimInstance Win32_Process -ErrorAction Stop)
        if ($health.healthy) { return }
        Start-Sleep -Milliseconds 500
    } while ([DateTimeOffset]::UtcNow -lt $deadline)
    $summary = if ($health) {
        "process=$([bool]$health.processFound); listener=$([bool]$health.listenerFound); identityConflict=$([bool]$health.identityConflict); http=$([bool]$health.httpReachable); protocol=$([bool]$health.protocolHealthy); detail=$([string]$health.detail); error=$([string]$health.error)"
    } else { 'no health sample' }
    throw "Service $Service failed its local health check: $summary"
}

function Test-HermesGatewayLauncherInstalled($Config) {
    # Check the profile the service will actually use, not an unrelated shell's HERMES_HOME.
    $environment = Get-WatchdogHermesEnvironment $Config
    $serviceDir = Join-Path ([IO.Path]::GetFullPath([string]$environment.HERMES_HOME)) 'gateway-service'
    if ($serviceDir -and [IO.Directory]::Exists($serviceDir)) {
        if (@(Get-ChildItem -LiteralPath $serviceDir -Filter 'Hermes_Gateway*.vbs' -File -ErrorAction Stop).Count -gt 0) { return $true }
        if (@(Get-ChildItem -LiteralPath $serviceDir -Filter 'Hermes_Gateway*.cmd' -File -ErrorAction Stop).Count -gt 0) { return $true }
    }
    # Query failure is unknown, not evidence that no gateway is installed.
    return @(Get-ScheduledTask -ErrorAction Stop | Where-Object { $_.TaskName -like 'Hermes_Gateway*' }).Count -gt 0
}

$InstallDir = [IO.Path]::GetFullPath($InstallDir)
$configPath = Join-Path $InstallDir 'devspace-watchdog.config.json'
$lease = Enter-StackOperation $InstallDir
$transaction = $null
$controlStopped = $false
$serviceStopped = $false
$wasRunning = $false
$startCandidate = $false
$hostWasRunning = $false
$candidateActivated = $false
$config = $null
$change = $null
$phase = 'initialization'
try {
    $config = Read-WatchdogJson $configPath
    if (-not $config -or [IO.Path]::GetFullPath([string]$config.stateDir) -ne $InstallDir) { throw 'Installed configuration identity is invalid.' }
    $candidate = Get-Content -LiteralPath $CandidatePath -Raw | ConvertFrom-Json
    $change = Get-StackCandidateConfiguration $config $candidate
    if ($candidate.kind -eq 'hermes-agent') {
        $phase = 'verify gateway lifecycle before stopping services'
        foreach ($agentRoot in @([string]$candidate.root,[string]$config.hermesAgentWorkingDirectory)) {
            if ($agentRoot -and (Test-Path -LiteralPath (Join-Path $agentRoot 'pm\lock.json') -ErrorAction Stop)) {
                throw 'Hermes Agent PM upgrade/rollback lifecycle is not supported; blocked before stopping services.'
            }
        }
        # shortcut: the transaction owns GPT, not gateway; block until gateway quiesce/rollback is implemented.
        if (Test-HermesGatewayLauncherInstalled $config) { throw 'Hermes Agent gateway lifecycle is not covered by this update transaction; blocked before stopping services. Existing gateway launchers and supervision are preserved.' }
    }
    if ($candidate.kind -in @('hermes-gpt','hermes-agent') -and $change.config.hermesEnabled) {
        $phase = 'verify Hermes Agent source before stopping services'
        & ([string]$change.config.hermesPython) (Join-Path $PSScriptRoot 'stack-hermes-source.py') ([string]$change.config.hermesServer) ([string]$change.config.hermesAgentWorkingDirectory)
        if ($LASTEXITCODE -ne 0) { throw 'Hermes GPT/Agent source or dependencies are incompatible; update is blocked before stopping services.' }
    }
    # shortcut: configuration rollback does not restore Hermes profile data; enable only with a verified profile transaction.
    if ($candidate.kind -in @('hermes-gpt','hermes-agent')) {
        throw 'Hermes profile data rollback is not supported; blocked before stopping services. Current version and user data are preserved.'
    }
    $databasePath = $null
    if ($candidate.kind -eq 'devspace') {
        $resolver = Join-Path $PSScriptRoot 'stack-database-path.cjs'
        $newPathOutput = & ([string]$change.config.nodePath) $resolver ([string]$change.config.cliPath) $InstallDir --managed-profile ([string]$candidate.action)
        if ($LASTEXITCODE -ne 0) { throw 'Cannot verify the candidate settings format, workspaces and database rollback path; activation is blocked.' }
        $databasePath = [string](($newPathOutput | ConvertFrom-Json).databasePath)
        if ([string]$config.cliPath) {
            $oldPathOutput = & ([string]$config.nodePath) $resolver ([string]$config.cliPath) $InstallDir
            if ($LASTEXITCODE -ne 0) { throw 'Cannot verify the installed DevSpace settings and database paths; update is blocked.' }
            if (-not $databasePath -or $databasePath -ne [string](($oldPathOutput | ConvertFrom-Json).databasePath)) { throw 'Candidate changes the DevSpace database location; an explicit data migration is required.' }
        } elseif ($candidate.action -ne 'install' -or -not $databasePath) { throw 'Previous DevSpace runtime identity is missing.' }
        if ($change.config.publicBaseUrl) {
            $publicUri = [Uri]$change.config.publicBaseUrl
            if (-not $publicUri.IsAbsoluteUri) { throw 'Invalid DevSpace public URL.' }
            $route = $publicUri.AbsolutePath.TrimEnd('/')
            if ($route) {
                $phase = 'verify routed MCP before stopping services'
                & ([string]$change.config.nodePath) (Join-Path $PSScriptRoot 'stack-runtime-smoke.cjs') ([string]$candidate.root) $route ([string]$change.config.cliPath)
                if ($LASTEXITCODE -ne 0) { throw 'Candidate failed the routed MCP check before activation.' }
            }
        }
    }
    if ($change.service) {
        $processes = @(Get-CimInstance Win32_Process -ErrorAction Stop)
        $layer = Get-WatchdogProcessLayer $change.service $config $processes
        if ($layer.identityConflict) { throw 'An unknown process owns the configured service port; update is blocked.' }
        $wasRunning = @($processes | Where-Object { Test-WatchdogManagedProcess $_ $change.service $config }).Count -gt 0
        $startCandidate = $wasRunning
        if ($candidate.action -eq 'install' -and $candidate.kind -in @('devspace','hermes-gpt')) {
            $desiredState = Read-WatchdogJson (Join-Path $InstallDir 'watchdog-tray-state.json')
            if ([string](Get-WatchdogProperty $desiredState.desired $change.service '') -ne 'stopped_by_user') { $startCandidate = $true }
        }
    }
    $tasks = @(Get-InstallTaskSnapshots $InstallDir)
    $legacyProcesses = @(Get-InstallLegacyProcessSnapshots $InstallDir)
    $logicalQuiesceMarker = Join-Path ([string]$config.stateDir) 'legacy-watchdog-poller.disabled'
    $transactionPaths = @($configPath,(Join-Path $InstallDir 'config.json'),(Join-Path $InstallDir 'auth.json'),(Join-Path $InstallDir 'watchdog-tray-state.json'),$logicalQuiesceMarker)
    $jsoncPath = Join-Path $InstallDir 'config.jsonc'
    if ([IO.File]::Exists($jsoncPath)) { $transactionPaths += $jsoncPath }
    $phase = 'start transaction'
    $transaction = Start-InstallTransaction $InstallDir $transactionPaths $tasks $legacyProcesses
    $phase = 'quiesce legacy tasks'
    Disable-InstallLegacyTasks $transaction -LogicalQuiesceMarkerPath $logicalQuiesceMarker
    $phase = 'stop legacy processes'
    Stop-InstallLegacyProcesses $transaction
    $bootstrap = Join-Path $PSScriptRoot 'devspace-watchdog-bootstrap.ps1'
    try { & $bootstrap -Mode CheckStopped -ConfigPath $configPath -RuntimeDirectory $InstallDir }
    catch { $hostWasRunning=$true }
    $phase = 'stop control host'
    & $bootstrap -Mode Stop -ConfigPath $configPath -RuntimeDirectory $InstallDir
    & $bootstrap -Mode CheckStopped -ConfigPath $configPath -RuntimeDirectory $InstallDir
    $controlStopped = $true
    if ($change.service) {
        $phase = "stop service $($change.service)"
        $result = Stop-WatchdogManagedService $change.service $config
        if (-not $result.success) { throw $result.error }
        Assert-StackServiceStopped $change.service $config
        $serviceStopped = $true
    }
    if ($databasePath) {
        $phase = 'snapshot stopped DevSpace database'
        Add-InstallDatabaseSnapshot $transaction $databasePath
    }
    $phase = 'write candidate configuration'
    $configSnapshot = @($transaction.files | Where-Object { $_.target -eq $configPath })
    if ($configSnapshot.Count -ne 1) { throw 'Expected one watchdog configuration snapshot.' }
    Write-InstallCandidateConfig $configSnapshot[0] $change.config
    $candidateActivated = $true
    if ($startCandidate) {
        $phase = "start service $($change.service)"
        $result = Start-WatchdogManagedService $change.service $configPath $change.config
        if (-not $result.success) { throw $result.error }
        Assert-StackServiceReady $change.service $change.config
    }
    $phase = 'restore disabled legacy tasks'
    foreach ($task in $tasks) {
        if ($task.name -notin $transaction.disabledTasks) { continue }
        if ($task.enabled) { Enable-ScheduledTask -TaskName $task.name -TaskPath $task.path -ErrorAction Stop | Out-Null }
        if ($task.running -and $task.enabled) { Start-ScheduledTask -TaskName $task.name -TaskPath $task.path -ErrorAction Stop }
    }
    if ($candidate.componentId -eq 'devspace-tray-fork' -and $candidate.installerPath) {
        $installer = [IO.Path]::GetFullPath([string]$candidate.installerPath)
        if (-not $installer.StartsWith([IO.Path]::GetFullPath([string]$candidate.root).TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) { throw 'Candidate Tray installer is outside the staged package.' }
        $installerArgs = @{
            InstallDir = $InstallDir
            OriginalTransactionPath = (Join-Path $transaction.backupPath 'transaction.json')
            Confirm = $false
        }
        $installerCommand = Get-Command -Name $installer -CommandType ExternalScript -ErrorAction Stop
        if ($installerCommand.Parameters.ContainsKey('AllowLegacyQuiesce')) { $installerArgs.AllowLegacyQuiesce = $true }
        & $installer @installerArgs
    } else {
        $phase = 'restart control host and legacy processes'
        if ($hostWasRunning) { & (Join-Path $InstallDir 'devspace-watchdog-bootstrap.ps1') -Mode Run -ConfigPath $configPath }
        Restart-InstallLegacyProcesses $transaction
    }
    $phase = 'complete transaction'
    $transaction.completed=$true
    Write-Host "Staged $($candidate.componentId) activated; previous running/stopped state preserved. Backup: $($transaction.backupPath)"
} catch {
    $failure = $_
    if ($transaction -and -not $transaction.completed) {
        if ($failure.Exception.Data['TrayFileRecoveryRequired']) { throw "ROLLBACK_FAILED: $($failure.Exception.Message) Parent transaction backup: $($transaction.backupPath)" }
        try {
            if ($controlStopped) {
                & (Join-Path $PSScriptRoot 'devspace-watchdog-bootstrap.ps1') -Mode Stop -ConfigPath $configPath -RuntimeDirectory $InstallDir
                & (Join-Path $PSScriptRoot 'devspace-watchdog-bootstrap.ps1') -Mode CheckStopped -ConfigPath $configPath -RuntimeDirectory $InstallDir
            }
            if ($serviceStopped -and $candidateActivated -and $change.service) {
                Disable-InstallLegacyTasks $transaction -LogicalQuiesceMarkerPath $logicalQuiesceMarker
                [void](Stop-StackServiceIfPresent $change.service $change.config 'Pre-restore candidate cleanup')
            }
            Undo-InstallTransaction $transaction
            # Restoring scheduled tasks/control state can race with a candidate child that is still
            # exiting or gets relaunched during rollback. Sweep the candidate identity a second time
            # before the previous service is allowed to reclaim its fixed port.
            if ($serviceStopped -and $candidateActivated -and $change.service) {
                [void](Stop-StackServiceIfPresent $change.service $change.config 'Post-restore candidate cleanup')
            }
            Restart-InstallLegacyProcesses $transaction
            if ($serviceStopped -and $wasRunning) {
                $restored = Start-WatchdogManagedService $change.service $configPath $config
                if (-not $restored.success) { throw $restored.error }
                Assert-StackServiceReady $change.service $config
            }
            if ($controlStopped -and $hostWasRunning) { & (Join-Path $InstallDir 'devspace-watchdog-bootstrap.ps1') -Mode Run -ConfigPath $configPath }
        } catch { throw "ROLLBACK_FAILED: $($_.Exception.Message). Original failure: $($failure.Exception.Message). Backup: $($transaction.backupPath)" }
        throw "Component activation failed during '$phase'; original configuration restored. $($failure.Exception.Message)"
    }
    throw
} finally { Exit-StackOperation $lease }
