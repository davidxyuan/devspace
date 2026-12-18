[CmdletBinding()]
param([string]$JsoncCliPath, [string]$NodePath, [string]$LegacyCliPath)

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "watchdog-control-core.ps1")
Set-StrictMode -Version Latest

function Assert-Equal([string]$Name, $Actual, $Expected) {
    if ($Actual -ne $Expected) { throw "$Name failed.`nExpected: $Expected`nActual:   $Actual" }
}

function Assert-True([string]$Name, [bool]$Value) {
    if (-not $Value) { throw "$Name failed." }
}

function Assert-Contains([string]$Name, [string]$Text, [string]$Expected) {
    if (-not $Text.Contains($Expected)) { throw "$Name failed. Missing: $Expected" }
}

function Assert-Throws([string]$Name, [scriptblock]$Action, [string]$Pattern) {
    try { & $Action; throw "$Name did not throw." }
    catch {
        if ($_.Exception.Message -eq "$Name did not throw.") { throw }
        if ($Pattern -and $_.Exception.Message -notmatch $Pattern) { throw "$Name threw the wrong error: $($_.Exception.Message)" }
    }
}

function New-TestConfig([string]$Root) {
    return [pscustomobject][ordered]@{
        stateDir=$Root; machineSlug="alpha"; devspaceEnabled=$true; hermesEnabled=$true
        mcpRoutes=@(
            [pscustomobject]@{name="devspace_chatgpt_alpha";service="devspace";prefix="/alpha/devspace_chatgpt";targetHost="127.0.0.1";targetPort=17676},
            [pscustomobject]@{name="hermes_chatgpt_alpha";service="hermes";prefix="/alpha/hermes_chatgpt";targetHost="127.0.0.1";targetPort=14750}
        )
        port=17676; retiredPorts=@(); nodePath="C:\missing\node.exe"; cliPath="C:\missing\cli.js"
        hermesCommand="C:\missing\run-hermes.cmd"; hermesPython="C:\missing\python.exe"; hermesServer="C:\missing\server.py"; hermesWorkingDirectory="C:\missing"; hermesPort=14750
        routerPath="C:\missing\router.cjs"; routerPort=18766; publicUpstreamPort=18766
        ngrokPath="C:\missing\ngrok.exe"; manageNgrok=$true; publicBaseUrl="https://alpha.example.test/alpha/devspace_chatgpt"
        ngrokEndpointMode="AgentEndpoint"; ngrokAgentBaseUrl="https://alpha.example.test"; ngrokBinding=""; ngrokInspectorPort=4040; ngrokWebAddrSupported=$false
        mcpNameSuffix="alpha"; cloudEndpointPolicyPath=""; cloudEndpointRulePath=""
        capabilities=[pscustomobject]@{devspace=[pscustomobject]@{toolMode="full";widgets="full";skills=$true;subagents=$true};hermes=[pscustomobject]@{}}
        controlCenter=[pscustomobject]@{
            dashboardPort=18777;localProbeSeconds=5;publicProbeSeconds=45;publicProbeBackoffSeconds=@(60,120,300,900,1800);failureThreshold=2;maxRecoveryAttempts=5
            backoffSeconds=@(0,10,30,60,120);logMaxBytes=65536;historyLimit=100
            displayNames=[pscustomobject]@{devspace="Alpha DevSpace";hermes="Alpha Hermes"}
        }
    }
}

function Copy-Editable($Config) { return Copy-WatchdogObject (Get-WatchdogEditableConfig $Config) }

# Feed the production JSON decoders and service decisions without touching any installed service.
& {
    function Get-WatchdogProcessLayer {
        [pscustomobject]@{processFound=$true; listenerFound=$true; identityConflict=$false; pid=123; uptimeSeconds=90}
    }
    function Invoke-WatchdogMcpProbe {
        [pscustomobject]@{httpReachable=$true; protocolHealthy=$true; behavior="oauth_challenge"; error=""}
    }
    function Invoke-WatchdogHttpRequest {
        [pscustomobject]@{reachable=$true; status=200; body=$probeBody; error=""}
    }
    function Assert-LocalProbe([string]$serviceName, [string]$probeBody, [bool]$expected) {
        $observation = Get-WatchdogServiceHealth $serviceName (New-TestConfig 'C:\unused') @()
        Assert-True "$serviceName transport remains reachable" $observation.httpReachable
        Assert-Equal "$serviceName health for $probeBody" $observation.healthy $expected
        Assert-Equal "$serviceName protocol for $probeBody" $observation.protocolHealthy $expected
        if ($serviceName -in @('devspace','hermes')) {
            Assert-Equal "$serviceName reachable failure stays indeterminate" $observation.busyIndeterminate (-not $expected)
        }
    }
    foreach ($flag in 'true','false','"false"','"true"','1','[true]','{"status":"bad"}','null') {
        Assert-LocalProbe devspace ('{"ok":' + $flag + ',"name":"devspace"}') ($flag -eq 'true')
        Assert-LocalProbe router ('{"ok":' + $flag + ',"machine":"alpha","routes":{}}') ($flag -eq 'true')
    }
    Assert-LocalProbe devspace ' [{"ok":true,"name":"devspace"}]' $false
    Assert-LocalProbe devspace '{"ok":true,"name":["devspace"]}' $false
    Assert-LocalProbe router '{"ok":true,"machine":"alpha","routes":"missing"}' $false
    Assert-LocalProbe router '{"ok":true,"machine":["alpha"],"routes":{}}' $false
    foreach ($optional in @('', ',"connections":null', ',"connections":[{"activeRequests":0,"services":{}}]')) {
        $probeBody = '{"ok":true,"machine":"alpha","routes":{}' + $optional + '}'
        $result = Get-WatchdogServiceHealth 'router' (New-TestConfig 'C:\unused') @()
        Assert-True 'Router health is independent of optional traffic metrics' $result.healthy
        Assert-True 'Missing or malformed metrics cannot authorize an idle restart' ($null -eq $result.connections)
    }
    $probeBody = '{"ok":true,"machine":"alpha","routes":{},"connections":{"activeRequests":1,"services":{}}}'
    $result = Get-WatchdogServiceHealth 'router' (New-TestConfig 'C:\unused') @()
    Assert-Equal 'Retain active Router count even when healthy' $result.connections.activeRequests 1
    Assert-LocalProbe hermes ' {"status":"ok","server":"hermes-gpt","mcp_path":"/mcp"}' $true
    Assert-LocalProbe hermes '{"status":["ok"],"server":"hermes-gpt","mcp_path":"/mcp"}' $false
    Assert-LocalProbe hermes '{"status":"ok","server":"hermes-gpt","mcp_path":["/mcp"]}' $false
}

# A connection can succeed without ever receiving response headers.
$stalled = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
try {
    $stalled.Start()
    $response = Invoke-WatchdogHttpRequest "http://127.0.0.1:$($stalled.LocalEndpoint.Port)/" -TimeoutSeconds 2 -Local
    Assert-True "probe connected to the stalled listener" ($stalled.Pending())
    Assert-Equal "no HTTP response received" $response.reachable $false
    Assert-Contains "socket cancellation preserves the HTTP timeout" $response.error "HTTP probe timed out after 2 seconds"
} finally { $stalled.Stop() }

# Completed reads must still honor the total body deadline.
$chunkedStream = [pscustomobject]@{ remaining = 4096 }
$chunkedStream | Add-Member ScriptMethod ReadAsync {
    param($Buffer, $Offset, $Count)
    $read = if ($this.remaining -gt 0) { $this.remaining--; $Buffer[$Offset] = 120; 1 } else { 0 }
    $completion = New-Object 'System.Threading.Tasks.TaskCompletionSource[int]'
    $completion.SetResult($read)
    return $completion.Task
}
Assert-Throws "continuously ready body cannot outlive its deadline" {
    Read-WatchdogLimitedStream $chunkedStream 8192 10 | Out-Null
} 'HTTP response body timed out'
Assert-True "expired body stops before draining all chunks" ($chunkedStream.remaining -gt 0)

$body = [IO.MemoryStream]::new([Text.Encoding]::UTF8.GetBytes('{"ok":true}'))
try {
    Assert-Equal "bounded body remains intact" (Read-WatchdogLimitedStream $body 11 5000) '{"ok":true}'
    $body.Position = 0
    Assert-Throws "oversized body is rejected" { Read-WatchdogLimitedStream $body 10 5000 } 'exceeded 10 bytes'
    $body.Position = 0
    Assert-Throws "already expired body is not read" { Read-WatchdogLimitedStream $body 11 0 } 'timed out'
    Assert-Equal "expired body leaves stream position unchanged" $body.Position 0
} finally { $body.Dispose() }

