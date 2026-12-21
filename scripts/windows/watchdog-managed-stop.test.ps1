param([switch]$Native)
$ErrorActionPreference = 'Stop'
if ($Native -and ($env:GITHUB_ACTIONS -cne 'true' -or $env:RUNNER_ENVIRONMENT -cne 'github-hosted' -or
    $env:RUNNER_OS -cne 'Windows' -or $env:COMPUTERNAME -eq 'C02250073')) {
    throw 'Native stop validation requires a disposable GitHub-hosted Windows runner.'
}
. (Join-Path $PSScriptRoot 'watchdog-control-core.ps1')
function Assert-Stop([bool]$Value, [string]$Message) { if (-not $Value) { throw $Message } }

# Keep the service, process and lock boundaries inert for the regression cases.
& {
    $fixture = @{ processes=@(); handles=@{}; actions=[Collections.Generic.List[string]]::new(); inventoryFailure=$false; starts=0 }
    $config = @{stateDir='unused-stop-fixture'}
    function Enter-StackOperation { return @{} }
    function Exit-StackOperation { }
    function Get-CimInstance { if ($fixture.inventoryFailure) { throw 'inventory unavailable' }; return $fixture.processes }
    function Get-WatchdogProcessLayer { return @{identityConflict=$false;listenerFound=$true;pid=42001;processStartTicks="100"} }
    function Test-WatchdogManagedProcess($Process) { return $Process.ProcessId -eq 42001 }
    function Get-Process {
        param($Id)
        if (-not $fixture.handles.ContainsKey([int]$Id)) {
            throw [Management.Automation.ErrorRecord]::new([ArgumentException]::new('already gone'), 'NoProcessFoundForGivenId', 'ObjectNotFound', $Id)
        }
        return $fixture.handles[[int]$Id]
    }
    function Stop-Process { throw 'PID-only termination is forbidden' }
    function Start-WatchdogManagedService { $fixture.starts++; return @{success=$true} }
    function Reset-StopFixture {
        $fixture.actions.Clear(); $fixture.handles=@{}; $fixture.inventoryFailure=$false; $fixture.starts=0
        $fixture.processes = @(
            [pscustomobject]@{ProcessId=42001;ParentProcessId=0;CreationDate=[datetime]'2026-11-16T00:00:00Z'},
            [pscustomobject]@{ProcessId=42002;ParentProcessId=42001;CreationDate=[datetime]'2026-11-16T00:00:01Z'}
        )
        foreach ($item in $fixture.processes) {
            $process = [pscustomobject]@{Id=$item.ProcessId; Born=$item.CreationDate; Pinned=$false; Denied=$false; HasExited=$false; Exits=$true; Disposed=$false}
            $process | Add-Member ScriptProperty Handle { if ($this.Denied) { throw 'handle denied' }; $this.Pinned=$true; return [IntPtr]1 }
            $process | Add-Member ScriptProperty StartTime { if (-not $this.Pinned) { throw 'identity read before retaining handle' }; return $this.Born }
            $process | Add-Member ScriptMethod Kill { $fixture.actions.Add("kill:$($this.Id)"); $this.HasExited=$this.Exits }
            $process | Add-Member ScriptMethod WaitForExit { param($Timeout) $fixture.actions.Add("wait:$($this.Id)"); return $this.HasExited }
            $process | Add-Member ScriptMethod Dispose { $this.Disposed=$true }
            $fixture.handles[[int]$item.ProcessId] = $process
        }
    }
    Reset-StopFixture
    $fixture.handles[42001].Born = $fixture.handles[42001].Born.AddTicks(7)
    $result = Stop-WatchdogManagedService 'hermes' $config
    Assert-Stop $result.success "Expected safe stop: $($result.error)"
    Assert-Stop (($fixture.actions -join ',') -eq 'kill:42002,wait:42002,kill:42001,wait:42001') 'Children must exit before parents.'
    Assert-Stop (@($fixture.handles.Values | Where-Object { -not $_.Disposed }).Count -eq 0) 'Handles were not disposed.'
    foreach ($scenario in @('reused-root','reused-child','missing-time','older-child','denied','inventory')) {
        Reset-StopFixture
        switch ($scenario) {
            'reused-root' { $fixture.handles[42001].Born=$fixture.handles[42001].Born.AddSeconds(1) }
            'reused-child' { $fixture.handles[42002].Born=$fixture.handles[42002].Born.AddSeconds(1) }
            'missing-time' { $fixture.processes[1].CreationDate=$null }
            'older-child' { $fixture.processes[1].CreationDate=$fixture.processes[0].CreationDate.AddSeconds(-1) }
            'denied' { $fixture.handles[42001].Denied=$true }
            'inventory' { $fixture.inventoryFailure=$true }
        }
        $result = Stop-WatchdogManagedService 'hermes' $config
        Assert-Stop (-not $result.success) "$scenario must reject termination."
        Assert-Stop ($fixture.actions.Count -eq 0) "$scenario stopped a process before validating the entire plan."
        Assert-Stop (@($fixture.handles.Values | Where-Object { $_.Pinned -and -not $_.Disposed }).Count -eq 0) "$scenario leaked a process handle."
    }
    Reset-StopFixture
    $fixture.handles[42002].Exits=$false
    $result = Restart-WatchdogManagedService 'hermes' 'C:\unused\config.json' $config
    Assert-Stop (-not $result.success -and $fixture.starts -eq 0) 'An unconfirmed exit must block restart.'
    Assert-Stop (($fixture.actions -join ',') -eq 'kill:42002,wait:42002') 'Stop must abort when the child has not exited.'
    Reset-StopFixture
    $fixture.handles[42002].HasExited=$true
    $result = Stop-WatchdogManagedService 'hermes' $config
    Assert-Stop ($result.success -and ($fixture.actions -join ',') -eq 'wait:42002,kill:42001,wait:42001') 'An already exited identity must not be killed again.'
    Reset-StopFixture
    $fixture.handles.Remove(42002)
    $result = Stop-WatchdogManagedService 'hermes' $config
    Assert-Stop ($result.success -and ($fixture.actions -join ',') -eq 'kill:42001,wait:42001') 'A child gone before opening its handle must not be retargeted.'
    Reset-StopFixture
    $fixture.handles[42002].Born=$fixture.handles[42002].Born.AddSeconds(1)
    $result = Invoke-WatchdogServiceRecovery 'hermes' 'C:\unused\config.json' $config @{}
    Assert-Stop (-not $result.success -and $fixture.starts -eq 0) 'A changed identity must block automatic recovery.'
    foreach ($birth in @("99", $null, "100")) {
        Reset-StopFixture
        $health = @{busyIndeterminate=$true;pid=42001;processStartTicks=$birth}
        $result = Invoke-WatchdogServiceRecovery 'hermes' 'C:\unused\config.json' $config $health
        if ($birth -eq "100") {
            Assert-Stop ($result.success -and $fixture.starts -eq 1) 'The same listener can recover after confirmed timeouts.'
        } else {
            Assert-Stop (-not $result.success -and $fixture.starts -eq 0 -and $fixture.actions.Count -eq 0) 'A replaced or unverifiable listener cannot inherit a recovery decision.'
        }
    }

    function Get-WatchdogServiceHealth { return $fixture.router }
    function Request-WatchdogRouterExit($Root,$ShutdownId) {
        if ($Root.ProcessId -ne 42001 -or $ShutdownId -cne ('a' * 32)) { throw 'Wrong shutdown identity.' }
        $fixture.actions.Add("close:$($Root.ProcessId)")
        if ($scenario -eq 'refused') { throw 'No confirmed exit.' }
    }
    function Get-WatchdogFileSha256 { return $fixture.hash }
    $config.routerPath = 'C:\unused\router.cjs'
    $plan = @{configPath='C:\unused\config.json';configHash='original';identity=('transport/42001/100/8766/' + ('a' * 32))}
    foreach ($scenario in @('active','missing','string','array','fraction','inconsistent','replaced','different-port','other-config','ambiguous','drift','unhealthy','old-router','different-channel','refused','idle')) {
        Reset-StopFixture
        $fixture.hash = 'original'
        $fixture.processes[0] | Add-Member NoteProperty CommandLine 'node.exe C:\unused\router.cjs C:\unused\config.json'
        $metrics = [pscustomobject]@{shutdownId=('a' * 32);activeRequests=[long]0;openClientSockets=2;services=[pscustomobject]@{devspace=[pscustomobject]@{activeRequests=0}}}
        $fixture.router = @{healthy=$true;enabled=$true;pid=42001;processStartTicks='100';port=8766;connections=$metrics}
        switch ($scenario) {
            'active' { $metrics.activeRequests=1 }
            'missing' { $fixture.router.connections=$null }
            'string' { $metrics.activeRequests='0' }
            'array' { $metrics.activeRequests=@(0) }
            'fraction' { $metrics.activeRequests=0.1 }
            'inconsistent' { $metrics.services.devspace.activeRequests=1 }
            'replaced' { $fixture.router.processStartTicks='101' }
            'different-port' { $fixture.router.port=8767 }
            'other-config' { $fixture.processes[0].CommandLine += '.other' }
            'ambiguous' { $fixture.processes += $fixture.processes[0] }
            'drift' { $fixture.hash='changed' }
            'unhealthy' { $fixture.router.healthy=$false }
            'old-router' { $metrics.shutdownId=$null }
            'different-channel' { $metrics.shutdownId='b' * 32 }
        }
        $result = Restart-WatchdogManagedService 'router' $plan.configPath $config -RouterPlan $plan
        if ($scenario -eq 'refused') {
            Assert-Stop (-not $result.success -and $fixture.starts -eq 0 -and ($fixture.actions -join ',') -ceq 'close:42001') 'Refused exit must not kill or restart.'
        } elseif ($scenario -eq 'idle') {
            Assert-Stop (($fixture.actions -join ',') -ceq 'close:42001') 'Idle router must be asked to exit normally.'
            Assert-Stop ($result.success -and $fixture.starts -eq 1) "Idle sockets alone must not prevent update: $($result.error)"
        } else {
            Assert-Stop (-not $result.success -and $fixture.actions.Count -eq 0 -and $fixture.starts -eq 0) "Router update must defer before any stop or start: $scenario"
        }
    }
    $fixture.actions.Clear()
    $config.configPath = $plan.configPath
    $outcome = Invoke-WatchdogServiceRecovery 'router' $plan.configPath $config @{pid=42001;processStartTicks='100'}
    Assert-Stop (-not $outcome.success -and !$fixture.actions.Count -and $fixture.starts -eq 1) 'Stale failure must not restart a now healthy Router.'
}
Write-Output 'PASS managed stop identity, complete preflight, tree order, exit proof and restart refusal.'

