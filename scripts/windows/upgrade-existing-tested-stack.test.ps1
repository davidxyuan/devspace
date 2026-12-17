$ErrorActionPreference = "Stop"
$paths = @(
    (Join-Path $PSScriptRoot "upgrade-existing-tested-stack.ps1"),
    (Join-Path $PSScriptRoot "start-existing-tested-stack-upgrade.ps1"),
    (Join-Path $PSScriptRoot "run-existing-tested-stack-upgrade.ps1")
)
foreach ($path in $paths) {
    $tokens = $null
    $errors = $null
    [Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors) | Out-Null
    if ($errors.Count) { throw "$path`n$($errors | Out-String)" }
}
$source = Get-Content (Join-Path $PSScriptRoot "upgrade-existing-tested-stack.ps1") -Raw
@(
    'ValidateSet("Auto", "Upgrade", "UpgradeDevSpace", "UpgradeHermes", "CapabilitiesOnly")',
    "Get-TestedStackPlan",
    "Resolve-RepoRemote",
    "Normalize-GitUrl",
    "Assert-CanStopManagedListeners",
    "OpenProcess(0x0001",
    "FIXED PORT CONFLICT:",
    "ResponseHeadersRead",
    "Copy-CriticalState",
    "rollback-manifest.json",
    "Invoke-Rollback",
    "NoAutoRollback",
    "migrate-oauth-json-to-sqlite.mjs",
    "credentials will not be regenerated",
    "Owner auth changed unexpectedly",
    "Task privilege/definition changed unexpectedly",
    "Preserve current effective settings",
    "npm.cmd run test:windows-watchdog",
    "pytest -q",
    "Copy-Item `$WatchdogSource"
) | ForEach-Object { if (-not $source.Contains($_)) { throw "Missing upgrade safety behavior: $_" } }
if ($source.Contains("raw.githubusercontent.com")) { throw "Existing-machine upgrade must use the local tested installer package, not mutable raw branch downloads." }
foreach ($ambiguous in @('$devVersion', '$hermesVersion', '$DevSpaceVersion', '$HermesVersion', '$DevSpaceCommit', '$HermesCommit')) {
    if ($source.Contains($ambiguous)) { throw "PowerShell case-insensitive current/pinned variable collision remains: $ambiguous" }
}
foreach ($requiredName in @('$CurrentDevSpaceVersion', '$PinnedDevSpaceVersion', '$CurrentHermesVersion', '$PinnedHermesVersion')) {
    if (-not $source.Contains($requiredName)) { throw "Explicit current/pinned variable is missing: $requiredName" }
}
$launcher = Get-Content (Join-Path $PSScriptRoot "start-existing-tested-stack-upgrade.ps1") -Raw
if (-not $launcher.Contains("Start-Process") -or -not $launcher.Contains("status.json")) { throw "Detached upgrade launcher is incomplete." }
$runner = Get-Content (Join-Path $PSScriptRoot "run-existing-tested-stack-upgrade.ps1") -Raw
if (-not $runner.Contains("request.json") -and -not $runner.Contains("RequestPath")) { throw "Detached upgrade runner does not consume a request file." }

