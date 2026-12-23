[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'watchdog-install-transaction.ps1')
function Assert-InstallTest([bool]$Condition, [string]$Message) { if (-not $Condition) { throw $Message } }
foreach ($script in 'install-devspace-watchdog-tray.ps1','restore-old-watchdog.ps1','uninstall-devspace-watchdog-tray.ps1') {
    $source = [IO.File]::ReadAllText((Join-Path $PSScriptRoot $script))
    Assert-InstallTest ($source -notmatch '\.CreateShortcut\s*\(|Start-Process[^\r\n]*wscript\.exe') "$script still creates or invokes a legacy launcher."
}
& {
    $spec = Get-InstallSupervisorTaskSpec $PSScriptRoot
    $task = @{TaskName=$spec.name; TaskPath='\'; State='Ready'; Triggers=@()
        Actions=@(@{Execute=$spec.bridgeExecutable; Arguments=$spec.bridgeArguments})
        Principal=@{UserId=$spec.user; LogonType='Interactive'; RunLevel='Limited'}
        Settings=@{Enabled=$true; AllowDemandStart=$true; MultipleInstances='IgnoreNew'; ExecutionTimeLimit='PT0S'}}
    $starts = [Collections.Generic.List[string]]::new()
    function Get-ScheduledTask { param($TaskName,$TaskPath,$ErrorAction) $task }
    function Start-ScheduledTask { param($TaskName,$TaskPath,$ErrorAction) $starts.Add($TaskName) }
    try { Start-InstallSupervisorTask $spec -Restored; throw 'Scheduled the legacy script on rollback.' }
    catch { if ($_.Exception.Message -notlike '*legacy script launcher*') { throw } }
    $task.Actions = @(@{Execute=$spec.executable; Arguments=$spec.arguments})
    $task.State = 'Running'
    Start-InstallSupervisorTask $spec
    Assert-InstallTest ($starts.Count -eq 0) 'Started a legacy or already-running task.'
    $task.State = 'Ready'
    Start-InstallSupervisorTask $spec -Restored
    Assert-InstallTest ($starts.Count -eq 1 -and $starts[0] -ceq $spec.name) 'Did not start the verified restored task once.'
}
$inherited = 'D:(A;ID;FA;;;SY)(A;ID;FA;;;BA)(A;ID;FA;;;OW)'
$replaced = $inherited.Replace('D:', 'D:AI')
Assert-InstallTest (Test-InstallFileAccessMatch $inherited $replaced) 'An atomic write can set the auto-inherited marker.'
Assert-InstallTest (Test-InstallFileAccessMatch $replaced $inherited) 'Recreation can omit the auto-inherited marker.'
foreach ($different in @(
    $replaced.Replace('D:AI', 'D:PAI'),
    $replaced.Replace(';ID;', ';;'),
    $replaced.Replace(';;;OW', ';;;WD'),
    $replaced.Replace(';FA;', ';FR;'),
    $replaced.Replace('(A;ID;FA;;;BA)(A;ID;FA;;;OW)', '(A;ID;FA;;;OW)(A;ID;FA;;;BA)')
)) {
    Assert-InstallTest (-not (Test-InstallFileAccessMatch $inherited $different)) 'A change to the access rules was ignored.'
}
$testRoot = Join-Path ([IO.Path]::GetTempPath()) ('devspace-install-test-' + [guid]::NewGuid().ToString('N'))
$originalLocalAppData = $env:LOCALAPPDATA
$originalNgrokToken = $env:NGROK_AUTHTOKEN
try {
    [void][IO.Directory]::CreateDirectory($testRoot)
    foreach ($private in @($false, $true)) {
        $probe = Join-Path $testRoot "candidate-$private.json"
        [IO.File]::WriteAllText($probe,'{}')
        if ($private) { Set-InstallFileAccess $probe (New-InstallFileAccess '') }
        $tx = Start-InstallTransaction $testRoot @($probe) @()
        Write-InstallCandidateConfig $tx.files[0] @{changed=$true}
        Assert-InstallFileAccess $probe $tx.files[0].accessSddl
        Assert-InstallTest (Read-WatchdogJson $probe).changed 'Candidate configuration was not published.'
        Undo-InstallTransaction $tx
        Assert-InstallFileAccess $probe $tx.files[0].accessSddl
        Assert-InstallTest ([IO.File]::ReadAllText($probe) -ceq '{}') 'Rollback changed the original configuration.'
        [IO.File]::WriteAllText($probe,'{"edit":true}')
        try { Write-InstallCandidateConfig $tx.files[0] @{changed=$true}; throw 'Concurrent edit overwritten.' }
        catch { if ($_.Exception.Message -notlike 'Configuration changed during activation:*') { throw } }
        Assert-InstallTest (Read-WatchdogJson $probe).edit 'Lost a later configuration change.'
    }
    $keyName = 'DevSpaceTrayTest-' + [guid]::NewGuid().ToString('N')
    $testKey = "HKCU:\Software\$keyName"
    [void](New-Item -Path $testKey -ErrorAction Stop)
    try {
        # Use the registry provider, but never a real logon key.
        $runName = 'DevSpaceWatchdogTray-' + (Get-InstallSupervisorTaskSpec $testRoot).name.Substring('DevSpaceWatchdogSupervisor-'.Length)
        $receipt = @{runName=$runName; runValue='original'; previousRunValue='prior'}
        function Assert-UpdateRefused($Record, $Reason) {
            try { Get-InstallUpdateAutostart $Record $testRoot $testKey; throw 'Autostart preflight accepted drift.' }
            catch { if ($_.Exception.Message -notlike $Reason) { throw } }
        }
        Assert-UpdateRefused $receipt '*autostart changed*'
        $legacy = [pscustomobject]@{runName=$runName}
        Assert-InstallTrayAutostart $legacy $testKey
        Assert-UpdateRefused $legacy '*autostart record*'
        $noLogin = [pscustomobject]@{
            schemaVersion=2; installDir=$testRoot; supervisorTask=(Get-InstallSupervisorTaskSpec $testRoot).name
            runName=$runName; runValue=$null; previousRunValue=$null
        }
        Assert-InstallTest ($null -eq (Get-InstallUpdateAutostart $noLogin $testRoot $testKey -Expected $null)) 'A clean install should not require a second startup entry.'
        Assert-InstallTrayAutostart $noLogin $testKey
        foreach ($field in 'runValue','previousRunValue','supervisorTask') {
            $invalid = $noLogin.PSObject.Copy()
            $invalid.$field = 'unexpected'
            Assert-UpdateRefused $invalid '*autostart record*'
            $invalid.PSObject.Properties.Remove($field)
            Assert-UpdateRefused $invalid '*autostart record*'
        }
        New-ItemProperty -LiteralPath $testKey -Name $runName -PropertyType String -Value 'original' | Out-Null
        try { Assert-InstallTrayAutostart $legacy $testKey; throw 'Unversioned recovery claimed an existing entry.' }
        catch { if ($_.Exception.Message -notlike '*autostart changed*') { throw } }
        Assert-UpdateRefused $noLogin '*autostart changed*'
        try { Assert-InstallTrayAutostart $noLogin $testKey; throw 'Recovery adopted an unexpected startup entry.' }
        catch { if ($_.Exception.Message -notlike '*autostart changed*') { throw } }
        $before = Get-InstallUpdateAutostart $receipt $testRoot $testKey
        Assert-InstallTest ($before -ceq 'original') 'Update could not verify the existing entry.'
        foreach ($version in 3,'1','2') {
            $unknown = [pscustomobject]($receipt + @{schemaVersion=$version})
            Assert-UpdateRefused $unknown '*autostart record*'
            try { Assert-InstallTrayAutostart $unknown $testKey; throw 'Unknown receipt accepted for recovery.' }
            catch { if ($_.Exception.Message -notlike '*autostart record*') { throw } }
        }
        $other = $receipt.Clone()
        $other.runName = 'DevSpaceWatchdogTray-000000000000'
        Assert-UpdateRefused $other '*autostart record*'
        $bad = $receipt.Clone()
        $bad.runValue = @('original')
        Assert-UpdateRefused $bad '*autostart record*'
        foreach ($edit in @('Original', 'original ', "orig$([char]0xad)inal", 'user change')) {
            Set-ItemProperty -LiteralPath $testKey -Name $runName -Value $edit
            Assert-UpdateRefused $receipt '*autostart changed*'
            Assert-InstallTest ([object]::Equals((Get-InstallTrayAutostart $testKey $runName),$edit)) 'Preflight changed a user edit.'
        }
        Remove-ItemProperty -LiteralPath $testKey -Name $runName
        $receipt.previousRunValue = $null
        Assert-InstallTest ($null -eq (Get-InstallUpdateAutostart $receipt $testRoot $testKey)) 'Recovery would leave an absent entry absent.'
        try { Get-InstallUpdateAutostart $receipt $testRoot $testKey -Expected $before; throw 'Ignored a deletion during backup.' }
        catch { if ($_.Exception.Message -notlike '*autostart changed*') { throw } }
        New-ItemProperty -LiteralPath $testKey -Name $runName -PropertyType String -Value 'original' | Out-Null
        try { Get-InstallUpdateAutostart $receipt $testRoot $testKey -Expected $null; throw 'Ignored reappearance during backup.' }
        catch { if ($_.Exception.Message -notlike '*autostart changed*') { throw } }
        Remove-ItemProperty -LiteralPath $testKey -Name $runName
        New-ItemProperty -LiteralPath $testKey -Name $runName -PropertyType ExpandString -Value 'original' | Out-Null
        Assert-UpdateRefused $receipt '*autostart type changed*'
        # Only a disposable registry key is used; neither command is executed.
        $example = Join-Path $testRoot 'earlier install'
        $history = Join-Path $example 'configuration-backups\tray-install-20260910-062538-20c3b246'
        [void][IO.Directory]::CreateDirectory($history)
        $file = 'run-devspace-watchdog-tray-hidden.vbs'
        $launcher = Join-Path $example $file
        [IO.File]::Copy((Join-Path $PSScriptRoot $file),$launcher)
        $oldText = '"' + (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') + '" -NoLogo -NoProfile -NonInteractive -WindowStyle Hidden -File "' + (Join-Path $example 'devspace-watchdog-bootstrap.ps1') + '" -Mode Watch -ConfigPath "' + (Join-Path $example 'devspace-watchdog.config.json') + '"'
        $newText = '"' + (Join-Path $env:SystemRoot 'System32\wscript.exe') + '" //B //NoLogo "' + $launcher + '"'
        $oldName = 'DevSpaceWatchdogTray-' + (Get-InstallSupervisorTaskSpec $example).name.Substring('DevSpaceWatchdogSupervisor-'.Length)
        $priorFile = Join-Path $history 'manifest.json'
        $priorRecord = @{schemaVersion=1; runName=$oldName; runValue=$oldText; previousRunValue=$oldText; installDir=$example; backupPath=$history;
            installedFiles=@(@{name=$file;sha256=(Get-WatchdogFileSha256 $launcher)})}
        [IO.File]::WriteAllText($priorFile,($priorRecord|ConvertTo-Json -Depth 5))
        $priorRecord = Read-WatchdogJson $priorFile
        New-ItemProperty -LiteralPath $testKey -Name $oldName -PropertyType String -Value $newText | Out-Null
        $probe = @{ Record=$priorRecord; InstallDir=$example; RunPath=$testKey; SourceDir=$PSScriptRoot }
        $observed = Get-InstallUpdateAutostart @probe
        Assert-InstallTest ([object]::Equals($observed,$newText)) 'Incorrect historical login snapshot.'
        try { Assert-InstallTrayAutostart $priorRecord $testKey; throw 'Uninstall took ownership of another entry.' }
        catch { if ($_.Exception.Message -notlike '*autostart changed*') { throw } }
        Set-ItemProperty -LiteralPath $testKey -Name $oldName -Value $oldText
        try { Get-InstallUpdateAutostart @probe -Expected $observed; throw 'Ignored a concurrent login change.' }
        catch { if ($_.Exception.Message -notlike '*autostart changed during backup*') { throw } }
        Set-ItemProperty -LiteralPath $testKey -Name $oldName -Value ($newText + ' ')
        try { Get-InstallUpdateAutostart @probe; throw 'Accepted extra text.' }
        catch { if ($_.Exception.Message -notlike '*autostart changed*') { throw } }
        Set-ItemProperty -LiteralPath $testKey -Name $oldName -Value $newText
        [IO.File]::AppendAllText($launcher, " ")
        try { Get-InstallUpdateAutostart @probe -Expected $observed; throw 'Ignored a changed launcher.' }
        catch { if ($_.Exception.Message -notlike '*autostart changed*') { throw } }
        [IO.File]::Copy((Join-Path $PSScriptRoot $file),$launcher,$true)
        [IO.File]::WriteAllText($priorFile,'{}')
        try { Get-InstallUpdateAutostart @probe; throw 'Accepted mismatched history.' }
        catch { if ($_.Exception.Message -notlike '*autostart changed*') { throw } }
        Assert-InstallTest ([object]::Equals((Get-InstallTrayAutostart $testKey $oldName),$newText)) 'Runtime check modified the stored command.'
        Assert-InstallTest (Set-InstallTrayAutostart $testKey 'Tray' $null 'old') 'Fresh autostart was not created.'
        Assert-InstallTest (-not (Set-InstallTrayAutostart $testKey 'Tray' 'old' 'old')) 'Unchanged autostart was rewritten.'
        Assert-InstallTest (Set-InstallTrayAutostart $testKey 'Tray' 'old' 'new') 'Autostart update failed.'
        Set-ItemProperty -LiteralPath $testKey -Name Tray -Value 'user edit'
        try { Set-InstallTrayAutostart $testKey 'Tray' 'new' 'old'; throw 'Unexpected rollback write.' }
        catch { if ($_.Exception.Message -notlike '*autostart changed*') { throw } }
        Assert-InstallTest ((Get-InstallTrayAutostart $testKey 'Tray') -ceq 'user edit') 'Rollback replaced a later user edit.'
        Assert-InstallTest (Set-InstallTrayAutostart $testKey 'Tray' 'user edit' $null) 'Owned entry was not removed.'
        Assert-InstallTest (-not (Set-InstallTrayAutostart $testKey 'Tray' 'user edit' $null)) 'Missing entry was not idempotent.'
        New-ItemProperty -LiteralPath $testKey -Name Tray -PropertyType ExpandString -Value '%SystemRoot%\custom' | Out-Null
        try { Set-InstallTrayAutostart $testKey 'Tray' '%SystemRoot%\custom' 'new'; throw 'Unexpected type conversion.' }
        catch { if ($_.Exception.Message -notlike '*autostart type changed*') { throw } }
        $key = Get-Item -LiteralPath $testKey
        try { Assert-InstallTest ($key.GetValueKind('Tray') -eq 'ExpandString' -and $key.GetValue('Tray',$null,'DoNotExpandEnvironmentNames') -ceq '%SystemRoot%\custom') 'Custom autostart type or text changed.' }
        finally { $key.Dispose() }
    } finally { Remove-Item -LiteralPath $testKey -ErrorAction Stop }
    $task = [pscustomobject]@{ TaskName='DevSpaceNgrokWatchdogUserPoller'; TaskPath='\'; State='Ready'; Settings=[pscustomobject]@{Enabled=$false}; Actions=@([pscustomobject]@{Execute='powershell.exe'; Arguments=('-NoProfile -File "' + (Join-Path $testRoot 'devspace-watchdog.ps1') + '" -Once -ConfigPath "' + (Join-Path $testRoot 'devspace-watchdog.config.json') + '"')}) }
    Assert-InstallTest (Test-InstallTaskIdentity $task $testRoot) 'Exact task identity was rejected.'
    Assert-InstallTest (-not (Test-InstallTaskIdentity $task ($testRoot + '-other'))) 'Other installation task was accepted.'
    $global:DevSpaceInstallerTestTask = $task
    $global:DevSpaceInstallerTaskEnabled = $false
    $global:DevSpaceInstallerTaskWrites = 0
    $global:DevSpaceInstallerTaskDenyDisable = $false
    $global:DevSpaceInstallerProcesses = @()
    function Get-ScheduledTask { param($TaskName,$TaskPath) $global:DevSpaceInstallerTestTask }
    function Export-ScheduledTask { param($TaskName,$TaskPath) '<Task><Settings><Enabled>false</Enabled></Settings></Task>' }
    function Disable-ScheduledTask { param($TaskName,$TaskPath) if ($global:DevSpaceInstallerTaskDenyDisable) { throw 'fixture access denied' }; $global:DevSpaceInstallerTaskEnabled=$false; $global:DevSpaceInstallerTaskWrites++ }
    function Enable-ScheduledTask { param($TaskName,$TaskPath) $global:DevSpaceInstallerTaskEnabled=$true; $global:DevSpaceInstallerTaskWrites++ }
    function Stop-ScheduledTask { param($TaskName,$TaskPath) throw 'Stopped task must not be started or stopped.' }
    function Start-ScheduledTask { param($TaskName,$TaskPath) throw 'Stopped task must not be started or stopped.' }
    function Get-NetTCPConnection { param($LocalPort,$State) @() }
    function Get-CimInstance { param($ClassName,$Filter) @($global:DevSpaceInstallerProcesses) }
    function schtasks.exe { throw 'Unexpected real scheduled-task creation path in isolated test.' }
    function Register-ScheduledTask { throw 'Unexpected scheduled-task registration in isolated test.' }
    $global:DevSpaceInstallerTaskRemoved = 0
    function Unregister-ScheduledTask { param($TaskName,$TaskPath,$Confirm) if ($TaskName -ne $global:DevSpaceInstallerTestTask.TaskName -or $TaskPath -ne '\') { throw 'Unexpected task deletion.' }; $global:DevSpaceInstallerTaskRemoved++ }
    $nodeExe = (Get-Command node.exe -ErrorAction Stop).Source
    $configPath = Join-Path $testRoot 'config.json'
    $watchdogPath = Join-Path $testRoot 'devspace-watchdog.config.json'
    $authPath = Join-Path $testRoot 'auth.json'
    $cli = Join-Path $testRoot 'cli.js'
    $ngrok = Join-Path $testRoot 'ngrok.cmd'
    [IO.File]::WriteAllText($ngrok, "@echo off`r`necho   --url URL`r`necho   --binding BINDING`r`necho   --web-addr ADDR`r`n")
    $env:NGROK_AUTHTOKEN = $null
    [IO.File]::WriteAllText($cli, '// reusable installed CLI')
    [IO.File]::WriteAllText((Join-Path $testRoot 'package.json'), '{"name":"@waishnav/devspace","bin":"cli.js"}')
    [void][IO.Directory]::CreateDirectory((Join-Path $testRoot 'dist'))
    [IO.File]::WriteAllText((Join-Path $testRoot 'dist/user-config.js'), 'exports.devspaceConfigPath = env => require("node:path").join(env.DEVSPACE_CONFIG_DIR, "config.json");')
    $config = @{host='127.0.0.1';port=17676;allowedRoots=@($testRoot);publicBaseUrl='https://example.test/custom/devspace';custom=@{nested=@{value='keep'}}}
    $watchdog = @{stateDir=$testRoot;machineSlug='original-machine';devspaceEnabled=$true;hermesEnabled=$false;port=17676;routerPort=18765;publicUpstreamPort=18765;nodePath=$nodeExe;cliPath=$cli;manageNgrok=$false;publicBaseUrl=$config.publicBaseUrl;ngrokEndpointMode='AgentEndpoint';ngrokAgentBaseUrl='https://example.test';mcpNameSuffix='custom';routeAliasMachineNames=@('old-alias');mcpRoutes=@(@{name='custom';service='devspace';prefix='/custom/devspace';targetHost='127.0.0.1';targetPort=17676;unknown='keep'});capabilities=@{devspace=@{toolMode='full';widgets='changes';skills=$true;subagents=$false;mcpTransport='stateless-json';futureFlag='keep'};hermes=@{}};controlCenter=@{dashboardPort=18777;futureSetting='keep'};futureSetting=@{deep=@{deeper=@{value='keep'}}}}
    $watchdog.ngrokPath = $ngrok
    $watchdog.manageNgrok = $true
    [IO.File]::WriteAllText($configPath, ($config | ConvertTo-Json -Depth 30))
    [IO.File]::WriteAllText($watchdogPath, ($watchdog | ConvertTo-Json -Depth 30))
    [IO.File]::WriteAllText($authPath, '{"ownerToken":"private-original","otherCredential":"preserve"}')
    & (Join-Path $PSScriptRoot 'install-devspace-watchdog.ps1') -InstallDir $testRoot -Components DevSpace -UserMode -NoElevate -SkipStart -InstallTools -SkipNpmInstall
    $after = Get-Content -LiteralPath $watchdogPath -Raw | ConvertFrom-Json
    $afterConfig = Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json
    $afterAuth = Get-Content -LiteralPath $authPath -Raw | ConvertFrom-Json
    Assert-InstallTest ($after.port -eq 17676 -and $after.routerPort -eq 18765 -and $after.nodePath -eq $nodeExe -and $after.cliPath -eq $cli) 'Existing runtime ports/paths were replaced.'
    Assert-InstallTest ($after.ngrokPath -eq $ngrok) 'InstallTools replaced compatible ngrok instead of reusing it.'
    Assert-InstallTest ($after.capabilities.devspace.toolMode -eq 'full' -and $after.capabilities.devspace.skills -and $after.capabilities.devspace.futureFlag -eq 'keep') 'Capabilities were reset.'
    Assert-InstallTest ($after.mcpRoutes[0].prefix -eq '/custom/devspace' -and $after.mcpRoutes[0].unknown -eq 'keep' -and $after.controlCenter.futureSetting -eq 'keep') 'Routes/control settings were lost.'
    Assert-InstallTest ($after.futureSetting.deep.deeper.value -eq 'keep' -and $afterConfig.custom.nested.value -eq 'keep') 'Unknown nested configuration was truncated.'
    Assert-InstallTest ($afterConfig.publicBaseUrl -eq $config.publicBaseUrl -and $afterAuth.ownerToken -eq 'private-original' -and $afterAuth.otherCredential -eq 'preserve') 'Existing credentials or custom public URL changed.'
    Assert-InstallTest (-not $global:DevSpaceInstallerTaskEnabled) 'Disabled legacy task was enabled.'
    $installer = Join-Path $PSScriptRoot 'install-devspace-watchdog.ps1'
    $localInstall = @{InstallDir=$testRoot;Components='DevSpace';UserMode=$true;NoElevate=$true;SkipStart=$true;SkipNpmInstall=$true}
    & $installer @localInstall -MachineName renamed
    $renamed = Get-Content -LiteralPath $watchdogPath -Raw | ConvertFrom-Json
    Assert-InstallTest ($renamed.publicBaseUrl -ceq 'https://example.test/renamed/devspace_chatgpt' -and $renamed.publicBaseUrl -ceq (Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json).publicBaseUrl) 'Renaming the machine left the watchdog and DevSpace with different public URLs.'
    & $installer @localInstall -PublicBaseUrl 'https://new.example.test'
    $direct = Get-Content -LiteralPath $watchdogPath -Raw | ConvertFrom-Json
    Assert-InstallTest ($direct.ngrokAgentBaseUrl -ceq 'https://new.example.test' -and $direct.publicBaseUrl -ceq 'https://new.example.test/renamed/devspace_chatgpt') 'Editing the public domain left the agent on the old endpoint.'
    & $installer @localInstall -PublicBaseUrl 'https://public.example.test' -NgrokAgentBaseUrl 'https://agent.example.test'
    & $installer @localInstall -PublicBaseUrl 'https://public.example.test'
    $direct = Get-Content -LiteralPath $watchdogPath -Raw | ConvertFrom-Json
    Assert-InstallTest ($direct.ngrokAgentBaseUrl -ceq 'https://agent.example.test') 'Reapplying the same domain lost the explicitly configured agent endpoint.'
    & $installer @localInstall -NgrokEndpointMode CloudEndpoint -NgrokAgentBaseUrl 'https://private.internal'
    $cloud = Get-Content -LiteralPath $watchdogPath -Raw | ConvertFrom-Json
    [IO.File]::AppendAllText($cloud.cloudEndpointPolicyPath, "# preserved local edit")
    & $installer @localInstall -PublicBaseUrl 'https://cloud.example.test'
    $cloud = Get-Content -LiteralPath $watchdogPath -Raw | ConvertFrom-Json
    Assert-InstallTest ($cloud.ngrokAgentBaseUrl -ceq 'https://private.internal' -and $cloud.ngrokBinding -ceq 'internal') 'Changing the cloud public domain lost the internal endpoint or binding.'
    Assert-InstallTest ([IO.File]::ReadAllText($cloud.cloudEndpointPolicyPath).Contains('# preserved local edit')) 'Editing the public domain overwrote the local cloud policy.'
    & $installer @localInstall -NgrokEndpointMode AgentEndpoint
    $direct = Get-Content -LiteralPath $watchdogPath -Raw | ConvertFrom-Json
    Assert-InstallTest ($direct.ngrokAgentBaseUrl -ceq 'https://cloud.example.test' -and $direct.ngrokBinding -ceq '') 'Switching back to a direct endpoint retained cloud settings.'
    $quotedTask = [pscustomobject]@{Actions=@([pscustomobject]@{Execute=(Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe');Arguments=('"-File" "' + (Join-Path $testRoot 'devspace-watchdog.ps1') + '" "-ConfigPath" "' + (Join-Path $testRoot 'devspace-watchdog.config.json') + '"')})}
    Assert-InstallTest (Test-InstallTaskIdentity $quotedTask $testRoot) 'Quoted parameter names were rejected.'
    $quotedTask.Actions[0].Execute = Join-Path $testRoot 'powershell.exe'
    Assert-InstallTest (-not (Test-InstallTaskIdentity $quotedTask $testRoot)) 'Foreign executable with a trusted basename was accepted.'
    $born = [datetime]::UtcNow.AddMinutes(-1)
    $global:DevSpaceInstallerProcesses = @([pscustomobject]@{ProcessId=4242;Name='powershell.exe';ExecutablePath=(Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe');CreationDate=$born;CommandLine=($task.Actions[0].Arguments -replace ' -Once','')})
    $legacy = @(Get-InstallLegacyProcessSnapshots $testRoot)
    Assert-InstallTest ($legacy.Count -eq 1 -and -not $legacy[0].once) 'Detached legacy watchdog loop was not detected.'
    $global:DevSpaceInstallerFakeProcess = [pscustomobject]@{StartTime=$born.ToLocalTime()}
    $global:DevSpaceInstallerFakeProcess | Add-Member ScriptMethod Kill { $global:DevSpaceInstallerProcesses=@() }
    $global:DevSpaceInstallerFakeProcess | Add-Member ScriptMethod WaitForExit { param($Milliseconds) return $true }
    $global:DevSpaceInstallerFakeProcess | Add-Member ScriptMethod Dispose { }
    function Get-Process { param($Id) $global:DevSpaceInstallerFakeProcess }
    $legacyTransaction = Start-InstallTransaction $testRoot @() @() $legacy
    Stop-InstallLegacyProcesses $legacyTransaction
    Assert-InstallTest ($legacyTransaction.stoppedLegacyProcesses.Count -eq 1 -and $global:DevSpaceInstallerProcesses.Count -eq 0) 'Verified detached loop was not stopped and recorded for rollback.'
    $global:DevSpaceInstallerRestarts=@()
    function Start-Process { param($FilePath,$ArgumentList,$WindowStyle,[switch]$PassThru)
        if ($WindowStyle -ne 'Hidden') { throw 'Legacy restart must be hidden.' }
        $global:DevSpaceInstallerRestarts += [pscustomobject]@{executable=$FilePath;arguments=$ArgumentList}
        $child = [pscustomobject]@{}
        $child | Add-Member ScriptMethod WaitForExit { param($Milliseconds) return $false }
        $child | Add-Member ScriptMethod Dispose { }
        return $child
    }
    Restart-InstallLegacyProcesses $legacyTransaction
    Assert-InstallTest ($global:DevSpaceInstallerRestarts.Count -eq 1 -and (Test-WatchdogCommandToken $global:DevSpaceInstallerRestarts[0].arguments (Join-Path $testRoot 'devspace-watchdog.config.json'))) 'Rollback did not restart the previously-running legacy loop with its exact configuration.'
    $global:DevSpaceInstallerProcesses = @([pscustomobject]@{ProcessId=4242;Name='powershell.exe';ExecutablePath=(Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe');CreationDate=$born.AddSeconds(1);CommandLine=($task.Actions[0].Arguments -replace ' -Once','')})
    try { Stop-InstallLegacyProcesses $legacyTransaction; throw 'Reused legacy PID accepted.' } catch { if ($_.Exception.Message -eq 'Reused legacy PID accepted.') { throw } }
    $global:DevSpaceInstallerProcesses=@()

    $saved = [IO.File]::ReadAllText($configPath)
    $configAcl = [Security.AccessControl.FileSecurity]::new()
    $configAcl.SetAccessRuleProtection($true, $false)
    $system = [Security.Principal.SecurityIdentifier]::new('S-1-5-18')
    $configAcl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($system, 'Read', 'Allow'))
    $configAcl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.WindowsIdentity]::GetCurrent().User, 'FullControl', 'Allow'))
    Set-Acl -LiteralPath $configPath -AclObject $configAcl
    $originalAccess = (Get-Acl -LiteralPath $configPath).GetSecurityDescriptorSddlForm('Access')
    $created = Join-Path $testRoot 'created-runtime.txt'
    $transaction = Start-InstallTransaction $testRoot @($configPath,$created) @(Get-InstallTaskSnapshots $testRoot)
    $snapshotAcl = Get-Acl -LiteralPath $transaction.files[0].backup
    Assert-InstallTest ($snapshotAcl.AreAccessRulesProtected -and $snapshotAcl.Access.Count -eq 1) 'Backup inherited unrelated permissions.'
    Disable-InstallLegacyTasks $transaction
    [IO.File]::WriteAllText($configPath, 'changed')
    [IO.File]::WriteAllText($created, 'created')
    Undo-InstallTransaction $transaction
    Assert-InstallTest ([IO.File]::ReadAllText($configPath) -eq $saved -and -not [IO.File]::Exists($created) -and -not $global:DevSpaceInstallerTaskEnabled) 'Rollback failed to restore files and disabled task state.'
    Undo-InstallTransaction $transaction
    foreach ($entry in @{ $configPath = 'changed'; $created = 'created' }.GetEnumerator()) {
        $copies = @([IO.Directory]::GetFiles($testRoot, ([IO.Path]::GetFileName($entry.Key) + '.devspace-recovery-*.bak')))
        Assert-InstallTest ($copies.Count -eq 1 -and [IO.File]::ReadAllText($copies[0]) -ceq $entry.Value) 'Rollback lost a later edit or duplicated it on retry.'
    }
    [void][IO.Directory]::CreateDirectory($created)
    try { Undo-InstallTransaction $transaction; throw 'Unexpected directory accepted.' }
    catch { if ($_.Exception.Message -notlike '*Expected a regular file*') { throw } }
    Assert-InstallTest ([IO.Directory]::Exists($created)) 'Rollback removed a directory that replaced a file.'
    [IO.Directory]::Delete($created)
    [IO.File]::Move($configPath, (Join-Path $testRoot 'original-aside'))
    Undo-InstallTransaction $transaction
    Assert-InstallTest ([IO.File]::ReadAllText($configPath) -ceq $saved -and (Get-Acl -LiteralPath $configPath).GetSecurityDescriptorSddlForm('Access') -ceq $originalAccess) 'Rollback of a missing file did not restore its original access permissions.'
    $legacyFile = $transaction.files[0].PSObject.Copy()
    $legacyFile.PSObject.Properties.Remove('accessSddl')
    $legacyFile.target = Join-Path $testRoot 'legacy-restored.json'
    Restore-InstallTransactionFile $legacyFile
    $legacyAccess = (Get-Acl -LiteralPath $legacyFile.target).GetSecurityDescriptorSddlForm('Access')
    Assert-InstallTest ($legacyAccess -ceq $snapshotAcl.GetSecurityDescriptorSddlForm('Access') -and [IO.File]::ReadAllText($legacyFile.target) -ceq $saved) 'Legacy recovery broadened file permissions or lost data.'

    # File.Replace keeps the destination's access rules. A replacement must not
    # receive the original settings if access changed since the snapshot.
    $first = Join-Path $testRoot 'first-settings.txt'
    $last = Join-Path $testRoot 'last-settings.txt'
    [IO.File]::WriteAllText($first,'original first')
    Copy-InstallPrivateFile $configPath $last
    $guarded = Start-InstallTransaction $testRoot @($first,$last) @()
    [IO.File]::WriteAllText($first,'later first')
    [IO.File]::WriteAllText($last,'later last')
    $item = $guarded.files[1]
    Set-InstallFileAccess $last $configAcl
    $laterAccess = (Get-Acl -LiteralPath $last).GetSecurityDescriptorSddlForm('Access')
    Assert-InstallTest ($item.accessSddl -cne $laterAccess) 'Fixture did not change the access rules.'
    try { Undo-InstallTransaction $guarded; throw 'Rollback accepted changed file permissions.' }
    catch { if ($_.Exception.Message -notlike '*File permissions changed*last-settings.txt*') { throw } }
    Assert-InstallTest ([IO.File]::ReadAllText($first) -ceq 'later first' -and [IO.File]::ReadAllText($last) -ceq 'later last') 'Rollback changed files before checking the entire set.'
    Assert-InstallTest ((Get-Acl -LiteralPath $last).GetSecurityDescriptorSddlForm('Access') -ceq $laterAccess) 'Rollback overwrote the later access rules.'
    $oldItem = $item.PSObject.Copy()
    $oldItem.PSObject.Properties.Remove('accessSddl')
    foreach ($record in @($item,$oldItem)) {
        try { Restore-InstallTransactionFile $record; throw 'Single-file restore accepted changed access.' }
        catch { if ($_.Exception.Message -notlike '*File permissions changed*') { throw } }
    }
    [IO.File]::WriteAllText($last,$saved)
    try { Restore-InstallTransactionFile $item; throw 'Unchanged bytes masked a change in access.' }
    catch { if ($_.Exception.Message -notlike '*File permissions changed*') { throw } }
    [IO.File]::Move($last, "$last.edited")
    Undo-InstallTransaction $guarded
    Assert-InstallTest ((Get-Acl -LiteralPath $last).GetSecurityDescriptorSddlForm('Access') -ceq $item.accessSddl -and [IO.File]::ReadAllText($last) -ceq $saved) 'Recovery after resolving the access conflict failed.'
    [IO.File]::WriteAllText($last,'legacy edit')
    Restore-InstallTransactionFile $oldItem
    Assert-InstallTest ([IO.File]::ReadAllText($last) -ceq $saved) 'Private legacy target was not restored.'

    $logicalQuiesceMarker = Join-Path $testRoot 'legacy-watchdog-poller.disabled'
    [IO.File]::WriteAllText((Join-Path $testRoot 'devspace-watchdog.ps1'), @'
$legacyPollerDisableMarker = Join-Path $stateDir "legacy-watchdog-poller.disabled"
if (Test-Path -LiteralPath $legacyPollerDisableMarker) { exit 0 }
'@)
    $global:DevSpaceInstallerTaskDenyDisable = $true
    $quiesceTransaction = Start-InstallTransaction $testRoot @($logicalQuiesceMarker) @(Get-InstallTaskSnapshots $testRoot)
    Disable-InstallLegacyTasks $quiesceTransaction -LogicalQuiesceMarkerPath $logicalQuiesceMarker
    Assert-InstallTest ([IO.File]::Exists($logicalQuiesceMarker) -and $quiesceTransaction.disabledTasks.Count -eq 0) 'ACL-blocked legacy task did not fall back to logical quiesce.'
    Undo-InstallTransaction $quiesceTransaction
    Assert-InstallTest (-not [IO.File]::Exists($logicalQuiesceMarker)) 'Rollback did not restore the logical-quiesce marker to its original absent state.'

    [IO.File]::WriteAllText((Join-Path $testRoot 'devspace-watchdog.ps1'), @'
$disableMarker = Join-Path $PSScriptRoot 'legacy-watchdog-poller.disabled'
if ($Once -and (Test-Path -LiteralPath $disableMarker)) { exit 0 }
'@)
    $tinyQuiesceTransaction = Start-InstallTransaction $testRoot @($logicalQuiesceMarker) @(Get-InstallTaskSnapshots $testRoot)
    Disable-InstallLegacyTasks $tinyQuiesceTransaction -LogicalQuiesceMarkerPath $logicalQuiesceMarker
    Assert-InstallTest ([IO.File]::Exists($logicalQuiesceMarker) -and $tinyQuiesceTransaction.disabledTasks.Count -eq 0) 'Tiny-wrapper legacy task did not fall back to logical quiesce.'
    Undo-InstallTransaction $tinyQuiesceTransaction
    Assert-InstallTest (-not [IO.File]::Exists($logicalQuiesceMarker)) 'Tiny-wrapper rollback did not restore the logical-quiesce marker.'
    $global:DevSpaceInstallerTaskDenyDisable = $false

    [IO.File]::WriteAllText($transaction.files[0].backup, 'tampered')
    try { Undo-InstallTransaction $transaction; throw 'Corrupt backup accepted.' } catch { if ($_.Exception.Message -eq 'Corrupt backup accepted.') { throw } }
    $newTaskTransaction = Start-InstallTransaction $testRoot @() @()
    $newTaskTransaction.createdTasks = @([pscustomobject]@{name=$task.TaskName;path='\'})
    Undo-InstallTransaction $newTaskTransaction
    Assert-InstallTest ($global:DevSpaceInstallerTaskRemoved -eq 1) 'Rollback did not remove the exact newly-created task.'
    $parseErrors=$null
    $activationAst = [Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'stack-activate.ps1'), [ref]$null, [ref]$parseErrors)
    if ($parseErrors.Count) { throw $parseErrors[0].Message }
    $definition = $activationAst.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Get-StackCandidateConfiguration'}, $true)
    Invoke-Expression $definition.Extent.Text
    $candidateRoot = Join-Path $testRoot 'candidate'
    [void][IO.Directory]::CreateDirectory($candidateRoot)
    $candidateCli = Join-Path $candidateRoot 'cli.js'
    [IO.File]::WriteAllText($candidateCli, '// staged CLI')
    $candidate = [pscustomobject]@{kind='devspace';root=$candidateRoot;cliPath=$candidateCli;nodePath=$nodeExe}
    $change = Get-StackCandidateConfiguration $after $candidate
    Assert-InstallTest ($change.config.cliPath -eq $candidateCli -and $change.config.port -eq 17676 -and $change.config.capabilities.devspace.futureFlag -eq 'keep' -and $after.cliPath -eq $cli) 'Staged activation changed unrelated settings or mutated original configuration.'
    $candidate.cliPath = $cli
    try { Get-StackCandidateConfiguration $after $candidate | Out-Null; throw 'Outside candidate path accepted.' } catch { if ($_.Exception.Message -eq 'Outside candidate path accepted.') { throw } }
    & {
        $instance = Join-Path $testRoot 'restore fixture'
        $backup = Join-Path $instance 'configuration-backups\original'
        [void][IO.Directory]::CreateDirectory($backup)
        $record = @{installDir=$instance; backupPath=$backup; runName='DevSpaceWatchdogTray-0123456789ab'; installedFiles=@(); overwrittenFiles=@(); configBackups=@()}
        $entries = @(foreach ($name in @('DevSpaceNgrokWatchdog','DevSpaceNgrokWatchdogUserPoller')) {
            $argsXml = [Security.SecurityElement]::Escape(('-File "{0}\devspace-watchdog.ps1" -ConfigPath "{0}\devspace-watchdog.config.json"' -f $instance))
            $file = Join-Path $backup "$name.xml"
            [IO.File]::WriteAllText($file, "<Task><Actions><Exec><Command>powershell.exe</Command><Arguments>$argsXml</Arguments></Exec></Actions></Task>")
            @{name=$name; path='\'; xml="$name.xml"; sha256=(Get-WatchdogFileSha256 $file); enabled=$false; running=$false}
        })
        $record.legacyTasks = $entries
        $entries[1].sha256 = 'invalid'
        $json = $record | ConvertTo-Json -Depth 8
        [IO.File]::WriteAllText((Join-Path $backup 'manifest.json'), $json)
        [IO.File]::WriteAllText((Join-Path $instance 'watchdog-tray-install.json'), $json)
        [IO.File]::WriteAllText((Join-Path $instance 'devspace-watchdog-bootstrap.ps1'), 'param($Mode,$ConfigPath) throw "fixture reached bootstrap: $Mode"')
        function Get-Item { param($LiteralPath,$ErrorAction) throw [Management.Automation.ItemNotFoundException]::new('fixture has no autorun') }
        $currentTask = $null
        function Get-ScheduledTask { param($TaskName,$TaskPath,$ErrorAction) if ($currentTask) { $currentTask } }
        foreach ($script in @('restore-old-watchdog.ps1','uninstall-devspace-watchdog-tray.ps1')) {
            try { & (Join-Path $PSScriptRoot $script) -InstallDir $instance -WhatIf; throw 'Preview accepted an invalid task backup.' }
            catch { if ($_.Exception.Message -notmatch 'Legacy task backup is missing or corrupt') { throw } }
            try { & (Join-Path $PSScriptRoot $script) -InstallDir $instance -Confirm:$false; throw 'Expected invalid backup rejection.' }
            catch { if ($_.Exception.Message -notmatch 'Legacy task backup is missing or corrupt') { throw } }
        }
        $entries[1].sha256 = Get-WatchdogFileSha256 (Join-Path $backup $entries[1].xml)
        $plan = @(Get-InstallLegacyTaskRestorePlan $entries $backup $instance)
        Assert-InstallTest ($plan.Count -eq 2) 'Both task backups must pass before registering either task.'
        $calls = [Collections.Generic.List[string]]::new()
        function Register-ScheduledTask { param($TaskName,$TaskPath,$Xml,[switch]$Force,$ErrorAction) [void]$calls.Add("register $TaskName") }
        function Disable-ScheduledTask { param($TaskName,$TaskPath,$ErrorAction) [void]$calls.Add("disable $TaskName") }
        function Enable-ScheduledTask { param($TaskName,$TaskPath,$ErrorAction) [void]$calls.Add("enable $TaskName") }
        function Start-ScheduledTask { param($TaskName,$TaskPath,$ErrorAction) [void]$calls.Add("start $TaskName") }
        $currentTask = [pscustomobject]@{TaskPath='\'; Actions=@()}
        try { Restore-InstallLegacyTasks $plan $instance; throw 'Expected ownership rejection.' }
        catch { if ($_.Exception.Message -notmatch 'unknown owner') { throw } }
        Assert-InstallTest ($calls.Count -eq 0) 'A replacement task was changed during restore.'
        $single = $record.Clone()
        $single.Remove('legacyTasks')
        $single.legacyTaskName = $entries[0].name
        $single.legacyTaskWasEnabled = $true
        $single.legacyTaskXml = $entries[0].xml
        $single.legacyTaskXmlSha256 = $entries[0].sha256
        $json = $single | ConvertTo-Json -Depth 8
        [IO.File]::WriteAllText((Join-Path $backup 'manifest.json'), $json)
        [IO.File]::WriteAllText((Join-Path $instance 'watchdog-tray-install.json'), $json)
        foreach ($script in @('restore-old-watchdog.ps1','uninstall-devspace-watchdog-tray.ps1')) {
            try { & (Join-Path $PSScriptRoot $script) -InstallDir $instance -Confirm:$false; throw 'Expected ownership rejection for an older record.' }
            catch { if ($_.Exception.Message -notmatch 'unknown owner') { throw } }
        }
        $currentTask = $null
        $entries[1].enabled = $true
        $entries[1].running = $true
        Restore-InstallLegacyTaskBackups $record $backup $instance -StartPreviouslyRunning
        $expected = @("register $($entries[0].name)","disable $($entries[0].name)","register $($entries[1].name)","enable $($entries[1].name)","start $($entries[1].name)")
        Assert-InstallTest (($calls -join '|') -eq ($expected -join '|')) 'Valid task backups lost their previously recorded state.'
    }
    & {
        $instance = Join-Path $testRoot 'config restore'
        $backup = Join-Path $instance 'configuration-backups\fixture'
        [void][IO.Directory]::CreateDirectory("$backup\payload")
        $names = @('devspace-watchdog.config.json', 'config.json')
        $files = @(foreach ($name in $names) {
            [IO.File]::WriteAllText("$instance\$name", 'current')
            $source = "$backup\payload\pre-install-$name"
            [IO.File]::WriteAllText($source, 'previous')
            @{targetName=$name; backupName="pre-install-$name"; sha256=(Get-WatchdogFileSha256 $source)}
        })
        $manifest = @{configBackups=$files}
        foreach ($bad in @($files[0], @{targetName='sub\config.json';backupName='pre-install-config.json';sha256=$files[1].sha256})) {
            try { [void]@(Get-InstallConfigRestorePlan @{configBackups=@($files[0],$bad)} $backup $instance); throw 'Accepted ambiguous target.' }
            catch { if ($_.Exception.Message -notmatch 'Duplicate or unsupported') { throw } }
        }
        $lock = [IO.File]::Open("$instance\config.json",'Open','Read','Read')
        try {
            try { [void]@(Get-InstallConfigRestorePlan $manifest $backup $instance); throw 'Accepted a locked configuration.' }
            catch [IO.IOException] {}
        } finally { $lock.Dispose() }
        $plan = @(Get-InstallConfigRestorePlan $manifest $backup $instance)
        $safe = New-InstallConfigRestoreBackup $plan $instance
        $lock = [IO.File]::Open("$safe\restore-config.json",'Open','Read','Read')
        try {
            try { Restore-InstallConfigSet $plan $safe; throw 'Expected the second replacement to fail.' }
            catch { if ($_.Exception.Message -notlike '*Staged configuration unavailable: config.json.*No pending configuration replacements*') { throw } }
        } finally { $lock.Dispose() }
        Assert-InstallTest ([IO.File]::ReadAllText("$safe\failed-$($names[0])") -ceq 'previous') 'First replacement was not exercised.'
        Assert-InstallTest (-not [IO.Directory]::GetFiles($instance, '*.tmp').Length) 'Partial restore left a sibling configuration behind.'
        foreach ($item in $plan) {
            Assert-InstallTest ((Get-WatchdogFileSha256 $item.target) -eq $item.sha256) 'Partial restore left a mixed configuration.'
            Assert-InstallFileAccess $item.target $item.accessSddl
        }
        $left = "$($plan[0].target).fixture.tmp"
        [IO.File]::WriteAllText($left, 'later edit')
        $unfinished = [pscustomobject]@{item=$plan[0]; original=$null; published=$false; siblings=@($left)}
        try { Undo-InstallConfigSet @($unfinished) $safe 'staging interrupted'; throw 'Unreported restore file.' }
        catch { if ($_.Exception.Message -notmatch 'rollback needs review' -or -not $_.Exception.Message.Contains($left)) { throw } }
        Assert-InstallTest ([IO.File]::ReadAllText($left) -ceq 'later edit') 'Rollback removed an intervening edit.'
        [IO.File]::Delete($left)
        & {
            $safe = New-InstallConfigRestoreBackup $plan $instance
            $validate = ${function:Assert-InstallConfigRestoreReady}
            function Assert-InstallConfigRestoreReady($Plan, $Directory) {
                & $validate $Plan $Directory
                if ($Plan.Count -eq 1 -and $Plan[0].name -eq 'config.json') {
                    [IO.File]::WriteAllText($Plan[0].target, 'late edit')
                }
            }
            try { Restore-InstallConfigSet $plan $safe; throw 'Accepted a concurrent edit.' }
            catch { if ($_.Exception.Message -notmatch 'Review changed original') { throw } }
            Assert-InstallTest ([IO.File]::ReadAllText($plan[1].target) -ceq 'late edit') 'Lost an intervening edit.'
            Assert-InstallTest ([IO.File]::ReadAllText($plan[0].target) -ceq 'current') 'First configuration was not rolled back.'
        }
        $plan = @(Get-InstallConfigRestorePlan $manifest $backup $instance)
        # Exercise the command boundary without touching real login entries or tasks.
        $spec = Get-InstallSupervisorTaskSpec $instance
        $manifest += @{installDir=$instance; runName='DevSpaceWatchdogTray-0123456789ab'; runValue='installed'
            previousRunValue='prior'; supervisorTask=$spec.name; installedFiles=@(); overwrittenFiles=@(); legacyTasks=@()}
        [IO.File]::WriteAllText("$backup\manifest.json", ($manifest | ConvertTo-Json -Depth 5))
        $fixture = @{login='installed'; calls=@(); fail=$true; removed=$false}
        function Get-Item {
            $key = [pscustomobject]@{}
            $key | Add-Member ScriptMethod GetValue { $fixture.login }
            $key | Add-Member ScriptMethod GetValueKind { 'String' }
            $key | Add-Member ScriptMethod Dispose {}
            return $key
        }
        function Set-ItemProperty { param($LiteralPath,$Name,$Value,$ErrorAction) $fixture.login = $Value }
        function Get-ScheduledTask {
            [pscustomobject]@{TaskName=$spec.name; TaskPath='\'; State='Ready'; Triggers=@()
                Actions=@(@{Execute=$spec.executable;Arguments=$spec.arguments})
                Principal=@{UserId=$spec.user;LogonType='Interactive';RunLevel='Limited'}
                Settings=@{Enabled=$true;AllowDemandStart=$true;MultipleInstances='IgnoreNew';ExecutionTimeLimit='PT0S'}}
        }
        function Export-ScheduledTask { '<Task/>' }
        function Unregister-ScheduledTask {
            if ($fixture.fail) { throw 'fixture removal failure' }
            $fixture.removed = $true
        }
        $restore = Join-Path $PSScriptRoot 'restore-old-watchdog.ps1'
        $options = @{InstallDir=$instance; BackupPath=$backup; DoNotStartLegacyWatchdog=$true; Confirm=$false}
        $legacy = Join-Path $instance 'run-devspace-watchdog-tray-hidden.vbs'
        [IO.File]::WriteAllBytes($legacy, [byte[]]@())
        try { & $restore @options; throw 'Restore accepted a launcher without its bootstrap.' }
        catch { if ($_.Exception.Message -notlike '*bootstrap is missing*') { throw } }
        Assert-InstallTest ($fixture.login -ceq 'installed' -and -not $fixture.removed) 'Missing bootstrap changed startup.'
        [IO.File]::Delete($legacy)
        [IO.File]::WriteAllText("$instance\devspace-watchdog-bootstrap.ps1", 'param($Mode,$ConfigPath) $fixture.calls += $Mode')
        $lock = [IO.File]::Open("$instance\config.json",'Open','Read','Read')
        try {
            try { & $restore @options; throw 'Expected lock rejection before stop.' }
            catch [IO.IOException] {}
        } finally { $lock.Dispose() }
        Assert-InstallTest (-not $fixture.calls.Count -and $fixture.login -ceq 'installed' -and -not $fixture.removed) 'Lock changed startup.'
        try { & $restore @options; throw 'Ignored task removal failure.' }
        catch { if ($_.Exception.Message -notlike '*fixture removal failure*No pending*') { throw } }
        Assert-InstallTest ($fixture.login -ceq 'installed' -and -not $fixture.removed) 'Failed cleanup changed startup.'
        foreach ($item in $plan) {
            Assert-InstallTest ((Get-WatchdogFileSha256 $item.target) -eq $item.sha256) 'Cleanup failure left changed files.'
        }
        $fixture.fail = $false
        & $restore @options
        Assert-InstallTest ($fixture.login -ceq 'prior' -and $fixture.removed) 'Retry did not restore startup.'
        foreach ($item in $plan) {
            Assert-InstallTest ((Get-WatchdogFileSha256 $item.target) -eq $item.expected) 'Restore did not publish the backup.'
            Assert-InstallFileAccess $item.target $item.accessSddl
        }
    }
    Write-Host 'installer preservation, missing-only runtime reuse, task identity and rollback tests passed.'
} finally {
    Remove-Variable DevSpaceInstallerTestTask,DevSpaceInstallerTaskEnabled,DevSpaceInstallerTaskWrites,DevSpaceInstallerTaskDenyDisable,DevSpaceInstallerTaskRemoved,DevSpaceInstallerProcesses,DevSpaceInstallerFakeProcess,DevSpaceInstallerRestarts -Scope Global -ErrorAction SilentlyContinue
    $env:LOCALAPPDATA = $originalLocalAppData
    $env:NGROK_AUTHTOKEN = $originalNgrokToken
    $resolved = [IO.Path]::GetFullPath($testRoot)
    if ($resolved.StartsWith([IO.Path]::GetFullPath([IO.Path]::GetTempPath()), [StringComparison]::OrdinalIgnoreCase) -and [IO.Directory]::Exists($resolved)) { Remove-Item -LiteralPath $resolved -Recurse -Force }
}