$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("devspace-watchdog-control-test-" + [Guid]::NewGuid().ToString("N"))
try {
    [void][System.IO.Directory]::CreateDirectory($tempRoot)
    $configPath = Join-Path $tempRoot "devspace-watchdog.config.json"
    $devspaceConfigPath = Join-Path $tempRoot "config.json"
    $config = New-TestConfig $tempRoot
    Assert-Equal "default JSON writes return no value" (@(Write-WatchdogAtomicJson $configPath $config 30).Count) 0
    $originalHash = Get-WatchdogFileSha256 $configPath
    $writtenHash = Write-WatchdogAtomicJson $configPath $config 30 -PassThruHash
    Assert-Equal "returned hash describes the original JSON encoding" $writtenHash $originalHash
    Assert-Equal "returned hash matches the published bytes" $writtenHash (Get-WatchdogFileSha256 $configPath)
    Write-WatchdogAtomicJson $devspaceConfigPath ([pscustomobject]@{host="127.0.0.1";port=17676;allowedRoots=@($tempRoot);publicBaseUrl=$config.publicBaseUrl}) 10

    $orderedConfig = [ordered]@{alpha=7; nullValue=$null}
    Assert-Equal "ordered dictionary property lookup" (Get-WatchdogProperty $orderedConfig "alpha" 99) 7
    Assert-Equal "ordered dictionary missing property uses default" (Get-WatchdogProperty $orderedConfig "missing" 99) 99
    Assert-Equal "ordered dictionary null property uses default" (Get-WatchdogProperty $orderedConfig "nullValue" 99) 99

    $legacyHermesResponse = [pscustomobject]@{
        reachable=$true;status=405
        headers=@{"allow"="GET, POST, DELETE";"content-type"="application/json"}
        body='{"jsonrpc":"2.0","id":"server-error","error":{"code":-32600,"message":"Method Not Allowed"}}'
    }
    Assert-True "legacy Hermes MCP fingerprint is accepted" (Test-WatchdogLegacyHermesMcpFingerprint $legacyHermesResponse)
    $legacyHermesWrongStatus = Copy-WatchdogObject $legacyHermesResponse
    $legacyHermesWrongStatus.status = 404
    Assert-True "legacy Hermes MCP fingerprint rejects wrong status" (-not (Test-WatchdogLegacyHermesMcpFingerprint $legacyHermesWrongStatus))
    $legacyHermesWrongBody = Copy-WatchdogObject $legacyHermesResponse
    $legacyHermesWrongBody.body = '{"jsonrpc":"2.0","error":{"code":-32601,"message":"Method Not Found"}}'
    Assert-True "legacy Hermes MCP fingerprint rejects wrong JSON-RPC error" (-not (Test-WatchdogLegacyHermesMcpFingerprint $legacyHermesWrongBody))
    $legacyHermesWrongAllow = Copy-WatchdogObject $legacyHermesResponse
    $legacyHermesWrongAllow.headers.allow = "GET, POST"
    Assert-True "legacy Hermes MCP fingerprint rejects incomplete Allow header" (-not (Test-WatchdogLegacyHermesMcpFingerprint $legacyHermesWrongAllow))

    $settings = Get-WatchdogControlSettings $config
    Assert-Equal "default dashboard port" $settings.dashboardPort 18777
    Assert-Equal "backoff count" $settings.backoffSeconds.Count 5
    Assert-Equal "public failure backoff count" $settings.publicProbeBackoffSeconds.Count 5
    $quotaSafeDefaults = Get-WatchdogControlSettings ([pscustomobject]@{})
    Assert-Equal "quota-safe public probe default" $quotaSafeDefaults.publicProbeSeconds 21600
    Assert-Equal "public retry begins at five minutes" $quotaSafeDefaults.publicProbeBackoffSeconds[0] 300
    Assert-Equal "public retry backs off to six hours" $quotaSafeDefaults.publicProbeBackoffSeconds[-1] 21600
    $monthlyBackgroundPublicRequests = [int](2 * [Math]::Ceiling((30 * 24 * 60 * 60) / $quotaSafeDefaults.publicProbeSeconds))
    Assert-True "quota-safe public probes stay below 300 requests per 30 days" ($monthlyBackgroundPublicRequests -le 300)

    $ownerConfig = New-TestConfig $tempRoot
    $ownerConfig.capabilities.hermes = [pscustomobject]@{
        operator=$true; operatorDirect=$true; ownerMode=$true; workspaceWrite=$true
        runner=$true; allowedRoots=@($tempRoot); filesystemScope="restricted"
    }
    $ownerEnv = Get-WatchdogHermesEnvironment $ownerConfig
    Assert-True "Hermes source override is cleared when not configured" ($ownerEnv.ContainsKey('HERMES_AGENT_ROOT') -and $null -eq $ownerEnv['HERMES_AGENT_ROOT'])
    $agentSource = Join-Path $tempRoot 'managed-agent'
    [void][IO.Directory]::CreateDirectory($agentSource)
    $ownerConfig | Add-Member NoteProperty hermesAgentWorkingDirectory $agentSource
    $sourceEnv = Get-WatchdogHermesEnvironment $ownerConfig
    Assert-Equal "Hermes imports the configured Agent source" $sourceEnv['HERMES_AGENT_ROOT'] $agentSource
    Assert-Equal "Agent source does not replace user data home" $sourceEnv['HERMES_HOME'] (Join-Path $env:LOCALAPPDATA 'hermes')
    $ownerConfig.hermesAgentWorkingDirectory = 'relative-agent'
    Assert-Throws "Relative Agent source is rejected" { Get-WatchdogHermesEnvironment $ownerConfig } 'absolute.*source'
    $ownerConfig.hermesAgentWorkingDirectory = Join-Path $tempRoot 'missing-agent'
    Assert-Throws "Missing Agent source is rejected" { Get-WatchdogHermesEnvironment $ownerConfig } 'absolute.*source'
    $ownerConfig.hermesAgentWorkingDirectory = '\Windows'
    Assert-Throws "Drive-relative Agent source is rejected" { Get-WatchdogHermesEnvironment $ownerConfig } 'absolute.*source'
    Assert-Equal "Hermes owner level is explicit" $ownerEnv["HERMES_GPT_OPERATOR_LEVEL"] "owner"
    Assert-Equal "Hermes v0.10 owner activation gate is explicit" $ownerEnv["HERMES_GPT_OWNER_ACTIVE"] "1"
    Assert-Equal "Hermes owner acknowledgement is preserved" $ownerEnv["HERMES_GPT_OWNER_ACK"] "I_UNDERSTAND_THIS_CAN_MUTATE_MY_MACHINE"

    $fullScopeConfig = New-TestConfig $tempRoot
    $explicitRoot = Join-Path $tempRoot "explicit-network-root"
    $fullScopeConfig.capabilities.hermes = [pscustomobject]@{
        allowedRoots=@($explicitRoot); filesystemScope="full"
    }
    $fullScopeEnv = Get-WatchdogHermesEnvironment $fullScopeConfig
    Assert-Contains "Hermes full scope preserves explicit roots" $fullScopeEnv["HERMES_GPT_OPERATOR_ALLOWED_PATHS"] $explicitRoot

    $statePath = Join-Path $tempRoot "watchdog-tray-state.json"
    $state = New-WatchdogState $config
    Set-WatchdogDesiredState $state "hermes" "stopped_by_user"
    $state.maintenanceMode = $true
    $state.publicProbe.consecutiveFailures = 2
    $state.publicProbe.nextProbeUtc = "2026-09-05T00:30:00Z"
    $state.publicProbe.lastAttemptUtc = "2026-09-05T00:00:00Z"
    Save-WatchdogState $statePath $state
    $reloaded = Read-WatchdogState $statePath $config
    Assert-Equal "manual stop persisted" $reloaded.desired.hermes "stopped_by_user"
    Assert-Equal "maintenance persisted" $reloaded.maintenanceMode $true
    Assert-Equal "reboot-style state reload" $reloaded.recovery.hermes.phase "ManualStop"
    Assert-Equal "public probe failure count persists across Host restart" $reloaded.publicProbe.consecutiveFailures 2
    Assert-Equal "public probe next time persists across Host restart" $reloaded.publicProbe.nextProbeUtc "2026-09-05T00:30:00Z"
    $corruptStatePath = Join-Path $tempRoot "corrupt-state.json"
    Write-WatchdogAtomicText $corruptStatePath "{not-json"
    $safeState = Read-WatchdogState $corruptStatePath $config
    Assert-Equal "corrupt state pauses recovery" $safeState.maintenanceMode $true
    Assert-True "corrupt state records error" ([bool]$safeState.stateLoadError)

    $decisionState = New-WatchdogState $config
    $testSettings = Get-WatchdogControlSettings $config
    $testSettings.maxRecoveryAttempts = 2
    $testSettings.backoffSeconds = @(0,10)
    $failed = [pscustomobject]@{healthy=$false;busyIndeterminate=$false;identityConflict=$false;error="missing"}
    $now = [DateTimeOffset]::Parse("2026-08-28T00:00:00Z")
    $first = Update-WatchdogRecoveryDecision $decisionState "devspace" $failed $testSettings $now
    Assert-Equal "single failure does not restart" $first.action "None"
    Assert-Equal "first failure suspect" $first.record.phase "Suspect"
    $second = Update-WatchdogRecoveryDecision $decisionState "devspace" $failed $testSettings $now.AddSeconds(1)
    Assert-Equal "confirmed failure restarts" $second.action "Recover"
    Assert-Equal "first recovery attempt" $second.record.attemptCount 1
    Complete-WatchdogRecoveryAttempt $decisionState "devspace" ([pscustomobject]@{success=$false;error="start failed"})
    $waiting = Update-WatchdogRecoveryDecision $decisionState "devspace" $failed $testSettings $now.AddSeconds(2)
    Assert-Equal "second attempt enters backoff" $waiting.action "Wait"
    $retry = Update-WatchdogRecoveryDecision $decisionState "devspace" $failed $testSettings $now.AddSeconds(12)
    Assert-Equal "backoff permits retry" $retry.action "Recover"
    Assert-Equal "second recovery attempt" $retry.record.attemptCount 2
    $maxed = Update-WatchdogRecoveryDecision $decisionState "devspace" $failed $testSettings $now.AddSeconds(30)
    Assert-Equal "max retry stops recovery" $maxed.action "None"
    Assert-Equal "max retry fail-safe" $maxed.record.phase "RecoveryFailed"

    $manualState = New-WatchdogState $config
    Set-WatchdogDesiredState $manualState "devspace" "stopped_by_user"
    Assert-Equal "manual stop never recovers" (Update-WatchdogRecoveryDecision $manualState "devspace" $failed $testSettings $now).reason "stopped_by_user"
    $maintenanceState = New-WatchdogState $config; $maintenanceState.maintenanceMode = $true
    Assert-Equal "maintenance never recovers" (Update-WatchdogRecoveryDecision $maintenanceState "devspace" $failed $testSettings $now).reason "maintenance"
    $busy = [pscustomobject]@{healthy=$false;busyIndeterminate=$true;identityConflict=$false;httpReachable=$true;error="long MCP call"}
    Assert-Equal "busy reachable service never restarts" (Update-WatchdogRecoveryDecision (New-WatchdogState $config) "devspace" $busy $testSettings $now).reason "busy_indeterminate"
    $protectedState = New-WatchdogState $config
    $protectedBusy = [pscustomobject]@{healthy=$false;busyIndeterminate=$true;activeRequestProtected=$true;identityConflict=$false;httpReachable=$false;error="active MCP request"}
    for ($i = 1; $i -le ($testSettings.busyTransportFailureThreshold + 2); $i++) {
        $protectedDecision = Update-WatchdogRecoveryDecision $protectedState "hermes" $protectedBusy $testSettings $now.AddSeconds($i)
        Assert-Equal "active request suppresses self-recovery $i" $protectedDecision.reason "active_request"
        Assert-Equal "active request does not accumulate transport failures $i" $protectedDecision.record.consecutiveFailures 0
    }
    $protectedConflict = [pscustomobject]@{healthy=$false;busyIndeterminate=$true;activeRequestProtected=$true;identityConflict=$true;httpReachable=$false;error="wrong owner"}
    Assert-Equal "identity conflict overrides active request protection" (Update-WatchdogRecoveryDecision (New-WatchdogState $config) "hermes" $protectedConflict $testSettings $now).record.phase "RecoveryFailed"
    $hungState = New-WatchdogState $config
    $hung = [pscustomobject]@{healthy=$false;busyIndeterminate=$true;activeRequestProtected=$false;identityConflict=$false;httpReachable=$false;error="transport timeout";pid=101;processStartTicks="100"}
    for ($i = 1; $i -lt $testSettings.busyTransportFailureThreshold; $i++) {
        Assert-Equal "unreachable busy transport confirms before hung threshold $i" (Update-WatchdogRecoveryDecision $hungState "hermes" $hung $testSettings $now.AddSeconds($i)).reason "busy_indeterminate"
    }
    $hungState = Copy-WatchdogObject $hungState
    Assert-Equal "confirmed hung transport can recover after state roundtrip" (Update-WatchdogRecoveryDecision $hungState "hermes" $hung $testSettings $now.AddSeconds($testSettings.busyTransportFailureThreshold)).action "Recover"
    $timeout = $hung
    $reachable = Copy-WatchdogObject $timeout
    $reachable.httpReachable = $true
    $reused = [pscustomobject]@{healthy=$false;busyIndeterminate=$true;httpReachable=$false;pid=101;processStartTicks="200"}
    $newPid = [pscustomobject]@{healthy=$false;busyIndeterminate=$true;httpReachable=$false;pid=102;processStartTicks="100"}
    $unknown = [pscustomobject]@{healthy=$false;busyIndeterminate=$true;pid=101;processStartTicks="100"}
    $noBirth = [pscustomobject]@{healthy=$false;busyIndeterminate=$true;httpReachable=$false;pid=101}
    foreach ($boundary in "reachable","protected","conflict","unknown","noBirth","newPid","reused","missing","legacy") {
        $streak = New-WatchdogState $config
        for ($i = 1; $i -lt $testSettings.busyTransportFailureThreshold; $i++) {
            $null = Update-WatchdogRecoveryDecision $streak "hermes" $timeout $testSettings $now
        }
        $interrupt = switch ($boundary) {
            "reachable" { $reachable }
            "protected" { $protectedBusy }
            "conflict" { $protectedConflict }
            "unknown" { $unknown }
            "noBirth" { $noBirth }
        }
        if ($interrupt) {
            $paused = Update-WatchdogRecoveryDecision $streak "hermes" $interrupt $testSettings $now
            Assert-Equal "$boundary does not dispatch recovery" $paused.action "None"
        }
        if ($boundary -eq "legacy") { $streak.recovery.hermes.PSObject.Properties.Remove("failureSeries") }
        $next = switch ($boundary) {
            "newPid" { $newPid }
            "reused" { $reused }
            "missing" { $failed }
            default { $timeout }
        }
        $decision = Update-WatchdogRecoveryDecision $streak "hermes" $next $testSettings $now -DeferAttempt
        Assert-Equal "$boundary breaks the transport failure streak" $decision.action "None"
        Assert-Equal "$boundary starts a new count" $decision.record.consecutiveFailures 1
    }
    $conflict = [pscustomobject]@{healthy=$false;busyIndeterminate=$false;identityConflict=$true;error="wrong owner"}
    Assert-Equal "identity conflict fails closed" (Update-WatchdogRecoveryDecision (New-WatchdogState $config) "devspace" $conflict $testSettings $now).record.phase "RecoveryFailed"
    $healthyState = New-WatchdogState $config; $healthyState.recovery.devspace.attemptCount = 2
    $healthy = [pscustomobject]@{healthy=$true;busyIndeterminate=$false;identityConflict=$false;error=""}
    Assert-Equal "healthy state resets attempts" (Update-WatchdogRecoveryDecision $healthyState "devspace" $healthy $testSettings $now).record.attemptCount 0

    $displayInput = Copy-Editable $config; $displayInput.devspaceDisplayName = "Display Only"
    $displayValidated = ConvertTo-WatchdogEditableConfig $displayInput $config
    Assert-Equal "display name impact green" (New-WatchdogConfigImpact $config $displayValidated).level "GREEN"
    $restartInput = Copy-Editable $config; $restartInput.routerPort = 18767
    $restartValidated = ConvertTo-WatchdogEditableConfig $restartInput $config
    Assert-Equal "restart-only impact yellow" (New-WatchdogConfigImpact $config $restartValidated).level "YELLOW"
    $domainInput = Copy-Editable $config; $domainInput.publicDomain = "https://beta.example.test"
    $domainValidated = ConvertTo-WatchdogEditableConfig $domainInput $config
    $domainImpact = New-WatchdogConfigImpact $config $domainValidated
    Assert-Equal "domain impact red" $domainImpact.level "RED"
    Assert-Equal "domain requires reconnect" $domainImpact.requiresChatGptReconnect $true
    Assert-True "domain change restarts Router for public host rewrite" ($domainImpact.requiresServiceRestart -contains "router")

    $testNgrokToken = "test-ngrok-token-" + [Guid]::NewGuid().ToString("N")
    $credentialPath = Set-WatchdogNgrokCredential $config $testNgrokToken
    Assert-True "ngrok DPAPI credential file exists" ([System.IO.File]::Exists($credentialPath))
    Assert-Equal "ngrok DPAPI credential roundtrip" (Get-WatchdogNgrokCredential $config) $testNgrokToken
    $credentialText = [System.IO.File]::ReadAllText($credentialPath, [System.Text.Encoding]::UTF8)
    Assert-True "ngrok plaintext token is not stored" (-not $credentialText.Contains($testNgrokToken))
    $managedNgrokConfigPath = Ensure-WatchdogManagedNgrokConfig $config
    Assert-True "managed ngrok config exists" ([System.IO.File]::Exists($managedNgrokConfigPath))
    $managedNgrokConfigText = [System.IO.File]::ReadAllText($managedNgrokConfigPath, [System.Text.Encoding]::UTF8)
    Assert-Contains "managed ngrok config pins isolated inspector" $managedNgrokConfigText 'web_addr: "127.0.0.1:4040"'
    Assert-True "managed ngrok config contains no credential" (-not $managedNgrokConfigText.Contains($testNgrokToken) -and -not $managedNgrokConfigText.Contains("authtoken"))
    [System.IO.File]::Delete($credentialPath)
    [System.IO.File]::Delete($managedNgrokConfigPath)

    $profileTokenA = "profile-a-" + [Guid]::NewGuid().ToString("N")
    $profileTokenB = "profile-b-" + [Guid]::NewGuid().ToString("N")
    $savedA = Save-WatchdogNgrokProfile $config ([pscustomobject]@{name="Account A";endpointMode="AgentEndpoint";publicDomain="https://account-a.example.test";internalAgentEndpoint="";authToken=$profileTokenA})
    $savedB = Save-WatchdogNgrokProfile $config ([pscustomobject]@{name="Account B";endpointMode="AgentEndpoint";publicDomain="https://account-b.example.test";internalAgentEndpoint="";authToken=$profileTokenB})
    $profilePath = Get-WatchdogNgrokProfileStorePath $config
    Assert-True "ngrok profile store exists" ([System.IO.File]::Exists($profilePath))
    $profileText = [System.IO.File]::ReadAllText($profilePath, [System.Text.Encoding]::UTF8)
    Assert-True "ngrok profile A token is encrypted" (-not $profileText.Contains($profileTokenA))
    Assert-True "ngrok profile B token is encrypted" (-not $profileText.Contains($profileTokenB))
    $safeProfiles = @(Get-WatchdogNgrokProfiles $config)
    Assert-Equal "ngrok profile list count" $safeProfiles.Count 2
    Assert-True "ngrok safe profile list never exposes token" (-not ($safeProfiles[0].PSObject.Properties.Name -contains "authToken") -and -not ($safeProfiles[0].PSObject.Properties.Name -contains "protectedToken"))
    Assert-Equal "ngrok profile starts untested" $safeProfiles[0].testStatus "untested"
    Assert-Equal "ngrok profile derives DevSpace MCP URL" $safeProfiles[0].devspaceUrl "https://account-a.example.test/alpha/devspace_chatgpt/mcp"
    Assert-Equal "ngrok profile derives Hermes MCP URL" $safeProfiles[0].hermesUrl "https://account-a.example.test/alpha/hermes_chatgpt/mcp"
    Set-WatchdogNgrokProfileTestState $config $savedA.id "ready" "candidate verified"
    $testedProfile = @(Get-WatchdogNgrokProfiles $config | Where-Object { $_.id -eq $savedA.id })[0]
    Assert-Equal "ngrok profile readiness persists" $testedProfile.testStatus "ready"
    Assert-Equal "ngrok profile test detail persists" $testedProfile.testDetail "candidate verified"
    Assert-True "ngrok profile test timestamp persists" (-not [string]::IsNullOrWhiteSpace([string]$testedProfile.testedUtc))
    Assert-True "ngrok readiness metadata never exposes token" (-not ($testedProfile.PSObject.Properties.Name -contains "authToken") -and -not ($testedProfile.PSObject.Properties.Name -contains "protectedToken"))
    $resolvedProfile = Get-WatchdogNgrokProfileForSwitch $config $savedA.id
    Assert-Equal "ngrok profile decrypts selected token" $resolvedProfile.authToken $profileTokenA
    $resolvedProfile.authToken = $null
    Set-WatchdogNgrokActiveProfile $config $savedA.id
    Assert-True "ngrok active profile is marked" ([bool](@(Get-WatchdogNgrokProfiles $config | Where-Object { $_.id -eq $savedA.id })[0].active))
    $currentToken = "current-profile-" + [Guid]::NewGuid().ToString("N")
    $currentSaved = Save-WatchdogCurrentNgrokProfile $config ([pscustomobject]@{name="Current Account";authToken=$currentToken})
    $currentProfile = @(Get-WatchdogNgrokProfiles $config | Where-Object { $_.id -eq $currentSaved.id })[0]
    Assert-True "save-current marks profile active" ([bool]$currentProfile.active)
    Assert-Equal "save-current keeps explicit legacy credential untested" $currentProfile.testStatus "untested"
    Assert-Equal "save-current captures current domain" $currentProfile.publicDomain "https://alpha.example.test"
    $currentStoreText = [System.IO.File]::ReadAllText($profilePath, [System.Text.Encoding]::UTF8)
    Assert-True "save-current never stores plaintext token" (-not $currentStoreText.Contains($currentToken))
    $resolvedCurrent = Get-WatchdogNgrokProfileForSwitch $config $currentSaved.id
    Assert-Equal "save-current encrypted token roundtrip" $resolvedCurrent.authToken $currentToken
    $resolvedCurrent.authToken = $null
    $adoptedCurrent = Save-WatchdogCurrentNgrokProfile $config ([pscustomobject]@{name="Current Account";authToken=""})
    Assert-Equal "save-current reuses matching encrypted profile without plaintext token" $adoptedCurrent.id $currentSaved.id
    Assert-Equal "reused legacy current profile remains untested" (@(Get-WatchdogNgrokProfiles $config | Where-Object { $_.id -eq $currentSaved.id })[0].testStatus) "untested"
    $managedCurrentToken = "managed-current-" + [Guid]::NewGuid().ToString("N")
    [void](Set-WatchdogNgrokCredential $config $managedCurrentToken)
    $managedCurrent = Save-WatchdogCurrentNgrokProfile $config ([pscustomobject]@{name="Current Account";authToken=""})
    $managedCurrentProfile = @(Get-WatchdogNgrokProfiles $config | Where-Object { $_.id -eq $managedCurrent.id })[0]
    Assert-Equal "managed current credential is ready" $managedCurrentProfile.testStatus "ready"
    $resolvedManagedCurrent = Get-WatchdogNgrokProfileForSwitch $config $managedCurrent.id
    Assert-Equal "managed current credential replaces legacy profile token" $resolvedManagedCurrent.authToken $managedCurrentToken
    $resolvedManagedCurrent.authToken = $null
    [System.IO.File]::Delete((Get-WatchdogNgrokCredentialPath $config))
    [void](Remove-WatchdogNgrokProfile $config $savedB.id)
    Assert-Equal "ngrok profile delete" (@(Get-WatchdogNgrokProfiles $config)).Count 2
    [System.IO.File]::Delete($profilePath)

    $routeInput = Copy-Editable $config; $routeInput.devspaceRoutePath = "/alpha/new_devspace"
    Assert-Equal "route impact red" (New-WatchdogConfigImpact $config (ConvertTo-WatchdogEditableConfig $routeInput $config)).level "RED"

    $cloudInput = Copy-Editable $config
    $cloudInput.endpointMode = "CloudEndpoint"
    $cloudInput.internalAgentEndpoint = "https://alpha-devspace.internal"
    $cloud = ConvertTo-WatchdogEditableConfig $cloudInput $config
    $cloudProposed = New-WatchdogProposedConfig $config $cloud
    Assert-Equal "Cloud endpoint binding" $cloudProposed.ngrokBinding "internal"
    Assert-Equal "Cloud internal endpoint" $cloudProposed.ngrokAgentBaseUrl "https://alpha-devspace.internal"
    $policy = New-WatchdogNgrokPolicy $cloud.machineSlug $cloud.internalAgentEndpoint
    Assert-Contains "Traffic Policy machine route" $policy 'req.url.path.startsWith("/alpha/")'
    Assert-Contains "Traffic Policy OAuth authorization route" $policy '/.well-known/oauth-authorization-server/alpha/'
    Assert-Contains "Traffic Policy OAuth resource route" $policy '/.well-known/oauth-protected-resource/alpha/'
    $customCloud = Copy-WatchdogObject $cloud
    $customCloud.devspaceRoutePath = "/shared/devspace"
    $customCloud.hermesRoutePath = "/shared/hermes"
    $customPolicy = (New-WatchdogConfigImpact $config $customCloud).trafficPolicy
    Assert-Contains "Traffic Policy includes custom DevSpace route" $customPolicy 'req.url.path == "/shared/devspace"'
    Assert-Contains "Traffic Policy includes custom OAuth metadata route" $customPolicy '/.well-known/oauth-authorization-server/shared/hermes'
    $agent = Copy-Editable $config; $agent.endpointMode = "AgentEndpoint"; $agent.internalAgentEndpoint = "https://unused.example.test"
    $agentValidated = ConvertTo-WatchdogEditableConfig $agent $config
    Assert-Equal "Agent endpoint ignores stale internal origin" $agentValidated.internalAgentEndpoint "https://alpha.example.test"
    $agentProposed = New-WatchdogProposedConfig $config $agentValidated
    Assert-Equal "Agent endpoint clears binding" $agentProposed.ngrokBinding ""
    Assert-Equal "Agent endpoint uses public origin" $agentProposed.ngrokAgentBaseUrl "https://alpha.example.test"

    Assert-Throws "invalid low port" { $input=Copy-Editable $config; $input.routerPort=0; ConvertTo-WatchdogEditableConfig $input $config } "Router Port"
    Assert-Throws "invalid high port" { $input=Copy-Editable $config; $input.routerPort=65536; ConvertTo-WatchdogEditableConfig $input $config } "Router Port"
    Assert-Throws "duplicate ports" { $input=Copy-Editable $config; $input.routerPort=$input.ngrokInspectorPort; ConvertTo-WatchdogEditableConfig $input $config } "distinct"
    Assert-Throws "unsupported inspector override" { $input=Copy-Editable $config; $input.ngrokInspectorPort=14041; ConvertTo-WatchdogEditableConfig $input $config } "must remain 4040"
    Assert-Throws "domain path rejected" { $input=Copy-Editable $config; $input.publicDomain="https://evil.example/path"; ConvertTo-WatchdogEditableConfig $input $config } "path"
    Assert-Throws "domain credentials rejected" { $input=Copy-Editable $config; $input.publicDomain="https://user:pass@evil.example"; ConvertTo-WatchdogEditableConfig $input $config } "credentials"
    Assert-Throws "localhost rejected" { $input=Copy-Editable $config; $input.publicDomain="https://localhost"; ConvertTo-WatchdogEditableConfig $input $config } "invalid public host"
    Assert-Throws "unsafe route rejected" { $input=Copy-Editable $config; $input.devspaceRoutePath="/alpha/x;Stop-Process"; ConvertTo-WatchdogEditableConfig $input $config } "Route Path"
    Assert-Throws "path traversal rejected" { $input=Copy-Editable $config; $input.devspaceRoutePath="/alpha/../x"; ConvertTo-WatchdogEditableConfig $input $config } "Route Path"
    Assert-Throws "internal command injection rejected" { $input=Copy-Editable $config; $input.endpointMode="CloudEndpoint"; $input.internalAgentEndpoint='https://alpha.internal";Stop-Process'; ConvertTo-WatchdogEditableConfig $input $config } "Internal Agent Endpoint"

    $validRpc = '{"jsonrpc":"2.0","id":"devspace-watchdog-health","result":{"protocolVersion":"2025-06-18","serverInfo":{"name":"test","version":"1"}}}'
    Assert-Equal "valid MCP JSON-RPC accepted" (Test-WatchdogMcpResponse 200 $validRpc @{}).protocolHealthy $true
    Assert-Equal "arbitrary HTTP 200 rejected" (Test-WatchdogMcpResponse 200 '<html>OK</html>' @{}).protocolHealthy $false
    Assert-Equal "generic JSON-RPC error rejected" (Test-WatchdogMcpResponse 200 '{"jsonrpc":"2.0","id":1,"error":{"code":-32601,"message":"Method not found"}}' @{}).protocolHealthy $false
    Assert-Equal "OAuth MCP challenge accepted" (Test-WatchdogMcpResponse 401 "" @{"www-authenticate"='Bearer resource_metadata="https://alpha.example/.well-known/oauth-protected-resource"'}).protocolHealthy $true
    Assert-Equal "OAuth invalid_token 200 challenge accepted" (Test-WatchdogMcpResponse 200 '{"error":"invalid_token","error_description":"Missing Authorization header"}' @{"www-authenticate"='Bearer error="invalid_token", resource_metadata="https://alpha.example/.well-known/oauth-protected-resource"'}).protocolHealthy $true
    Assert-Equal "arbitrary 200 with bearer metadata rejected" (Test-WatchdogMcpResponse 200 '{"ok":true}' @{"www-authenticate"='Bearer resource_metadata="https://alpha.example/.well-known/oauth-protected-resource"'}).protocolHealthy $false
    Assert-Equal "plain 401 rejected" (Test-WatchdogMcpResponse 401 "" @{"www-authenticate"="Basic"}).protocolHealthy $false

    $expectedNode = [pscustomobject]@{Name="node.exe";ExecutablePath=$config.nodePath;CommandLine='"C:\missing\node.exe" "C:\missing\cli.js" serve'}
    Assert-Equal "DevSpace process identity accepts exact executable" (Test-WatchdogManagedProcess $expectedNode "devspace" $config) $true
    $wrongNode = Copy-WatchdogObject $expectedNode; $wrongNode.ExecutablePath = "C:\other\node.exe"
    Assert-Equal "DevSpace process identity rejects wrong executable" (Test-WatchdogManagedProcess $wrongNode "devspace" $config) $false
    $hermesUvChild = [pscustomobject]@{Name="python.exe";ExecutablePath="C:\uv\python.exe";CommandLine='"C:\uv\python.exe" "C:\missing\server.py" --http --host 127.0.0.1 --port 14750'}
    Assert-Equal "Hermes process identity accepts uv child with exact server and port" (Test-WatchdogManagedProcess $hermesUvChild "hermes" $config) $true
    $hermesWithWrongPort = [pscustomobject]@{Name="python.exe";ExecutablePath=$config.hermesPython;CommandLine='"C:\missing\python.exe" "C:\missing\server.py" --http --host 127.0.0.1 --port 114750'}
    Assert-Equal "Hermes process identity rejects partial port match" (Test-WatchdogManagedProcess $hermesWithWrongPort "hermes" $config) $false
    $agentNgrok = [pscustomobject]@{Name="ngrok.exe";ExecutablePath=$config.ngrokPath;CommandLine='"C:\missing\ngrok.exe" http http://127.0.0.1:18766 --url https://alpha.example.test'}
    Assert-Equal "Agent ngrok identity accepts full URL token" (Test-WatchdogManagedProcess $agentNgrok "ngrok" $config) $true
    $cloudIdentityConfig = Copy-WatchdogObject $config; $cloudIdentityConfig.ngrokBinding = "internal"; $cloudIdentityConfig.ngrokAgentBaseUrl = "https://alpha-devspace.internal"; $cloudIdentityConfig.ngrokWebAddrSupported = $true; $cloudIdentityConfig.ngrokInspectorPort = 4040
    $ngrokWithoutBinding = [pscustomobject]@{Name="ngrok.exe";ExecutablePath=$config.ngrokPath;CommandLine='"C:\missing\ngrok.exe" http http://127.0.0.1:18766 --url https://alpha-devspace.internal'}
    Assert-Equal "Cloud ngrok identity requires binding" (Test-WatchdogManagedProcess $ngrokWithoutBinding "ngrok" $cloudIdentityConfig) $false
    $ngrokWrongBinding = Copy-WatchdogObject $ngrokWithoutBinding; $ngrokWrongBinding.CommandLine += ' --binding not-internal'
    Assert-Equal "Cloud ngrok identity rejects partial binding match" (Test-WatchdogManagedProcess $ngrokWrongBinding "ngrok" $cloudIdentityConfig) $false
    $ngrokImplicitDefaultInspector = Copy-WatchdogObject $ngrokWithoutBinding; $ngrokImplicitDefaultInspector.CommandLine += ' --binding internal'
    Assert-Equal "Cloud ngrok identity accepts implicit default inspector port" (Test-WatchdogManagedProcess $ngrokImplicitDefaultInspector "ngrok" $cloudIdentityConfig) $true
    $cloudCustomInspectorConfig = Copy-WatchdogObject $cloudIdentityConfig; $cloudCustomInspectorConfig.ngrokInspectorPort = 14040
    Assert-Equal "Cloud ngrok identity requires explicit custom inspector port" (Test-WatchdogManagedProcess $ngrokImplicitDefaultInspector "ngrok" $cloudCustomInspectorConfig) $false
    $ngrokExplicitCustomInspector = Copy-WatchdogObject $ngrokImplicitDefaultInspector; $ngrokExplicitCustomInspector.CommandLine += ' --web-addr 127.0.0.1:14040'
    Assert-Equal "Cloud ngrok identity accepts matching explicit custom inspector port" (Test-WatchdogManagedProcess $ngrokExplicitCustomInspector "ngrok" $cloudCustomInspectorConfig) $true
    $unknownNgrokConfig = Copy-WatchdogObject $config
    $unknownNgrokConfig.PSObject.Properties.Remove("ngrokWebAddrSupported")
    Assert-Equal "unknown capability accepts default inspector" (Test-WatchdogManagedProcess $agentNgrok "ngrok" $unknownNgrokConfig) $true
    $wrongInspector = Copy-WatchdogObject $agentNgrok; $wrongInspector.CommandLine += ' --web-addr 127.0.0.1:14040'
    Assert-Equal "unknown capability does not waive inspector identity" (Test-WatchdogManagedProcess $wrongInspector "ngrok" $unknownNgrokConfig) $false
    $customEditable = Copy-Editable $unknownNgrokConfig; $customEditable.ngrokInspectorPort = 14040
    Assert-Throws "unknown capability rejects custom inspector" { ConvertTo-WatchdogEditableConfig $customEditable $unknownNgrokConfig } "support is not confirmed"
    & {
        function Start-WatchdogHiddenProcess($Executable, $Arguments) { $script:ngrokTestArguments = @($Arguments); return [pscustomobject]@{Id=123} }
        function Get-WatchdogNgrokCredential { return $null }
        $startedNgrok = Start-WatchdogManagedService "ngrok" $configPath $unknownNgrokConfig
        Assert-True "old config can start ngrok" $startedNgrok.success
        Assert-True "old config omits unsupported flag" ("--web-addr" -notin $script:ngrokTestArguments)
        $unknownNgrokConfig.ngrokInspectorPort = 14040
        Assert-True "start also rejects unconfirmed custom inspector" (-not (Start-WatchdogManagedService "ngrok" $configPath $unknownNgrokConfig).success)
        Set-WatchdogProperty $unknownNgrokConfig "ngrokWebAddrSupported" $true
        Assert-True "confirmed custom inspector starts" (Start-WatchdogManagedService "ngrok" $configPath $unknownNgrokConfig).success
        Assert-True "confirmed capability preserves custom flag" ("--web-addr" -in $script:ngrokTestArguments -and "127.0.0.1:14040" -in $script:ngrokTestArguments)
    }

    $disabledConfig = Copy-WatchdogObject $config
    $disabledConfig.devspaceEnabled = $false; $disabledConfig.hermesEnabled = $false; $disabledConfig.routerPort = 0; $disabledConfig.manageNgrok = $false
    $disabledPath = Join-Path $tempRoot "disabled-watchdog.config.json"
    Write-WatchdogAtomicJson $disabledPath $disabledConfig 30
    $disabledHealth = Get-WatchdogHealthSnapshot $disabledPath
    Assert-Equal "disabled DevSpace is not probed" $disabledHealth.services.devspace.enabled $false
    Assert-Equal "disabled ngrok is not probed" $disabledHealth.services.ngrok.enabled $false

    $optionalConfig = Copy-WatchdogObject $config
    Set-WatchdogProperty $optionalConfig "codexPath" (Join-Path $tempRoot "missing-codex.cmd")
    Set-WatchdogProperty $optionalConfig "codexSkillRoot" (Join-Path $tempRoot "missing-skills")
    Set-WatchdogProperty $optionalConfig "openCodexHome" (Join-Path $tempRoot "missing-opencodex")
    $absentTools = Get-WatchdogOptionalToolStatus $optionalConfig @()
    Assert-Equal "missing Codex stays optional" $absentTools.codex.visible $false
    Assert-Equal "missing OpenCodex stays optional" $absentTools.openCodex.visible $false

    $fakeCodex = Join-Path $tempRoot "codex.cmd"
    Write-WatchdogAtomicText $fakeCodex "@echo off`r`n"
    $skillRoot = Join-Path $tempRoot "skills"
    [void][System.IO.Directory]::CreateDirectory((Join-Path $skillRoot "codex-with-chatgpt"))
    [void][System.IO.Directory]::CreateDirectory((Join-Path $skillRoot "tyo-c2c-orchestrator"))
    Write-WatchdogAtomicText (Join-Path $skillRoot "codex-with-chatgpt\SKILL.md") "official"
    Write-WatchdogAtomicText (Join-Path $skillRoot "tyo-c2c-orchestrator\SKILL.md") "tyo"
    $fakeOpenCodex = Join-Path $tempRoot "opencodex"
    [void][System.IO.Directory]::CreateDirectory($fakeOpenCodex)
    Write-WatchdogAtomicText (Join-Path $fakeOpenCodex "opencodex-tray.ps1") "# tray"
    Write-WatchdogAtomicText (Join-Path $fakeOpenCodex "opencodex-tray.vbs") "' launcher"
    Set-WatchdogProperty $optionalConfig "codexPath" $fakeCodex
    Set-WatchdogProperty $optionalConfig "codexSkillRoot" $skillRoot
    Set-WatchdogProperty $optionalConfig "openCodexHome" $fakeOpenCodex
    $fakeProcesses = @(
        [pscustomobject]@{Name="codex.exe";CommandLine="codex.exe";SessionId=(Get-WatchdogActiveConsoleSessionId)},
        [pscustomobject]@{Name="powershell.exe";CommandLine="powershell.exe -File $fakeOpenCodex\opencodex-tray.ps1";SessionId=(Get-WatchdogActiveConsoleSessionId)}
    )
    $presentTools = Get-WatchdogOptionalToolStatus $optionalConfig $fakeProcesses
    Assert-Equal "Codex auto-detected" $presentTools.codex.visible $true
    Assert-Equal "official C2C detected" $presentTools.codex.officialC2c $true
    Assert-Equal "TYO C2C detected" $presentTools.codex.tyoC2c $true
    Assert-Equal "OpenCodex tray detected" $presentTools.openCodex.trayRunning $true
    Assert-Equal "running OpenCodex tray needs no repair" $presentTools.openCodex.repairTrayAvailable $false

    # Existing installations may have been saved with a BOM by Windows PowerShell.
    [IO.File]::WriteAllText($configPath, [IO.File]::ReadAllText($configPath), [Text.UTF8Encoding]::new($true))
    [IO.File]::WriteAllText($devspaceConfigPath, [IO.File]::ReadAllText($devspaceConfigPath), [Text.Encoding]::Unicode)
    $watchdogBeforeHash = Get-WatchdogFileSha256 $configPath
    $devspaceBeforeHash = Get-WatchdogFileSha256 $devspaceConfigPath
    $applyInput = Copy-Editable $config; $applyInput.devspaceDisplayName = "Changed Display"
    $applied = Set-WatchdogConfiguration $configPath $applyInput
    Assert-True "configuration backup created" ([System.IO.File]::Exists((Join-Path (Join-Path (Get-WatchdogBackupRoot $tempRoot) $applied.backup.id) "manifest.json")))
    Assert-Equal "configuration applied" (Get-WatchdogEditableConfig (Read-WatchdogJson $configPath)).devspaceDisplayName "Changed Display"
    Assert-True "backup listed" (@(Get-WatchdogConfigurationBackups $tempRoot).Count -ge 1)
    $manifestPath = Join-Path (Join-Path (Get-WatchdogBackupRoot $tempRoot) $applied.backup.id) "manifest.json"
    $otherBackup = Join-Path (Get-WatchdogBackupRoot $tempRoot) 'runtime-update-test'
    [void][IO.Directory]::CreateDirectory($otherBackup)
    Write-WatchdogAtomicJson (Join-Path $otherBackup 'manifest.json') @{timestamp='2026-09-10';files=@()}
    $listed = @(Get-WatchdogConfigurationBackups $tempRoot)
    Assert-Equal "only configuration snapshots are listed" $listed.Count 1
    Assert-Equal "the listed id is the configuration snapshot" $listed[0].id $applied.backup.id
    $wrong = Read-WatchdogJson $manifestPath
    $wrong.id = '20260101-000000-01234567'
    Write-WatchdogAtomicJson $manifestPath $wrong 20
    Assert-Equal "misfiled backup has no rollback action" @(Get-WatchdogConfigurationBackups $tempRoot).Count 0
    Assert-Throws "rollback checks the selected directory" { Restore-WatchdogConfigurationBackup $configPath $applied.backup.id } 'identifier'
    $wrong.id = $applied.backup.id
    $wrong.before = $null
    Write-WatchdogAtomicJson $manifestPath $wrong 20
    Assert-Equal "unknown prior state has no rollback action" @(Get-WatchdogConfigurationBackups $tempRoot).Count 0
    Assert-Throws "restore requires a known prior state" { Restore-WatchdogConfigurationBackup $configPath $applied.backup.id } 'change details'
    Assert-Equal "rejected restore makes no safety copy" @(Get-ChildItem (Get-WatchdogBackupRoot $tempRoot) -Directory).Count 2
    Write-WatchdogAtomicJson $manifestPath $applied.backup 20
    $partial = Read-WatchdogJson $manifestPath
    $partial.files = @($partial.files | Where-Object { $_.key -ne 'watchdogConfig' })
    Write-WatchdogAtomicJson $manifestPath $partial 20
    Assert-Equal "incomplete backup has no rollback action" @(Get-WatchdogConfigurationBackups $tempRoot).Count 0
    $activeWatchdogHash = Get-WatchdogFileSha256 $configPath
    $activeDevspaceHash = Get-WatchdogFileSha256 $devspaceConfigPath
    Assert-Throws "partial manifest cannot report successful restore" { Restore-WatchdogConfigurationBackup $configPath $applied.backup.id } 'exactly one watchdog configuration'
    Assert-Equal "failed restore preserves current watchdog file" (Get-WatchdogFileSha256 $configPath) $activeWatchdogHash
    Assert-Equal "failed restore preserves current DevSpace file" (Get-WatchdogFileSha256 $devspaceConfigPath) $activeDevspaceHash
    Write-WatchdogAtomicJson $manifestPath $applied.backup 20
    [void](Restore-WatchdogConfigurationBackup $configPath $applied.backup.id)
    Assert-Equal "configuration rollback restored before state" (Get-WatchdogEditableConfig (Read-WatchdogJson $configPath)).devspaceDisplayName "Alpha DevSpace"
    Assert-Equal "rollback restores UTF-8 BOM bytes" (Get-WatchdogFileSha256 $configPath) $watchdogBeforeHash
    Assert-Equal "rollback restores UTF-16 bytes" (Get-WatchdogFileSha256 $devspaceConfigPath) $devspaceBeforeHash

    $jsoncPath = Join-Path $tempRoot 'config.jsonc'
    $jsoncText = @"
{
  // User-selected route
  "configVersion": 1,
  "server": { "publicBaseUrl": "$($config.publicBaseUrl)" },
  "workspaces": { "allowedRoots": ["D:/example"] },
}
"@
    [IO.File]::WriteAllText($jsoncPath, $jsoncText)
    $jsoncHash = Get-WatchdogFileSha256 $jsoncPath
    $jsoncBackup = New-WatchdogConfigurationBackup $configPath $config (Copy-Editable $config) 'test'
    Assert-Equal "active JSONC backed up" @($jsoncBackup.files | Where-Object name -eq 'config.jsonc').Count 1
    Assert-Throws "legacy snapshot cannot restore across a runtime format change" { Restore-WatchdogConfigurationBackup $configPath $applied.backup.id } 'format'
    Assert-Equal "incompatible snapshots stay off the restore list" @(Get-WatchdogConfigurationBackups $tempRoot | Where-Object id -eq $applied.backup.id).Count 0
    Assert-Equal "incompatible restore leaves active settings intact" (Get-WatchdogFileSha256 $jsoncPath) $jsoncHash
    Assert-Throws "missing JSONC editor cannot apply a new route" { Set-WatchdogConfiguration $configPath $domainInput } 'missing'
    Assert-Equal "failed route edit leaves watchdog unchanged" (Get-WatchdogFileSha256 $configPath) $watchdogBeforeHash
    if ($LegacyCliPath) {
        if (-not $NodePath) { $NodePath = (Get-Command node.exe).Source }
        $legacyConfig = Read-WatchdogJson $configPath
        $legacyConfig.nodePath = $NodePath
        $legacyConfig.cliPath = (Resolve-Path -LiteralPath $LegacyCliPath).Path
        Assert-Throws "legacy editor cannot silently edit JSONC" { Get-WatchdogUpdatedJsoncBytes $legacyConfig $tempRoot 'https://trial.example.test' } 'could not edit'
        Assert-Equal "legacy editor leaves active settings unchanged" (Get-WatchdogFileSha256 $jsoncPath) $jsoncHash
        Assert-Equal "legacy editor writes only to staging" (Get-WatchdogFileSha256 $devspaceConfigPath) $devspaceBeforeHash
        Assert-Equal "legacy editor staging removed" @(Get-ChildItem -LiteralPath $tempRoot -Directory -Filter '.config-edit-*').Count 0
    }
    if ($JsoncCliPath) {
        if (-not $NodePath) { $NodePath = (Get-Command node.exe).Source }
        $slowEditor = Join-Path $tempRoot 'slow-editor.cjs'
        [IO.File]::WriteAllText($slowEditor, @'
const fs = require('node:fs');
const copy = require('node:path').join(process.env.DEVSPACE_CONFIG_DIR, 'config.jsonc');
fs.writeFileSync(__filename + '.started', String(process.pid));
setTimeout(() => {
  fs.mkdirSync(process.env.DEVSPACE_CONFIG_DIR, {recursive:true});
  fs.writeFileSync(copy, 'late write');
}, 3500);
'@)
        $slowConfig = @{nodePath=$NodePath;cliPath=$slowEditor}
        Assert-Throws "editor timeout" { Get-WatchdogUpdatedJsoncBytes $slowConfig $tempRoot 'https://trial.example.test' 2000 } 'did not finish'
        Assert-True "test editor started" ([IO.File]::Exists("$slowEditor.started"))
        Start-Sleep -Milliseconds 3800
        Assert-Equal "timed out editor cannot recreate staging" @(Get-ChildItem -LiteralPath $tempRoot -Directory -Filter '.config-edit-*').Count 0
        Assert-Equal "editor timeout leaves active settings unchanged" (Get-WatchdogFileSha256 $jsoncPath) $jsoncHash
        $jsoncConfig = Read-WatchdogJson $configPath
        $jsoncConfig.nodePath = $NodePath
        $jsoncConfig.cliPath = (Resolve-Path -LiteralPath $JsoncCliPath).Path
        Write-WatchdogAtomicJson $configPath $jsoncConfig
        $changed = Set-WatchdogConfiguration $configPath $domainInput
        $editedText = [IO.File]::ReadAllText($jsoncPath)
        Assert-Contains "JSONC retains user comments" $editedText '// User-selected route'
        $effective = Invoke-WithWatchdogEnvironment @{DEVSPACE_CONFIG_DIR=$tempRoot} {
            $output = & $NodePath $jsoncConfig.cliPath config get
            if ($LASTEXITCODE -ne 0) { throw 'Real runtime could not read the edited configuration.' }
            return ($output -join "`n" | ConvertFrom-Json)
        }
        Assert-Equal "runtime reads the new public route" $effective.server.publicBaseUrl $changed.config.publicBaseUrl
        Assert-Equal "runtime keeps allowed roots" $effective.workspaces.allowedRoots[0] "D:/example"
        Assert-Equal "inactive legacy settings remain byte-identical" (Get-WatchdogFileSha256 $devspaceConfigPath) $devspaceBeforeHash
        [void](Restore-WatchdogConfigurationBackup $configPath $changed.backup.id)
        Assert-Equal "JSONC restores all original bytes" (Get-WatchdogFileSha256 $jsoncPath) $jsoncHash
    }
    [IO.File]::WriteAllText($jsoncPath, 'damaged settings')
    [void](Restore-WatchdogConfigurationBackup $configPath $jsoncBackup.id)
    Assert-Equal "damaged JSONC restored byte for byte" (Get-WatchdogFileSha256 $jsoncPath) $jsoncHash
    [IO.File]::Delete($jsoncPath)

    $cloudApplyInput = Copy-Editable (Read-WatchdogJson $configPath)
    $cloudApplyInput.endpointMode = "CloudEndpoint"
    $cloudApplyInput.internalAgentEndpoint = "https://alpha-devspace.internal"
    $preexistingPolicyPath = Join-Path $tempRoot "ngrok-cloud-endpoint-alpha.policy.yml"
    Write-WatchdogAtomicText $preexistingPolicyPath "preexisting-policy`n"
    $cloudApplied = Set-WatchdogConfiguration $configPath $cloudApplyInput
    $cloudConfig = Read-WatchdogJson $configPath
    Assert-True "Cloud apply writes policy" ([System.IO.File]::Exists([string]$cloudConfig.cloudEndpointPolicyPath))
    Assert-True "Cloud apply writes merge rule" ([System.IO.File]::Exists([string]$cloudConfig.cloudEndpointRulePath))
    [void](Restore-WatchdogConfigurationBackup $configPath $cloudApplied.backup.id)
    Assert-Equal "rollback restores preexisting generated policy" ([System.IO.File]::ReadAllText([string]$cloudConfig.cloudEndpointPolicyPath, [System.Text.Encoding]::UTF8)) "preexisting-policy`n"
    Assert-True "rollback removes newly generated merge rule" (-not [System.IO.File]::Exists([string]$cloudConfig.cloudEndpointRulePath))

    $traySource = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot "devspace-watchdog-tray.ps1"), [System.Text.Encoding]::UTF8)
    $watchdogSource = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot "devspace-watchdog-legacy.ps1"), [System.Text.Encoding]::UTF8)
    $trayUiSource = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot "devspace-watchdog-tray-ui.ps1"), [System.Text.Encoding]::UTF8)
    $bootstrapSource = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot "devspace-watchdog-bootstrap.ps1"), [System.Text.Encoding]::UTF8)
    $coreSource = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot "watchdog-control-core.ps1"), [System.Text.Encoding]::UTF8)
    $dashboardSource = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot "devspace-control-center.html"), [System.Text.Encoding]::UTF8)
    $installerSource = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot "install-devspace-watchdog-tray.ps1"), [System.Text.Encoding]::UTF8)
    $launcherSource = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot "run-devspace-watchdog-tray-hidden.vbs"), [System.Text.Encoding]::UTF8)
    Assert-Contains "dashboard binds loopback" $traySource '[System.Net.IPAddress]::Loopback'
    Assert-True "dashboard does not bind all interfaces" (-not $traySource.Contains("0.0.0.0"))
    Assert-Contains "dashboard checks Origin" $traySource 'Invalid Origin header.'
    Assert-Contains "dashboard checks control token" $traySource 'x-devspace-control-token'
    Assert-Contains "dashboard exposes save-current API" $traySource '/api/ngrok/profile/save-current'
    Assert-Contains "ngrok profile preflight supports v3 agent web_addr config fallback" $coreSource 'web_addr:'
    Assert-Contains "ngrok profile preflight passes isolated config to candidate" $coreSource '"--config", $temporaryAgentConfigPath'
    Assert-Contains "ngrok profile preflight validates temporary config" $coreSource '"config", "check", "--config", $temporaryAgentConfigPath'
    Assert-Contains "ngrok profile preflight cleans temporary config" $coreSource '@($stdoutPath, $stderrPath, $temporaryAgentConfigPath)'
    Assert-Contains "managed ngrok start isolates user default config" $coreSource 'Ensure-WatchdogManagedNgrokConfig $Config'
    Assert-Contains "legacy watchdog restart isolates user default config" $watchdogSource 'Ensure-WatchdogManagedNgrokConfig $config'
    Assert-Contains "managed ngrok credential stays in environment" $coreSource '$environment["NGROK_AUTHTOKEN"] = $storedToken'
    Assert-Contains "failed switch is persisted in event history" $traySource '"account_switch_failed"'
    Assert-Contains "manual service actions reload on-disk config" $traySource 'function Refresh-ManualActionConfig'
    Assert-Contains "manual service action config reload happens before service selection" $traySource 'Refresh-ManualActionConfig'
    Assert-Contains "manual config reload rejects stateDir changes" $traySource 'Watchdog stateDir changed on disk; restart the Host before using service controls.'
    Assert-Contains "manual config reload rejects dashboard port changes" $traySource 'Dashboard port changed on disk; restart the Host before using service controls.'
    Assert-Contains "control JSON preserves empty arrays" $traySource 'ConvertTo-Json -InputObject $Value'
    Assert-Contains "dashboard bounds request body" $traySource '$contentLength -gt 65536'
    Assert-True "dashboard avoids dynamic HTML injection" (-not $dashboardSource.Contains("innerHTML"))
    Assert-Contains "dashboard has Overview" $dashboardSource 'data-tab="overview"'
    Assert-Contains "dashboard has Control" $dashboardSource 'data-tab="control"'
    Assert-Contains "dashboard has Network and MCP" $dashboardSource 'data-tab="network"'
    Assert-Contains "dashboard has ngrok Setup" $dashboardSource 'data-tab="ngrok"'
    Assert-Contains "dashboard has Setup and Update" $dashboardSource 'data-tab="setup"'
    Assert-Contains "dashboard launches bootstrap setup" $dashboardSource '/api/setup/launch'
    Assert-Contains "dashboard has Logs and Recovery" $dashboardSource 'data-tab="logs"'
    Assert-Contains "dashboard has optional tools" $dashboardSource 'id="optional-tools-panel"'
    Assert-Contains "dashboard has connection monitor" $dashboardSource 'id="connections-panel"'
    Assert-Contains "dashboard separates MCP streams" $dashboardSource '"Streams"'
    Assert-Contains "dashboard explains long-lived MCP streams" $dashboardSource 'long-lived GET /mcp streams are tracked separately'
    Assert-Contains "dashboard supports OpenCodex Tray repair" $dashboardSource '/api/optional/repair'
    Assert-Contains "dashboard exposes ngrok account switch" $dashboardSource '/api/ngrok/switch'
    Assert-Contains "dashboard exposes saved ngrok accounts" $dashboardSource 'id="ngrok-profile-form"'
    Assert-Contains "dashboard exposes save-current form" $dashboardSource 'id="ngrok-current-profile-form"'
    Assert-Contains "dashboard calls save-current endpoint" $dashboardSource '/api/ngrok/profile/save-current'
    Assert-Contains "dashboard loads saved ngrok profiles" $dashboardSource '/api/ngrok/profiles'
    Assert-Contains "dashboard switches saved ngrok profile" $dashboardSource '/api/ngrok/profile/switch'
    Assert-Contains "dashboard deletes saved ngrok profile" $dashboardSource '/api/ngrok/profile/delete'
    Assert-Contains "saved ngrok switch shows persistent progress" $dashboardSource 'button.textContent = "Switching..."'
    Assert-Contains "saved ngrok switch shows persistent failure" $dashboardSource 'Switch to ${profile.name} failed'
    Assert-Contains "dashboard has DevSpace ChatGPT connection card" $dashboardSource 'DevSpace ChatGPT Connection'
    Assert-Contains "dashboard has Hermes ChatGPT connection card" $dashboardSource 'Hermes ChatGPT Connection'
    Assert-Contains "dashboard copies current DevSpace MCP URL" $dashboardSource 'id="copy-devspace-url"'
    Assert-Contains "dashboard copies Owner Password on demand" $dashboardSource 'id="copy-devspace-owner-password"'
    Assert-Contains "dashboard supports timed Owner Password reveal" $dashboardSource 'id="reveal-devspace-owner-password"'
    Assert-Contains "dashboard calls protected Owner Password endpoint" $dashboardSource '/api/devspace/owner-password/reveal'
    Assert-True "dashboard never embeds ownerToken field" (-not $dashboardSource.Contains('ownerToken'))
    Assert-Contains "Tray reads DevSpace Owner Password only on demand" $traySource 'function Get-DevSpaceOwnerPassword'
    Assert-Contains "status exposes only Owner Password configured boolean" $traySource 'ownerPasswordConfigured = [bool](Test-DevSpaceOwnerPasswordConfigured)'
    $ownerRevealRoute = $traySource.IndexOf('if ($Request.path -eq "/api/devspace/owner-password/reveal")')
    $ownerMutationGuard = $traySource.LastIndexOf('Assert-ControlMutation $Request', $ownerRevealRoute)
    Assert-True "Owner Password endpoint is protected by localhost mutation auth" ($ownerRevealRoute -gt 0 -and $ownerMutationGuard -gt 0 -and $ownerMutationGuard -lt $ownerRevealRoute)
    Assert-Contains "dashboard keeps navigation tabs visible by wrapping" $dashboardSource 'nav { display:flex; flex-wrap:wrap;'
    Assert-Contains "dashboard uses password field for ngrok token" $dashboardSource 'name="switchAuthToken" type="password"'
    Assert-Contains "dashboard uses password field for saved profile token" $dashboardSource 'name="profileAuthToken" type="password"'
    Assert-Contains "dashboard explains DPAPI credential storage" $dashboardSource 'Windows DPAPI CurrentUser'
    Assert-Contains "dashboard converts UTC timestamps in browser system timezone" $dashboardSource 'new Intl.DateTimeFormat(undefined'
    Assert-Contains "dashboard displays local UTC offset" $dashboardSource 'timeZoneName:"shortOffset"'
    Assert-Contains "dashboard converts history timestamps" $dashboardSource 'formatSystemTime(entry.timestamp)'
    Assert-Contains "dashboard converts cleanup timestamps" $dashboardSource 'formatSystemTime(cleanup.lastCleanupAt)'
    Assert-Contains "Tray has optional tools menu" $traySource 'ToolStripMenuItem("Optional tools")'
    Assert-Contains "Tray hides optional tools when absent" $traySource '$optionalMenu.Visible = $false'
    Assert-Contains "public probes use adaptive schedule" $traySource 'function Update-PublicProbeSchedule'
    Assert-Contains "public probes support immediate event verification" $traySource 'function Request-ImmediatePublicProbe'
    Assert-Contains "public probes use backoff after failures" $traySource '$script:settings.publicProbeBackoffSeconds'
    Assert-Contains "public probe scheduler is used by health loop" $traySource 'Test-PublicProbeDue $now'
    Assert-Contains "Host startup honors persisted public schedule" $traySource 'Start-HealthRunspace -IncludePublic:(Test-PublicProbeDue ([DateTimeOffset]::UtcNow))'
    Assert-Contains "Host restart does not discard persisted public schedule" $traySource '$script:forcePublicProbe = ($script:nextPublicProbeAt -eq [DateTimeOffset]::MinValue)'
    Assert-Contains "Host restart restores last successful public status without probing" $traySource 'behavior = "persisted_success"'
    Assert-Contains "persisted public status is used only before the next scheduled probe" $traySource '[DateTimeOffset]::UtcNow -lt $script:nextPublicProbeAt'
    Assert-Contains "public probe schedule is persisted" $traySource '$record.nextProbeUtc = ConvertTo-WatchdogIso $script:nextPublicProbeAt'
    Assert-Contains "public probe timeout enters backoff" $traySource 'if ($timedOutPublic) { Update-PublicProbeSchedule $null $false }'
    # Automatic recovery/public-probe handoff is exercised by watchdog-health-responsive.test.ps1.
    Assert-Contains "automatic public verification is coalesced" $traySource 'verify_suppressed'
    Assert-Contains "automatic public verification has incident cooldown" $traySource '$cooldownSeconds = 900'
    Assert-Contains "local recovery requires process evidence" $traySource '$pidChanged -or $processRestored -or $listenerRestored'
    Assert-Contains "manual restart requests public verification" $traySource 'Request-ImmediatePublicProbe "manual_$Action`:$target"'
    Assert-Contains "Stop All requires typed confirmation" $dashboardSource 'Type STOP ALL'
    Assert-Contains "config Apply requires typed confirmation" $dashboardSource 'Type APPLY'
    Assert-Contains "rollback requires typed confirmation" $dashboardSource 'Type ROLLBACK'
    Assert-Contains "backup UI shows before state" $dashboardSource 'Before\n${JSON.stringify(backup.before'
    $scriptMatch = [regex]::Match($dashboardSource.Replace("{{CONTROL_TOKEN}}", "test-token").Replace("{{DASHBOARD_PORT}}", "18777"), '(?s)<script>(.*?)</script>')
    Assert-True "dashboard script extracted" $scriptMatch.Success
    $javascriptPath = Join-Path $tempRoot "control-center.js"
    [System.IO.File]::WriteAllText($javascriptPath, $scriptMatch.Groups[1].Value, (New-Object System.Text.UTF8Encoding($false)))
    & node.exe --check $javascriptPath
    if ($LASTEXITCODE -ne 0) { throw "dashboard JavaScript syntax validation failed." }
    Assert-Contains "launcher uses built-in Windows PowerShell" $launcherSource 'WindowsPowerShell\v1.0\powershell.exe'
    Assert-Contains "launcher delegates to bootstrap" $launcherSource 'devspace-watchdog-bootstrap.ps1'
    Assert-Contains "launcher requests hidden PowerShell window" $launcherSource '-WindowStyle Hidden'
    Assert-True "autostart launcher avoids ExecutionPolicy Bypass" (-not $launcherSource.Contains('ExecutionPolicy Bypass'))
    Assert-Contains "launcher waits for hidden bootstrap completion" $launcherSource 'shell.Run(command, 0, True)'
    Assert-Contains "installer autostart uses console-free wscript" $installerSource 'System32\wscript.exe'
    Assert-Contains "installer autostart uses batchless VBS bridge" $installerSource "//B //NoLogo"
    Assert-Contains "installer autostart delegates to hidden VBS" $installerSource "run-devspace-watchdog-tray-hidden.vbs"
    $installerDeployPrefix = $installerSource.Substring(0, $installerSource.IndexOf('$retiredFiles = @('))
    Assert-True "installer no longer deploys native launcher exe" (-not $installerDeployPrefix.Contains('devspace-watchdog-tray-launcher.exe'))
    Assert-Contains "bootstrap detects stale heartbeat" $bootstrapSource '$freshHeartbeatSeconds = 15'
    Assert-Contains "bootstrap recovers stale role" $bootstrapSource 'Recover-StaleRole'
    Assert-Contains "bootstrap detects active console session" $bootstrapSource 'WTSGetActiveConsoleSessionId'
    Assert-Contains "bootstrap launches Tray through interactive task bridge" $bootstrapSource 'Start-InteractiveWatchdogTray'
    Assert-Contains "bootstrap role task uses current interactive user" $bootstrapSource '-UserId $spec.user -LogonType Interactive -RunLevel Limited'
    Assert-Contains "bootstrap role task uses hidden conhost launcher" $bootstrapSource "$('$spec.arguments') = '--headless '"
    Assert-True "bootstrap runtime avoids ExecutionPolicy Bypass" (-not $bootstrapSource.Contains('Bypass'))
    Assert-Contains "bootstrap interactive task targets thin Tray" $bootstrapSource "Start-ScheduledWatchdogRole $('$trayScript') 'Run' $('$trayHeartbeatPath') $('$ExpectedSessionId')"
    Assert-Contains "bootstrap verifies scheduled role heartbeat session" $bootstrapSource 'Test-RoleHeartbeatFresh $HeartbeatPath $ExpectedSessionId'
    Assert-Contains "bootstrap launches child processes without a console" $bootstrapSource '$psi.CreateNoWindow = $true'
    Assert-Contains "Host has separate run mode" $traySource '"Host", "StopHost"'
    Assert-Contains "Host listener handle is non inheritable" $traySource 'SetHandleInformation($script:listener.Server.Handle, 1, 0)'
    Assert-Contains "thin Tray probes Host asynchronously" $trayUiSource 'GetStringAsync($statusUrl)'
    Assert-Contains "thin Tray maintains Host off UI thread" $trayUiSource 'Start-TrayBackgroundWorker'
    Assert-Contains "thin Tray heartbeat records Windows session" $trayUiSource 'sessionId=$SessionId'
    Assert-Contains "thin Tray stop signal crosses Windows sessions" $trayUiSource '"Global\DevSpaceWatchdogTrayUiStop-$stableHash"'
    Assert-Contains "thin Tray cross-session stop reaches every active Tray" $trayUiSource '[System.Threading.EventResetMode]::ManualReset'
    Assert-Contains "thin Tray mutex remains session-local" $trayUiSource '"Local\DevSpaceWatchdogTrayUi-$stableHash"'
    Assert-Contains "manual Host repair queues background work" $trayUiSource '$script:trayShared.RepairRequested = $true'
    Assert-Contains "Exit Tray only exits the UI" $trayUiSource '$script:trayShared.ExitRequested = $true'
    Assert-True "Exit Tray no longer persists the manual-stop flag" (-not $trayUiSource.Contains('Tray exited by user'))
    Assert-Contains "forced Host repair is Host-only" $trayUiSource '"RepairHost"'
    Assert-True "thin Tray Host repair avoids ExecutionPolicy Bypass" (-not $trayUiSource.Contains('"ExecutionPolicy", "Bypass"'))
    Assert-True "thin Tray does not host dashboard listener" (-not $trayUiSource.Contains('TcpListener'))
    Assert-Contains "Tray opens dashboard through Windows shell association" $trayUiSource '$psi.FileName = $dashboardUrl'
    Assert-Contains "Tray dashboard opener enables ShellExecute" $trayUiSource '$psi.UseShellExecute = $true'
    Assert-True "Tray no longer opens dashboard through rundll32 URL handler" (-not $trayUiSource.Contains('url.dll,FileProtocolHandler'))
    Assert-Contains "Tray child process helper still avoids ShellExecute" $trayUiSource '$psi.UseShellExecute = $false'
    Assert-Contains "Tray dashboard URL remains loopback-only" $trayUiSource '$dashboardUrl = "http://127.0.0.1:'
    Assert-Contains "installer deploys thin Tray UI" $installerSource 'devspace-watchdog-tray-ui.ps1'
    Assert-Contains "installer deploys Watchdog bootstrap" $installerSource 'devspace-watchdog-bootstrap.ps1'
    Assert-Contains "installer recognizes legacy monolithic Tray heartbeat" $installerSource 'legacyHeartbeat'
    Assert-Contains "installer validates dashboard ownership from heartbeat" $installerSource 'expectedDashboardUrl'
    Assert-Contains "bootstrap starts Host role" $bootstrapSource '"Host"'
    Assert-Contains "bootstrap gives roles time to drain before force fallback" $bootstrapSource 'AddSeconds(10)'
    Assert-Contains "bootstrap starts thin Tray role" $bootstrapSource 'devspace-watchdog-tray-ui.ps1'
    Assert-Contains "installer stops installed roles through bootstrap" $installerSource 'Invoke-InstalledWatchdogStop'
    Assert-Contains "installer starts installed roles through bootstrap" $installerSource 'Invoke-InstalledWatchdogRun'
    Assert-Contains "installer invokes bootstrap in-process" $installerSource '& $bootstrap -Mode $Mode -ConfigPath $configPath'
    Assert-True "installer does not spawn hidden PowerShell bootstrap child" (-not $installerSource.Contains('ExecutionPolicy", "Bypass"'))
    Assert-True "installer does not timeout-kill bootstrap child" (-not $installerSource.Contains('Installed Watchdog bootstrap $Mode did not finish within 10 seconds.'))
    Assert-Contains "installer transaction does not rely on VBS for normal Run" $installerSource 'Installed Watchdog bootstrap Run is missing after deployment.'
    Assert-Contains "installer retries transient file locks" $installerSource 'Copy-InstallerFileWithRetry'
    Assert-Contains "installer retires legacy interactive Tray VBS" $installerSource 'run-devspace-watchdog-tray-ui-hidden.vbs'
    Assert-Contains "installer retires native Tray launcher exe" $installerSource 'devspace-watchdog-tray-launcher.exe'
    # Scheduled launch has no Process.Start handle; query only its heartbeat PID for identity.
    $installerCim = [regex]::Matches($installerSource, 'Get-CimInstance[^\r\n]+')
    Assert-True "installer uses only targeted supervisor PID identity lookup" ($installerCim.Count -eq 1 -and $installerCim[0].Value -eq 'Get-CimInstance Win32_Process -Filter ("ProcessId=" + $supervisorHeartbeat.pid) -ErrorAction Stop')
    Assert-Contains "Hermes local health probes lightweight root endpoint first" $coreSource 'Invoke-WatchdogJsonProbe "http://127.0.0.1:$port/"'
    Assert-Contains "Hermes legacy compatibility is gated on explicit root 404" $coreSource '$healthProbe.status -eq 404'
    Assert-Contains "Hermes legacy compatibility probes FastMCP OPTIONS" $coreSource 'Invoke-WatchdogHttpRequest "http://127.0.0.1:$port/mcp" "OPTIONS"'
    Assert-Contains "Hermes legacy compatibility validates exact MCP fingerprint" $coreSource 'Test-WatchdogLegacyHermesMcpFingerprint $legacyProbe'
    Assert-Contains "Hermes local health reports modern root identity" $coreSource 'health_root=True'
    Assert-Contains "Hermes local health reports legacy MCP identity" $coreSource 'health_legacy_mcp=True'
    Assert-Contains "public MCP probes tolerate slower healthy responses" $coreSource 'Invoke-WatchdogMcpProbe $hermesUrl -TimeoutSeconds 12'
    Assert-Contains "ngrok switch diagnostics identify failing public service" $coreSource 'public MCP verification failed: status=$status; behavior=$behavior; error=$error'
    Assert-Contains "recovery executor honors decision-layer hung transport gate" $coreSource 'busyIndeterminate is intentionally not blocked here'
    Assert-True "recovery executor no longer re-blocks confirmed busy transport" (-not $coreSource.Contains('Busy or indeterminate service blocks automatic recovery.'))
    Assert-Contains "active MCP requests protect busy transport from self-recovery" $coreSource 'activeRequestProtected'
    Assert-Contains "Tray reads Router active request count" $traySource "'activeRequests'"
    Assert-Contains "Tray consumes Router long-running request count" $traySource "'longRunningRequests'"
    Assert-Contains "Tray converts Router stale request evidence into recovery health" $traySource "'routerStaleRequestConfirmed'"
    Assert-Contains "Tray stops protection once Router marks request suspect" $traySource "'suspectRequests'"
    Assert-Contains "managed launches reuse hidden console" $coreSource 'NoNewWindow = $true'
    Assert-True "installer snapshots task XML before temporary quiesce" ($installerSource.IndexOf('$legacyTaskBackups = @()') -lt $installerSource.IndexOf('Disable-ScheduledTask'))
    Assert-True "installer retains legacy task" (-not $installerSource.Contains("Unregister-ScheduledTask"))
    Assert-Contains "installer refuses unverified skip-start migration" $installerSource 'Tray migration cannot use -SkipStart'
    $stackInstallerSource = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot "install-devspace-watchdog.ps1"), [System.Text.Encoding]::UTF8)
    Assert-Contains "stack installer uses shared Hermes owner gates" $stackInstallerSource 'Get-WatchdogHermesEnvironment $settings'
    Assert-Contains "stack installer supports Tray-only mode" $stackInstallerSource '[switch]$NoLegacyPoller'
    Assert-Contains "stack installer accepts owner token via environment" $stackInstallerSource '$env:DEVSPACE_OWNER_TOKEN'
    Assert-Contains "Tray-only mode uses disable marker" $stackInstallerSource 'legacy-watchdog-poller.disabled'
    Assert-Contains "parent installer suppresses interactive Tray confirmation" $stackInstallerSource '-Confirm:$false'
    Assert-True "Tray-only migration does not unconditionally restart user-stopped services" (-not $stackInstallerSource.Contains('& (Join-Path $InstallDir "devspace-watchdog.ps1") -Once'))
    Assert-Contains "installer verifies Host owns dashboard port and returns status" $installerSource 'Test-WatchdogDashboardReady $hostHeartbeat'
    Assert-Contains "installer verifies Tray is in active console session" $installerSource 'traySessionReady'
    & {
        $installerAst = [Management.Automation.Language.Parser]::ParseInput($installerSource, [ref]$null, [ref]$null)
        $reader = $installerAst.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Read-InstallerHeartbeat'}, $true)
        . ([scriptblock]::Create($reader.Extent.Text))
        $path = Join-Path $tempRoot 'tray-readiness.json'
        $beat = @{role='tray-ui'; pid=$PID; sessionId=1; timestamp=[DateTimeOffset]::UtcNow.ToString('o'); processStartUtc=(Get-Process -Id $PID).StartTime.ToUniversalTime().ToString('o'); dashboard='http://127.0.0.1:18777/'}
        foreach ($label in @('Healthy', 'Checking', 'Host unavailable', 'Checking public MCP', 'Degraded')) {
            $beat.status = $label
            Write-WatchdogAtomicJson $path $beat
            $read = Read-InstallerHeartbeat $path
            Assert-True "installer retains $label heartbeat for process tracking" ($null -ne $read -and $read.pid -eq $PID)
            Assert-Equal "installer Tray readiness for $label" (Test-WatchdogTrayStatusReady $read.status) ($label -notin @('Checking', 'Host unavailable'))
        }
    }
    Assert-Contains "installer waits for Tray to reach Host" $installerSource 'Test-WatchdogTrayStatusReady $trayHeartbeat.status'
    Assert-Contains "OpenCodex Tray repair delegates to bootstrap bridge" $coreSource "'RepairOpenCodexTray'"
    Assert-Contains "OpenCodex Tray repair prefers native hidden launcher" $bootstrapSource 'opencodex-tray-launcher.exe'
    Assert-Contains "OpenCodex Tray repair retains VBS compatibility fallback" $bootstrapSource 'opencodex-tray.vbs'
    Assert-Contains "bootstrap supports OpenCodex repair mode" $bootstrapSource 'RepairOpenCodexTray'
    Assert-True "bootstrap does not exit parent PowerShell host" (-not $bootstrapSource.Contains('exit 0'))
    Assert-Contains "ngrok profile tokens use separate DPAPI entropy" $coreSource 'DevSpaceWatchdogNgrokProfileV1'
    Assert-Contains "ngrok profile list redacts token" $coreSource 'function Get-WatchdogNgrokProfiles'

    Write-Host "watchdog control core, persistence, recovery, impact, security, backup, Tray, and installer tests passed."
} finally {
    $resolvedTemp = [System.IO.Path]::GetFullPath($tempRoot)
    $systemTemp = [System.IO.Path]::GetFullPath([System.IO.Path]::GetTempPath())
    if ($resolvedTemp.StartsWith($systemTemp, [System.StringComparison]::OrdinalIgnoreCase) -and [System.IO.Directory]::Exists($resolvedTemp)) {
        Remove-Item -LiteralPath $resolvedTemp -Recurse -Force
    }
}