# Run only the rollback function with inert service/storage boundaries.
$tokens = $null
$errors = $null
$ast = [Management.Automation.Language.Parser]::ParseInput($source, [ref]$tokens, [ref]$errors)
. (Join-Path $PSScriptRoot 'watchdog-control-core.ps1')
& {
    foreach ($name in @('Get-PortOwners','Test-ManagedProcessForPort','Get-ManagedListenerPlan','Stop-ManagedListeners')) {
        $definition=$ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name},$true)
        Invoke-Expression $definition.Extent.Text
    }
    function Fail([string]$Message) { throw $Message }
    $fixture=@{deny=$false;actions=[Collections.Generic.List[string]]::new();handles=@{}}
    $born=[datetime]'2026-11-17T00:00:00Z'
    $fixture.processes=@(
        [pscustomobject]@{ProcessId=42011;ParentProcessId=0;CreationDate=$born;Name='python.exe';ExecutablePath='C:\test\python.exe';CommandLine='python.exe C:\test\server.py --http --port 14750'},
        [pscustomobject]@{ProcessId=42012;ParentProcessId=42011;CreationDate=$born.AddSeconds(1)}
    )
    function Get-NetTCPConnection { if ($fixture.deny) { throw 'listener query denied' }; return [pscustomobject]@{State='Listen';LocalPort=14750;OwningProcess=42011} }
    function Get-CimInstance { param($ClassName,$Filter) if($Filter){return $fixture.processes[0]}; return $fixture.processes }
    function Stop-Process { throw 'PID-only termination is forbidden' }
    function Get-Process { param($Id) return $fixture.handles[[int]$Id] }
    $settings=@{hermesPort=14750;hermesPython='C:\test\python.exe';hermesServer='C:\test\server.py';ngrokInspectorPort=4040}
    $plan=@(Get-ManagedListenerPlan $settings)
    if ($plan.Count -ne 1 -or $plan[0].CreationDate -ne $born) { throw 'Legacy plan must retain the observed creation time.' }
    $fixture.deny=$true
    $failed=$false
    try { Get-ManagedListenerPlan $settings | Out-Null } catch { $failed=$true }
    if (-not $failed) { throw 'An unreadable listener inventory must not authorize a stop.' }
    $fixture.deny=$false
    $unrelated=[pscustomobject]@{Name='python.exe';ExecutablePath=$settings.hermesPython;CommandLine='python.exe C:\unrelated.py --port 14750'}
    if (Test-ManagedProcessForPort $settings 14750 $unrelated 4040) { throw 'A shared interpreter does not identify Hermes.' }
    $missing=@{port=7676;hermesPort=14750;routerPort=14780}
    foreach ($port in @(7676,14750,14780)) {
        if (Test-ManagedProcessForPort $missing $port $unrelated 4040) { throw 'Missing script path matched an unrelated listener.' }
    }
    foreach ($item in $fixture.processes) {
        $handle=[pscustomobject]@{Id=$item.ProcessId;StartTime=$item.CreationDate;Handle=[IntPtr]1;HasExited=$false;Disposed=$false}
        $handle | Add-Member ScriptMethod Kill { $fixture.actions.Add("kill:$($this.Id)"); $this.HasExited=$true }
        $handle | Add-Member ScriptMethod WaitForExit { param($Timeout) $fixture.actions.Add("wait:$($this.Id)"); return $this.HasExited }
        $handle | Add-Member ScriptMethod Dispose { $this.Disposed=$true }
        $fixture.handles[[int]$item.ProcessId]=$handle
    }
    $fixture.processes[0].CreationDate=$born.AddTicks(20)
    $failed=$false
    try { Stop-ManagedListeners $plan } catch { $failed=$true }
    if (-not $failed -or $fixture.actions.Count) { throw 'Stale listener plan must preserve every process.' }
    $fixture.processes[0].CreationDate=$born
    $original=$fixture.processes
    $fixture.processes=@($original[1])
    $failed=$false
    try { Stop-ManagedListeners $plan } catch { $failed=$true }
    if (-not $failed -or $fixture.actions.Count) { throw 'A missing listener parent must not hide surviving descendants.' }
    $fixture.processes=$original
    Stop-ManagedListeners $plan
    if (($fixture.actions -join ',') -ne 'kill:42012,wait:42012,kill:42011,wait:42011') { throw 'Legacy children must exit before their listener parent.' }
    if (@($fixture.handles.Values | Where-Object { -not $_.Disposed }).Count) { throw 'Legacy stop leaked a retained handle.' }
}
$rollback = $ast.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Invoke-Rollback' }, $true)
if (-not $rollback) { throw 'Rollback function missing.' }
& {
    $WarningPreference = 'SilentlyContinue'
    Invoke-Expression $rollback.Extent.Text
    foreach ($name in @('Assert-CriticalStateBackup','Get-CriticalStateFiles','Assert-BackupFileReadable','Assert-BackupDirectoryReadable','Assert-UpgradeInputsReadable')) {
        $definition = $ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name}, $true)
        if (-not $definition) { throw "Missing function: $name" }
        Invoke-Expression $definition.Extent.Text
    }
    $temp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
    $repo = Join-Path $temp ('devspace-upgrade-checkout-' + [guid]::NewGuid().ToString('N'))
    $InstallDir = Join-Path $repo 'install'
    $backup = Join-Path $repo 'backup'
    [void][IO.Directory]::CreateDirectory((Join-Path $backup 'state'))
    foreach ($name in @('config.json','auth.json','devspace-watchdog.config.json')) {
        [IO.File]::WriteAllText((Join-Path $backup "state\$name"), '{}')
    }
    $manifest = [pscustomobject]@{ upgradeDevSpace=$false; upgradeHermes=$false; externalStateBackedUp=$false; hermesHomeBackedUp=$false }
    $task = [pscustomobject]@{ Name='unused-test-task'; Path='\' }
    $boundary = @{ failure=''; actions=[Collections.Generic.List[string]]::new() }
    function Read-Json { if ($boundary.failure -eq 'read') { throw 'injected read failure' }; return @{} }
    function Get-ManagedListenerPlan { if ($boundary.failure -eq 'identity') { throw 'injected identity failure' }; return @() }
    function Assert-CanStopManagedListeners { if ($boundary.failure -eq 'access') { throw 'injected access failure' } }
    function Stop-ManagedListeners { if ($boundary.failure -eq 'stop') { throw 'injected stop failure' }; $boundary.actions.Add('stopped') }
    function Restore-CriticalState { $boundary.actions.Add('restore') }
    function Start-ScheduledTask { $boundary.actions.Add('start') }
    function Start-Sleep { }
    function Verify-Live { $boundary.actions.Add('verify') }
    foreach ($phase in @('read','identity','access','stop')) {
        $boundary.failure = $phase
        $boundary.actions.Clear()
        $failure = $null
        try { Invoke-Rollback $manifest $backup $task }
        catch { $failure = $_.Exception.Message }
        if (-not $failure -or $failure -notlike "*injected $phase failure*") { throw "Rollback must propagate $phase failure before restoring data." }
        if ($boundary.actions.Count) { throw "Rollback modified state after $phase failure: $($boundary.actions -join ',')" }
    }
    $boundary.failure = ''
    $boundary.actions.Clear()
    Invoke-Rollback $manifest $backup $task
    if (($boundary.actions -join ',') -ne 'stopped,restore,start,verify') { throw 'Successful rollback ordering changed.' }

    foreach ($name in @('Fail','Run','Set-UpgradeRevision','Copy-UpgradeDirectory','Restore-UpgradeDirectory','Resolve-UpgradeHermesPython')) {
        $definition = $ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name}, $true)
        Invoke-Expression $definition.Extent.Text
    }
    function npm.cmd { throw 'Checkout refusal must precede dependency installation.' }
    $originalLocalAppData = $env:LOCALAPPDATA
    try {
        $env:LOCALAPPDATA = $repo
        $live = Join-Path $repo 'data [live]'
        [void][IO.Directory]::CreateDirectory($live)
        $userFile = Join-Path $live 'local.data'
        [IO.File]::WriteAllText($userFile, 'user data')
        $auth = Join-Path $backup 'state\auth.json'
        [IO.File]::Move($auth, "$auth.held")
        $boundary.actions.Clear()
        $failure = ''
        try { Invoke-Rollback $manifest $backup $task } catch { $failure = $_.Exception.Message }
        if ($failure -ne 'Missing rollback settings: auth.json' -or $boundary.actions.Count) { throw 'Missing credentials must block rollback before changes.' }
        [IO.File]::Move("$auth.held", $auth)
        $check = $source.IndexOf('Assert-UpgradeInputsReadable $InstallDir')
        if ($check -lt 0 -or $check -gt $source.IndexOf('if ($DryRun)') -or $check -gt $source.IndexOf('Stop-ScheduledTask')) {
            throw 'Upgrade and dry run must check backup inputs before shutdown.'
        }
        $settingsRoot = Join-Path $backup 'state'
        $lock = [IO.File]::Open($auth, 'Open', 'ReadWrite', 'None')
        try {
            $failure = ''
            try { Invoke-Rollback $manifest $backup $task } catch { $failure = $_.Exception.Message }
            if ($boundary.actions.Count -or $failure -notlike '*Cannot read backup input*auth.json*') { throw 'Locked credentials must block rollback before shutdown.' }
        } finally { $lock.Dispose() }
        [void][IO.Directory]::CreateDirectory((Join-Path $repo '.venv'))
        $checkout = Join-Path $repo 'runtime [check]'
        $server = Join-Path $checkout 'server.py'
        $python = Join-Path $checkout '.venv\Scripts\python.exe'
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($python))
        [IO.File]::WriteAllText($server, 'server')
        [IO.File]::WriteAllText($python, 'local')
        $settings = @{hermesWorkingDirectory="$checkout\";hermesServer=$server;hermesPython=$python}
        if ((Resolve-UpgradeHermesPython $checkout $settings) -ne $python) { throw 'Matching rollback environment was rejected.' }
        foreach ($field in $settings.Keys) {
            $mismatch = $settings.Clone()
            $mismatch[$field] = $live
            try {
                Resolve-UpgradeHermesPython $checkout $mismatch
                throw "Unprotected $field accepted."
            } catch { if ($_.Exception.Message -notlike '*legacy rollback scope*') { throw } }
        }
        $guard = $source.IndexOf('Resolve-UpgradeHermesPython $HermesDir $watchdog')
        if ($guard -lt 0 -or $guard -gt $source.IndexOf('Get-HermesInstalledVersion $hermesPython') -or $guard -gt $source.IndexOf('Stop-ScheduledTask')) {
            throw 'The legacy runtime must match the backup before probing Python or stopping services.'
        }
        Assert-UpgradeInputsReadable $settingsRoot $live $true $repo
        $jobRoot = Join-Path $repo 'hermes\job-supervisor'
        [void][IO.Directory]::CreateDirectory($jobRoot)
        $job = Join-Path $jobRoot 'job [1].json'
        [IO.File]::WriteAllText($job, 'private contents')
        $lock = [IO.File]::Open($job, 'Open', 'ReadWrite', 'None')
        try {
            $link = Join-Path $live 'job-link'
            New-Item -ItemType Junction -Path $link -Target $jobRoot -ErrorAction Stop | Out-Null
            try {
                Assert-BackupDirectoryReadable $live
                $failure = ''
                try { Assert-BackupDirectoryReadable (Join-Path $link 'absent') -Optional } catch { $failure = $_.Exception.Message }
                if ($failure -notlike '*Directory path uses a link*') { throw 'Optional paths must reject link ancestors.' }
            } finally { [IO.Directory]::Delete($link) }
            Assert-UpgradeInputsReadable $settingsRoot $live $false $repo
            $failure = ''
            try { Assert-UpgradeInputsReadable $settingsRoot $live $true $repo } catch { $failure = $_.Exception.Message }
            if ($failure -notlike '*Cannot read backup input*' -or -not $failure.Contains($job) -or $failure.Contains('private contents')) { throw 'Unreadable Hermes job must block only Hermes upgrades.' }
        } finally { $lock.Dispose() }
        Assert-UpgradeInputsReadable $settingsRoot $live $true $repo
        $lock = [IO.File]::Open($userFile, 'Open', 'ReadWrite', 'None')
        try {
            $failure = ''
            try { Assert-UpgradeInputsReadable $settingsRoot $live $false $repo } catch { $failure = $_.Exception.Message }
            if ($failure -notlike '*Cannot read backup input*local.data*') { throw 'Unreadable external state must block upgrades.' }
        } finally { $lock.Dispose() }
        foreach ($case in @(
            @{flag='upgradeHermes';name='hermes-venv'}, @{flag='hermesHomeBackedUp';name='hermes-home'},
            @{flag='externalStateBackedUp';name='devspace-data'}
        )) {
            $boundary.actions.Clear()
            $missing = @{hermesDir=$repo;stateDir=$live}
            $missing[$case.flag] = $true
            $failure = ''
            try { Invoke-Rollback $missing $backup $task } catch { $failure = $_.Exception.Message }
            if ($failure -ne "Missing rollback directory: $($case.name)" -or $boundary.actions.Count) {
                throw "Missing $($case.name) must be detected before changes."
            }
        }
        $dataBackup = Join-Path $backup 'devspace-data'
        [void][IO.Directory]::CreateDirectory($dataBackup)
        $saved = Join-Path $dataBackup 'saved.data'
        [IO.File]::WriteAllText($saved, 'from backup')
        $lock = [IO.File]::Open($saved, 'Open', 'ReadWrite', 'None')
        try {
            $failure = ''
            try { Restore-UpgradeDirectory $dataBackup $live } catch { $failure = $_.Exception.Message }
            if ($failure -notlike '*Directory copy failed*' -or [IO.File]::ReadAllText($userFile) -cne 'user data') {
                throw 'Unreadable backup changed live data.'
            }
            $boundary.actions.Clear()
            $failure = ''
            try { Invoke-Rollback @{externalStateBackedUp=$true;stateDir=$live} $backup $task }
            catch { $failure = $_.Exception.Message }
            if ($boundary.actions.Count -or $failure -notlike '*Cannot read backup input*saved.data*') {
                throw "Locked rollback data must fail before service or settings changes. Actions: $($boundary.actions -join ','); error: $failure"
            }
        } finally { $lock.Dispose() }
        Invoke-Rollback @{externalStateBackedUp=$true;stateDir=$live} $backup $task
        $preserved = @(Get-ChildItem -LiteralPath $repo -Directory | Where-Object Name -like '*.before-rollback-*')
        if ($preserved.Count -ne 1 -or [IO.File]::ReadAllText((Join-Path $preserved[0].FullName 'local.data')) -cne 'user data' -or
            (Test-Path -LiteralPath $userFile) -or [IO.File]::ReadAllText((Join-Path $live 'saved.data')) -cne 'from backup' -or
            [IO.File]::ReadAllText($saved) -cne 'from backup') { throw 'Rollback failed to preserve separate live and backup data.' }
        [void][IO.Directory]::CreateDirectory((Join-Path $backup 'hermes-venv'))
        $settings = Join-Path $repo 'local.settings'
        Run { git init -q --template= $repo } 'Fixture init failed.'
        [IO.File]::WriteAllText($settings, 'old packaged settings')
        Run { git -C $repo add local.settings } 'Fixture add failed.'
        function Commit-Fixture([string]$message) {
            Run { git -C $repo -c user.name=Fixture -c user.email=fixture@example.invalid -c commit.gpgSign=false commit -qm $message } 'Fixture commit failed.'
        }
        Commit-Fixture 'baseline'
        $baseline = (git -C $repo rev-parse HEAD).Trim()
        Run { git -C $repo rm -q local.settings } 'Fixture rm failed.'
        [IO.File]::WriteAllText((Join-Path $repo '.gitignore'), "local.settings`n")
        Run { git -C $repo add .gitignore } 'Fixture ignore rule failed.'
        Commit-Fixture 'candidate'
        $candidate = (git -C $repo rev-parse HEAD).Trim()
        [IO.File]::WriteAllText($settings, 'user data')
        foreach ($component in @('DevSpace','Hermes')) {
            $manifest = @{upgradeDevSpace=$component -eq 'DevSpace'; upgradeHermes=$component -eq 'Hermes'; devspaceDir=$repo; hermesDir=$repo; devspaceHead=$baseline; hermesHead=$baseline}
            $boundary.actions.Clear()
            $failure = ''
            try { Invoke-Rollback $manifest $backup $task }
            catch { $failure = $_.Exception.Message }
            if ($failure -notlike "*Could not select commit $baseline*" -or ($boundary.actions -join ',') -ne 'stopped') {
                throw "$component rollback continued past a rejected checkout: $failure"
            }
            if ((git -C $repo rev-parse HEAD).Trim() -ne $candidate -or [IO.File]::ReadAllText($settings) -cne 'user data') {
                throw "$component rollback changed the checkout or ignored user file."
            }
        }
        [IO.File]::Move($settings, (Join-Path $repo 'preserved.settings'))
        Set-UpgradeRevision $repo $baseline
        if ((git -C $repo rev-parse HEAD).Trim() -ne $baseline -or [IO.File]::ReadAllText($settings) -cne 'old packaged settings') {
            throw 'A conflict-free checkout failed to restore the baseline.'
        }
    } finally {
        $env:LOCALAPPDATA = $originalLocalAppData
        if ([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($repo)) -ine $temp.TrimEnd('\') -or
            [IO.Path]::GetFileName($repo) -notmatch '^devspace-upgrade-checkout-[0-9a-f]{32}$') { throw 'Unexpected test cleanup path.' }
        Remove-Item -LiteralPath $repo -Recurse -Force
    }
}
Write-Host "existing stack upgrade installer tests passed."