& {
    $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'devspace-watchdog-tray.ps1'),[ref]$null,[ref]$null)
    $action = $ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-ManualServiceAction'},$true)
    . ([scriptblock]::Create($action.Extent.Text))
    $calls = [Collections.Generic.List[string]]::new()
    function Assert-ControlMutationAvailable {}
    function Refresh-ManualActionConfig {}
    function Assert-WatchdogRouterCanStop {}
    function Test-WatchdogServiceEnabled { return $true }
    function Get-ServiceFromSnapshot {}
    function Write-WatchdogEvent {}
    function Save-WatchdogState {}
    function Set-WatchdogDesiredState { throw 'Changed desired state despite refusal.' }
    function Stop-WatchdogManagedService($service) {
        $calls.Add($service)
        return @{success=$false;error='Busy'}
    }
    $result = Invoke-ManualServiceAction 'stop' 'all'
    Assert-Stop (-not $result.success -and ($calls -join ',') -eq 'router') 'Stop All must preserve dependencies if a stream arrives during shutdown.'
}
Write-Output 'PASS a busy Router preserved dependencies and their desired state.'

if ($Native) {
    $work = Join-Path $env:RUNNER_TEMP ('watchdog-managed-stop-' + [Guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($work)
    $node = (Get-Command node.exe).Source
    $children = [Collections.Generic.List[object]]::new()
    $report = @{head=$env:GITHUB_SHA; startedAt=[DateTimeOffset]::UtcNow.ToString('o'); passed=$false; processes=@();
        scope='Disposable Windows runner, inert Node processes and a loopback listener; injected identity mismatches. No TYO or real backend data.'}
    try {
        foreach ($name in @('cli.cjs','unrelated.cjs')) {
            $path = Join-Path $work $name
            [IO.File]::WriteAllText($path, 'setInterval(() => {}, 1000);')
            $child = Start-Process -FilePath $node -ArgumentList ('"' + $path + '" serve') -WindowStyle Hidden -PassThru
            $children.Add($child)
            [void]$child.Handle
            $report.processes += @{pid=$child.Id; startedUtc=$child.StartTime.ToUniversalTime().ToString('o'); name=$name}
        }
        $config = @{stateDir=$work; nodePath=$node; cliPath=(Join-Path $work 'cli.cjs'); port=0}
        & {
            function Get-CimInstance {
                $items = @(CimCmdlets\Get-CimInstance Win32_Process -ErrorAction Stop | Select-Object ProcessId,ParentProcessId,CreationDate,ExecutablePath,Name,CommandLine)
                foreach ($item in $items) { if ($item.ProcessId -eq $children[0].Id) { $item.CreationDate=$item.CreationDate.AddSeconds(-1) } }
                return $items
            }
            $result = Stop-WatchdogManagedService 'devspace' $config
            Assert-Stop (-not $result.success -and $result.error -like 'Process identity changed for PID*' -and
                -not $children[0].HasExited -and -not $children[1].HasExited) "Identity mismatch must preserve both native processes: $($result.error)"
            $report.mismatchRejected=$true
        }
        $result = Stop-WatchdogManagedService 'devspace' $config
        Assert-Stop ($result.success -and $children[0].WaitForExit(0)) "Native managed process did not exit: $($result.error)"
        Assert-Stop (-not $children[1].HasExited) 'The unrelated native process was stopped.'
        $report.managedExited=$true
        $report.unrelatedPreserved=$true
        & {
            $tokens=$null; $errors=$null
            $ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'upgrade-existing-tested-stack.ps1'),[ref]$tokens,[ref]$errors)
            if ($errors.Count) { throw 'Cannot parse the legacy upgrade entry.' }
            foreach ($name in @('Get-PortOwners','Test-ManagedProcessForPort','Get-ManagedListenerPlan','Stop-ManagedListeners')) {
                $definition=$ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name},$true)
                Invoke-Expression $definition.Extent.Text
            }
            function Fail([string]$Message) { throw $Message }
            $path=Join-Path $work 'legacy-router.cjs'; $portFile=Join-Path $work 'legacy-port.txt'
            [IO.File]::WriteAllText($path,'const s=require("node:net").createServer(); s.listen(0,"127.0.0.1",()=>require("node:fs").writeFileSync(process.argv[2],String(s.address().port)));')
            $child=Start-Process -FilePath $node -ArgumentList ('"' + $path + '" "' + $portFile + '"') -WindowStyle Hidden -PassThru
            $children.Add($child)
            [void]$child.Handle
            $report.processes+=@{pid=$child.Id;startedUtc=$child.StartTime.ToUniversalTime().ToString('o');name='legacy-router.cjs'}
            $deadline=[DateTimeOffset]::UtcNow.AddSeconds(10)
            while (-not [IO.File]::Exists($portFile) -and -not $child.HasExited -and [DateTimeOffset]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 100 }
            $legacyConfig=@{nodePath=$node;routerPath=$path;routerPort=[int][IO.File]::ReadAllText($portFile)}
            $plan=@(Get-ManagedListenerPlan $legacyConfig)
            Assert-Stop ($plan.Count -eq 1 -and $plan[0].ProcessId -eq $child.Id) 'Legacy listener plan did not identify the native listener.'
            $started=$plan[0].CreationDate
            $plan[0].CreationDate=$started.AddSeconds(-1)
            $failed=$false
            try { Stop-ManagedListeners $plan } catch { $failed=$_.Exception.Message -like 'Planned process identity changed*' }
            Assert-Stop ($failed -and -not $child.HasExited -and -not $children[1].HasExited) 'Stale legacy plan did not preserve the native processes.'
            $report.legacyMismatchRejected=$true
            $plan[0].CreationDate=$started
            Stop-ManagedListeners $plan
            Assert-Stop ($child.WaitForExit(0) -and -not $children[1].HasExited) 'Legacy listener stop or unrelated-process preservation failed.'
            $report.legacyListenerExited=$true
        }
        $report.passed=$true
    } catch { $report.error=$_.Exception.Message; throw }
    finally {
        foreach ($child in $children) {
            try {
                if (-not $child.HasExited) { $child.Kill() }
                if (-not $child.WaitForExit(3000)) { throw "Test process $($child.Id) did not exit." }
            } catch { $report.cleanupError=$_.Exception.Message; $report.passed=$false }
            finally { $child.Dispose() }
        }
        $report.finishedAt=[DateTimeOffset]::UtcNow.ToString('o')
        Write-WatchdogAtomicJson (Join-Path $env:RUNNER_TEMP 'watchdog-managed-stop.json') $report 10
    }
    Assert-Stop $report.passed 'Native stop validation or cleanup failed.'
    Write-Output 'PASS native managed stop, mismatched identity refusal, unrelated process preservation and cleanup.'
}
