. (Join-Path $PSScriptRoot "stack-operation.ps1")
$script:WatchdogServiceNames = @("devspace", "hermes", "router", "ngrok")
$script:WatchdogJsonReadOptions = @{}
if ((Get-Command ConvertFrom-Json).Parameters.ContainsKey('DateKind')) {
    $script:WatchdogJsonReadOptions.DateKind = 'String'
}

function Get-WatchdogProperty($Object, [string]$Name, $Default = $null) {
    if ($null -eq $Object) { return $Default }
    if ($Object -is [System.Collections.IDictionary]) {
        if (-not $Object.Contains($Name) -or $null -eq $Object[$Name]) { return $Default }
        return $Object[$Name]
    }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property -or $null -eq $property.Value) { return $Default }
    return $property.Value
}

function Set-WatchdogProperty($Object, [string]$Name, $Value) {
    if ($null -eq $Object.PSObject.Properties[$Name]) {
        $Object | Add-Member -NotePropertyName $Name -NotePropertyValue $Value
    } else {
        $Object.$Name = $Value
    }
}

function Copy-WatchdogObject($Value) {
    return ($Value | ConvertTo-Json -Depth 30 | ConvertFrom-Json @WatchdogJsonReadOptions)
}

function ConvertTo-WatchdogIso([DateTimeOffset]$Value) {
    return $Value.ToUniversalTime().ToString("o")
}

function Get-WatchdogFileSha256([string]$Path) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $stream = [System.IO.File]::Open([System.IO.Path]::GetFullPath($Path), [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
    try { return [System.BitConverter]::ToString($sha.ComputeHash($stream)).Replace("-", "") }
    finally { $stream.Dispose(); $sha.Dispose() }
}

function Protect-WatchdogText([string]$Value, [int]$MaximumLength = 500) {
    if ([string]::IsNullOrEmpty($Value)) { return "" }
    $clean = $Value -replace "[\r\n\t]+", " "
    $clean = $clean -replace '(?i)(token|secret|password|passwd|api[_-]?key|authorization)\s*[:=]\s*[^ ,;]+', '$1=[redacted]'
    if ($clean.Length -gt $MaximumLength) { return $clean.Substring(0, $MaximumLength) }
    return $clean
}

function Read-WatchdogText([string]$Path) {
    # Readers must allow atomic replacement while retaining their original file snapshot.
    for ($retryClock = $null; ; ) {
        try {
            $stream = [IO.File]::Open($Path, 'Open', 'Read', [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)
            break
        } catch [IO.IOException] {
            # ReplaceFile can briefly report file-not-found or a sharing violation even to a shared-delete reader.
            if (($_.Exception.GetBaseException().HResult -band 65535) -notin @(2, 32)) { throw }
            if (-not $retryClock) { $retryClock = [Diagnostics.Stopwatch]::StartNew(); $spin = New-Object Threading.SpinWait }
            if ($retryClock.ElapsedMilliseconds -ge 50) { throw }
            $spin.SpinOnce()
        }
    }
    try {
        $reader = New-Object IO.StreamReader($stream, [Text.Encoding]::UTF8)
        try { return $reader.ReadToEnd() } finally { $reader.Dispose() }
    } finally { $stream.Dispose() }
}

function Write-WatchdogCaptureEvent([string]$ConfigPath, [string]$Event, $Details = $null, [string]$TargetHeartbeat = '') {
    try {
        if (-not $ConfigPath) { return }
        $root = Split-Path ([IO.Path]::GetFullPath($ConfigPath)) -Parent
        $windowPath = Join-Path $root 'watchdog-diagnostics-window.json'
        if (-not [IO.File]::Exists($windowPath)) { return }
        $window = (Read-WatchdogText $windowPath) | ConvertFrom-Json
        if ([string]$window.id -notmatch '^[a-z0-9-]{1,64}$' -or [DateTimeOffset]::UtcNow -ge [DateTimeOffset]::Parse([string]$window.endUtc)) { return }
        $directory = Join-Path (Join-Path $root 'watchdog-diagnostics') $window.id
        [void][IO.Directory]::CreateDirectory($directory)
        $self = [Diagnostics.Process]::GetCurrentProcess()
        try { $start = $self.StartTime.ToUniversalTime(); $session = $self.SessionId } finally { $self.Dispose() }
        $thread = [Threading.Thread]::CurrentThread.ManagedThreadId
        $path = Join-Path $directory ("lifecycle-$PID-$($start.Ticks)-$thread.jsonl")
        # Per-process files avoid a contended logging lock; each session is bounded to 48 MiB.
        if (-not [IO.File]::Exists($path) -and [IO.Directory]::GetFiles($directory, 'lifecycle-*.jsonl').Length -ge 512) { return }
        $target = $null
        if ($TargetHeartbeat) {
            try {
                $heartbeat = (Read-WatchdogText $TargetHeartbeat) | ConvertFrom-Json
                $target = @{pid=$heartbeat.pid; processStartUtc=$heartbeat.processStartUtc; timestamp=$heartbeat.timestamp}
            } catch { $target = @{readError=(Protect-WatchdogText $_.Exception.Message)} }
        }
        $entry = @{timestamp=[DateTimeOffset]::UtcNow.ToString('o'); pid=$PID; processStartUtc=$start.ToString('o'); sessionId=$session; managedThreadId=$thread
            event=$Event; details=$Details; target=$target; callers=@(Get-PSCallStack | Select-Object -Skip 1 -First 5 | ForEach-Object { "$($_.FunctionName):$($_.ScriptLineNumber)" })}
        $bytes = [Text.Encoding]::UTF8.GetBytes(($entry | ConvertTo-Json -Depth 7 -Compress) + [Environment]::NewLine)
        $stream = [IO.File]::Open($path, 'Append', 'Write', [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)
        try { if ($stream.Length + $bytes.Length -le 98304) { $stream.Write($bytes, 0, $bytes.Length) } }
        finally { $stream.Dispose() }
    } catch { Write-Warning ('Watchdog diagnostic event unavailable: ' + (Protect-WatchdogText $_.Exception.Message)) }
}

function Write-WatchdogAtomicText([string]$Path, [string]$Text) {
    Write-WatchdogAtomicBytes $Path ([System.Text.Encoding]::UTF8.GetBytes($Text))
}

function Write-WatchdogAtomicBytes([string]$Path, [byte[]]$Bytes) {
    $fullPath = [System.IO.Path]::GetFullPath($Path)
    $directory = Split-Path -Parent $fullPath
    if (-not [System.IO.Directory]::Exists($directory)) {
        [void][System.IO.Directory]::CreateDirectory($directory)
    }
    $temporary = Join-Path $directory ("." + [System.IO.Path]::GetFileName($fullPath) + "." + [Guid]::NewGuid().ToString("N") + ".tmp")
    $replacementBackup = Join-Path $directory ("." + [System.IO.Path]::GetFileName($fullPath) + "." + [Guid]::NewGuid().ToString("N") + ".bak")
    try {
        [System.IO.File]::WriteAllBytes($temporary, $Bytes)
        if ([System.IO.File]::Exists($fullPath)) {
            [System.IO.File]::Replace($temporary, $fullPath, $replacementBackup, $true)
            if ([System.IO.File]::Exists($replacementBackup)) { [System.IO.File]::Delete($replacementBackup) }
        } else {
            [System.IO.File]::Move($temporary, $fullPath)
        }
    } catch {
        Write-WatchdogCaptureEvent $fullPath 'atomic_write_failed' @{path=$fullPath; hresult=$_.Exception.GetBaseException().HResult; error=(Protect-WatchdogText $_.Exception.Message)}
        throw
    } finally {
        if ([System.IO.File]::Exists($temporary)) { [System.IO.File]::Delete($temporary) }
        if ([System.IO.File]::Exists($replacementBackup)) { [System.IO.File]::Delete($replacementBackup) }
    }
}

function Write-WatchdogAtomicJson([string]$Path, $Value, [int]$Depth = 20, [switch]$PassThruHash) {
    $bytes = [Text.Encoding]::UTF8.GetBytes(($Value | ConvertTo-Json -Depth $Depth) + [Environment]::NewLine)
    Write-WatchdogAtomicBytes $Path $bytes
    if ($PassThruHash) {
        $sha = [Security.Cryptography.SHA256]::Create()
        try { return [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '') }
        finally { $sha.Dispose() }
    }
}

function Read-WatchdogJson([string]$Path) {
    try { return ((Read-WatchdogText ([System.IO.Path]::GetFullPath($Path))) | ConvertFrom-Json @WatchdogJsonReadOptions) }
    catch [IO.FileNotFoundException] { throw "Missing JSON file: $Path" }
}

function Get-WatchdogOrigin([string]$Value, [string]$FieldName, [switch]$RequireInternal, [switch]$AllowPath) {
    try { $uri = [Uri]$Value } catch { throw "$FieldName must be a complete HTTPS origin." }
    if (-not $uri.IsAbsoluteUri -or $uri.Scheme -ne "https" -or -not $uri.Host) {
        throw "$FieldName must be a complete HTTPS origin."
    }
    if ($uri.UserInfo -or $uri.Query -or $uri.Fragment -or (-not $AllowPath -and $uri.AbsolutePath -ne "/" -and $uri.AbsolutePath -ne "")) {
        throw "$FieldName cannot contain credentials, a path, query, or fragment."
    }
    if ($uri.Host -notmatch '^[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?$' -or $uri.Host -match '\.\.' -or
        $uri.Host -in @("localhost", "127.0.0.1", "::1")) {
        throw "$FieldName has an invalid public host."
    }
    if ($RequireInternal -and -not $uri.Host.EndsWith(".internal", [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "$FieldName must use an ngrok .internal host."
    }
    return $uri.GetLeftPart([System.UriPartial]::Authority).TrimEnd("/")
}

function Assert-WatchdogPort($Value, [string]$FieldName) {
    $portValue = 0
    if (-not [int]::TryParse([string]$Value, [ref]$portValue) -or $portValue -lt 1 -or $portValue -gt 65535) {
        throw "$FieldName must be an integer from 1 through 65535."
    }
    return $portValue
}

function Assert-WatchdogSlug([string]$Value, [string]$FieldName, [switch]$AllowEmpty) {
    $slug = ([string]$Value).Trim().ToLowerInvariant()
    if ($AllowEmpty -and -not $slug) { return "" }
    if ($slug -notmatch '^[a-z0-9]+(?:-[a-z0-9]+)*$') {
        throw "$FieldName must contain lowercase letters, digits, and single hyphens only."
    }
    return $slug
}

function Assert-WatchdogRoutePath([string]$Value, [string]$FieldName) {
    $path = ([string]$Value).Trim()
    if ($path.Length -gt 160 -or $path -notmatch '^/[a-z0-9._~-]+(?:/[a-z0-9._~-]+)*$' -or
        $path.Contains("//") -or @($path.Split("/") | Where-Object { $_ -eq ".." }).Count -gt 0) {
        throw "$FieldName must be a lowercase absolute URL path without traversal, query, fragment, or shell characters."
    }
    return $path
}

function Assert-WatchdogDisplayName([string]$Value, [string]$FieldName) {
    $name = ([string]$Value).Trim()
    if (-not $name -or $name.Length -gt 64 -or $name -match '[\x00-\x1f\x7f]') {
        throw "$FieldName must contain 1 through 64 printable characters."
    }
    return $name
}

function Get-WatchdogPrimaryRoute($Config, [string]$Service) {
    $machineSlug = [string](Get-WatchdogProperty $Config "machineSlug" "")
    $routes = @(Get-WatchdogProperty $Config "mcpRoutes" @())
    $matching = @($routes | Where-Object { [string](Get-WatchdogProperty $_ "service" "") -eq $Service })
    if ($matching.Count -eq 0) { return $null }
    $machinePrefix = "/$machineSlug/"
    $primary = @($matching | Where-Object { ([string](Get-WatchdogProperty $_ "prefix" "")).StartsWith($machinePrefix, [System.StringComparison]::OrdinalIgnoreCase) } | Select-Object -First 1)
    if ($primary.Count) { return $primary[0] }
    return $matching[0]
}

function Get-WatchdogEditableConfig($Config) {
    $publicValue = [string](Get-WatchdogProperty $Config "publicBaseUrl" "")
    $publicOrigin = Get-WatchdogOrigin $publicValue "Public Domain" -AllowPath
    $machineSlug = Assert-WatchdogSlug ([string](Get-WatchdogProperty $Config "machineSlug" "")) "Machine Slug"
    $devspaceRoute = Get-WatchdogPrimaryRoute $Config "devspace"
    $hermesRoute = Get-WatchdogPrimaryRoute $Config "hermes"
    $control = Get-WatchdogProperty $Config "controlCenter" $null
    $labels = Get-WatchdogProperty $control "displayNames" $null
    return [pscustomobject][ordered]@{
        endpointMode = [string](Get-WatchdogProperty $Config "ngrokEndpointMode" "AgentEndpoint")
        publicDomain = $publicOrigin
        internalAgentEndpoint = [string](Get-WatchdogProperty $Config "ngrokAgentBaseUrl" $publicOrigin)
        ngrokInspectorPort = [int](Get-WatchdogProperty $Config "ngrokInspectorPort" 4040)
        routerPort = [int](Get-WatchdogProperty $Config "routerPort" 8765)
        machineSlug = $machineSlug
        mcpNameSuffix = [string](Get-WatchdogProperty $Config "mcpNameSuffix" "")
        devspaceDisplayName = [string](Get-WatchdogProperty $labels "devspace" ((Get-Culture).TextInfo.ToTitleCase($machineSlug) + " DevSpace"))
        hermesDisplayName = [string](Get-WatchdogProperty $labels "hermes" ((Get-Culture).TextInfo.ToTitleCase($machineSlug) + " Hermes"))
        devspaceRoutePath = if ($devspaceRoute) { [string](Get-WatchdogProperty $devspaceRoute "prefix" "/$machineSlug/devspace_chatgpt") } else { "/$machineSlug/devspace_chatgpt" }
        hermesRoutePath = if ($hermesRoute) { [string](Get-WatchdogProperty $hermesRoute "prefix" "/$machineSlug/hermes_chatgpt") } else { "/$machineSlug/hermes_chatgpt" }
    }
}

function ConvertTo-WatchdogEditableConfig($InputObject, $CurrentConfig) {
    if ($null -eq $InputObject) { throw "Configuration input is required." }
    $endpointMode = [string](Get-WatchdogProperty $InputObject "endpointMode" "")
    if ($endpointMode -notin @("AgentEndpoint", "CloudEndpoint")) { throw "Endpoint Mode must be AgentEndpoint or CloudEndpoint." }
    $publicDomain = Get-WatchdogOrigin ([string](Get-WatchdogProperty $InputObject "publicDomain" "")) "Public Domain"
    $internal = [string](Get-WatchdogProperty $InputObject "internalAgentEndpoint" "")
    if ($endpointMode -eq "CloudEndpoint") {
        $internal = Get-WatchdogOrigin $internal "Internal Agent Endpoint" -RequireInternal
    } else {
        $internal = $publicDomain
    }
    $inspectorPort = Assert-WatchdogPort (Get-WatchdogProperty $InputObject "ngrokInspectorPort" 0) "ngrok Inspector Port"
    $routerPort = Assert-WatchdogPort (Get-WatchdogProperty $InputObject "routerPort" 0) "Router Port"
    $machineSlug = Assert-WatchdogSlug ([string](Get-WatchdogProperty $InputObject "machineSlug" "")) "Machine Slug"
    $suffix = Assert-WatchdogSlug ([string](Get-WatchdogProperty $InputObject "mcpNameSuffix" "")) "MCP Name Suffix" -AllowEmpty
    $devspaceRoute = Assert-WatchdogRoutePath ([string](Get-WatchdogProperty $InputObject "devspaceRoutePath" "")) "DevSpace Route Path"
    $hermesRoute = Assert-WatchdogRoutePath ([string](Get-WatchdogProperty $InputObject "hermesRoutePath" "")) "Hermes Route Path"
    if ($devspaceRoute -eq $hermesRoute) { throw "DevSpace and Hermes route paths must be different." }
    $devspacePort = [int](Get-WatchdogProperty $CurrentConfig "port" 0)
    $hermesPort = [int](Get-WatchdogProperty $CurrentConfig "hermesPort" 0)
    $control = Get-WatchdogProperty $CurrentConfig "controlCenter" $null
    $dashboardPort = [int](Get-WatchdogProperty $control "dashboardPort" 8777)
    if (-not [bool](Get-WatchdogProperty $CurrentConfig "ngrokWebAddrSupported" $false) -and $inspectorPort -ne 4040) {
        throw "ngrok --web-addr support is not confirmed; ngrok Inspector Port must remain 4040."
    }
    $ports = @($devspacePort, $hermesPort, $routerPort, $inspectorPort, $dashboardPort) | Where-Object { $_ -gt 0 }
    if (@($ports | Group-Object | Where-Object { $_.Count -gt 1 }).Count) {
        throw "DevSpace, Hermes, Router, ngrok Inspector, and Dashboard ports must be distinct."
    }
    return [pscustomobject][ordered]@{
        endpointMode = $endpointMode
        publicDomain = $publicDomain
        internalAgentEndpoint = $internal
        ngrokInspectorPort = $inspectorPort
        routerPort = $routerPort
        machineSlug = $machineSlug
        mcpNameSuffix = $suffix
        devspaceDisplayName = Assert-WatchdogDisplayName ([string](Get-WatchdogProperty $InputObject "devspaceDisplayName" "")) "DevSpace Display Name"
        hermesDisplayName = Assert-WatchdogDisplayName ([string](Get-WatchdogProperty $InputObject "hermesDisplayName" "")) "Hermes Display Name"
        devspaceRoutePath = $devspaceRoute
        hermesRoutePath = $hermesRoute
    }
}

function New-WatchdogNgrokRule([string]$MachineSlug, [string]$InternalUrl, [string[]]$RoutePaths = @()) {
    $machinePrefix = "/$MachineSlug/"
    $authorizationPrefix = "/.well-known/oauth-authorization-server/$MachineSlug/"
    $resourcePrefix = "/.well-known/oauth-protected-resource/$MachineSlug/"
    $clauses = @(
        "req.url.path.startsWith(`"$machinePrefix`")",
        "req.url.path.startsWith(`"$authorizationPrefix`")",
        "req.url.path.startsWith(`"$resourcePrefix`")"
    )
    foreach ($candidate in @($RoutePaths | Select-Object -Unique)) {
        $route = Assert-WatchdogRoutePath $candidate "MCP Route Path"
        if ($route.StartsWith($machinePrefix, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        foreach ($prefix in @($route, "/.well-known/oauth-authorization-server$route", "/.well-known/oauth-protected-resource$route")) {
            $clauses += "req.url.path == `"$prefix`""
            $clauses += "req.url.path.startsWith(`"$prefix/`")"
        }
    }
    $expression = $clauses -join " || "
    return @"
- name: DevSpace $MachineSlug router
  expressions:
    - $expression
  actions:
    - type: forward-internal
      config:
        url: $InternalUrl
        binding: internal
"@
}

function New-WatchdogNgrokPolicy([string]$MachineSlug, [string]$InternalUrl, [string[]]$RoutePaths = @()) {
    $rule = New-WatchdogNgrokRule $MachineSlug $InternalUrl $RoutePaths
    return "on_http_request:`n" + ($rule -replace "(?m)^", "  ")
}

function Get-WatchdogGeneratedCloudFiles($Editable, [string]$StateDir) {
    if ([string](Get-WatchdogProperty $Editable "endpointMode" "") -ne "CloudEndpoint") { return @() }
    $slug = Assert-WatchdogSlug ([string](Get-WatchdogProperty $Editable "machineSlug" "")) "Machine Slug"
    $root = [System.IO.Path]::GetFullPath($StateDir)
    return @(
        [pscustomobject]@{ key="cloudEndpointPolicyPath"; name="ngrok-cloud-endpoint-$slug.policy.yml"; path=(Join-Path $root "ngrok-cloud-endpoint-$slug.policy.yml") },
        [pscustomobject]@{ key="cloudEndpointRulePath"; name="ngrok-cloud-endpoint-$slug.rule.yml"; path=(Join-Path $root "ngrok-cloud-endpoint-$slug.rule.yml") }
    )
}

function Get-WatchdogConfiguredCloudFiles($Config, [string]$StateDir) {
    $root = [System.IO.Path]::GetFullPath($StateDir)
    $files = @()
    foreach ($field in @("cloudEndpointPolicyPath", "cloudEndpointRulePath")) {
        $candidate = [string](Get-WatchdogProperty $Config $field "")
        if (-not $candidate) { continue }
        $full = [System.IO.Path]::GetFullPath($candidate)
        $name = [System.IO.Path]::GetFileName($full)
        if ([System.IO.Path]::GetDirectoryName($full) -ne $root -or $name -notmatch '^ngrok-cloud-endpoint-[a-z0-9]+(?:-[a-z0-9]+)*\.(policy|rule)\.yml$') {
            throw "$field must name a generated ngrok policy file directly under stateDir."
        }
        $files += [pscustomobject]@{ key=$field; name=$name; path=$full }
    }
    return $files
}

function New-WatchdogProposedConfig($CurrentConfig, $Editable) {
    $proposed = Copy-WatchdogObject $CurrentConfig
    $currentEditable = Get-WatchdogEditableConfig $CurrentConfig
    Set-WatchdogProperty $proposed "machineSlug" $Editable.machineSlug
    Set-WatchdogProperty $proposed "mcpNameSuffix" $Editable.mcpNameSuffix
    Set-WatchdogProperty $proposed "routerPort" ([int]$Editable.routerPort)
    Set-WatchdogProperty $proposed "publicUpstreamPort" ([int]$Editable.routerPort)
    Set-WatchdogProperty $proposed "ngrokInspectorPort" ([int]$Editable.ngrokInspectorPort)
    Set-WatchdogProperty $proposed "ngrokEndpointMode" $Editable.endpointMode
    Set-WatchdogProperty $proposed "ngrokAgentBaseUrl" $(if ($Editable.endpointMode -eq "CloudEndpoint") { $Editable.internalAgentEndpoint } else { $Editable.publicDomain })
    Set-WatchdogProperty $proposed "ngrokBinding" $(if ($Editable.endpointMode -eq "CloudEndpoint") { "internal" } else { "" })
    Set-WatchdogProperty $proposed "publicBaseUrl" ($Editable.publicDomain.TrimEnd("/") + $Editable.devspaceRoutePath)
    $control = Get-WatchdogProperty $proposed "controlCenter" $null
    if ($null -eq $control) { $control = [pscustomobject]@{} }
    Set-WatchdogProperty $control "displayNames" ([pscustomobject][ordered]@{ devspace=$Editable.devspaceDisplayName; hermes=$Editable.hermesDisplayName })
    Set-WatchdogProperty $proposed "controlCenter" $control

    $suffixText = if ($Editable.mcpNameSuffix) { "_" + $Editable.mcpNameSuffix } else { "" }
    foreach ($route in @(Get-WatchdogProperty $proposed "mcpRoutes" @())) {
        $service = [string](Get-WatchdogProperty $route "service" "")
        $prefix = [string](Get-WatchdogProperty $route "prefix" "")
        $isPrimary = ($service -eq "devspace" -and $prefix -eq $currentEditable.devspaceRoutePath) -or
            ($service -eq "hermes" -and $prefix -eq $currentEditable.hermesRoutePath)
        if ($isPrimary -and $service -eq "devspace") {
            Set-WatchdogProperty $route "prefix" $Editable.devspaceRoutePath
            Set-WatchdogProperty $route "name" ("devspace_chatgpt" + $suffixText)
        } elseif ($isPrimary -and $service -eq "hermes") {
            Set-WatchdogProperty $route "prefix" $Editable.hermesRoutePath
            Set-WatchdogProperty $route "name" ("hermes_chatgpt" + $suffixText)
        }
    }

    $stateDirValue = [string](Get-WatchdogProperty $proposed "stateDir" "")
    if (-not $stateDirValue) { throw "Watchdog configuration has no stateDir." }
    $stateDir = [System.IO.Path]::GetFullPath($stateDirValue)
    if ($Editable.endpointMode -eq "CloudEndpoint") {
        foreach ($file in Get-WatchdogGeneratedCloudFiles $Editable $stateDir) {
            Set-WatchdogProperty $proposed $file.key $file.path
        }
    } else {
        Set-WatchdogProperty $proposed "cloudEndpointPolicyPath" ""
        Set-WatchdogProperty $proposed "cloudEndpointRulePath" ""
    }
    return $proposed
}

function New-WatchdogConfigImpact($CurrentConfig, $RequestedEditable) {
    $current = Get-WatchdogEditableConfig $CurrentConfig
    $changes = @()
    $fields = [ordered]@{
        endpointMode = "Endpoint Mode"
        publicDomain = "Public Domain"
        internalAgentEndpoint = "Internal Agent Endpoint"
        ngrokInspectorPort = "ngrok Inspector Port"
        routerPort = "Router Port"
        machineSlug = "Machine Slug"
        mcpNameSuffix = "Internal MCP Name / Suffix"
        devspaceDisplayName = "DevSpace Display Name"
        hermesDisplayName = "Hermes Display Name"
        devspaceRoutePath = "DevSpace Route Path"
        hermesRoutePath = "Hermes Route Path"
    }
    foreach ($entry in $fields.GetEnumerator()) {
        $before = [string](Get-WatchdogProperty $current $entry.Key "")
        $after = [string](Get-WatchdogProperty $RequestedEditable $entry.Key "")
        if ($before -cne $after) {
            $changes += [pscustomobject]@{ field=$entry.Key; label=$entry.Value; before=$before; after=$after }
        }
    }
    $changedFields = @($changes | ForEach-Object { $_.field })
    $redFields = @("publicDomain", "devspaceRoutePath", "hermesRoutePath")
    $displayFields = @("devspaceDisplayName", "hermesDisplayName")
    $level = if (@($changedFields | Where-Object { $_ -in $redFields }).Count) { "RED" } elseif (@($changedFields | Where-Object { $_ -notin $displayFields }).Count) { "YELLOW" } else { "GREEN" }
    $restarts = @()
    if (@($changedFields | Where-Object { $_ -in @("publicDomain", "devspaceRoutePath", "machineSlug") }).Count) { $restarts += "devspace" }
    if (@($changedFields | Where-Object { $_ -in @("publicDomain", "routerPort", "machineSlug", "mcpNameSuffix", "devspaceRoutePath", "hermesRoutePath") }).Count) { $restarts += "router" }
    if (@($changedFields | Where-Object { $_ -in @("endpointMode", "publicDomain", "internalAgentEndpoint", "ngrokInspectorPort", "routerPort", "machineSlug") }).Count) { $restarts += "ngrok" }
    $restarts = @($restarts | Select-Object -Unique)
    $dashboardAction = ($changedFields -contains "endpointMode") -or ($changedFields -contains "publicDomain") -or
        ($RequestedEditable.endpointMode -eq "CloudEndpoint" -and @($changedFields | Where-Object { $_ -in @("internalAgentEndpoint", "machineSlug", "devspaceRoutePath", "hermesRoutePath") }).Count -gt 0)
    return [pscustomobject][ordered]@{
        level = $level
        changes = $changes
        requiresServiceRestart = $restarts
        requiresNgrokDashboardAction = [bool]$dashboardAction
        requiresChatGptReconnect = ($level -eq "RED")
        oldDevSpaceUrl = $current.publicDomain.TrimEnd("/") + $current.devspaceRoutePath + "/mcp"
        newDevSpaceUrl = $RequestedEditable.publicDomain.TrimEnd("/") + $RequestedEditable.devspaceRoutePath + "/mcp"
        oldHermesUrl = $current.publicDomain.TrimEnd("/") + $current.hermesRoutePath + "/mcp"
        newHermesUrl = $RequestedEditable.publicDomain.TrimEnd("/") + $RequestedEditable.hermesRoutePath + "/mcp"
        trafficPolicy = if ($RequestedEditable.endpointMode -eq "CloudEndpoint") { New-WatchdogNgrokPolicy $RequestedEditable.machineSlug $RequestedEditable.internalAgentEndpoint @($RequestedEditable.devspaceRoutePath, $RequestedEditable.hermesRoutePath) } else { "" }
    }
}

function Get-WatchdogControlSettings($Config) {
    $control = Get-WatchdogProperty $Config "controlCenter" $null
    $settings = [pscustomobject][ordered]@{
        dashboardPort = Assert-WatchdogPort (Get-WatchdogProperty $control "dashboardPort" 8777) "Dashboard Port"
        localProbeSeconds = [int](Get-WatchdogProperty $control "localProbeSeconds" 5)
        publicProbeSeconds = [int](Get-WatchdogProperty $control "publicProbeSeconds" 21600)
        publicProbeBackoffSeconds = @(Get-WatchdogProperty $control "publicProbeBackoffSeconds" @(300,1800,7200,21600))
        failureThreshold = [int](Get-WatchdogProperty $control "failureThreshold" 2)
        busyTransportFailureThreshold = [int](Get-WatchdogProperty $control "busyTransportFailureThreshold" 12)
        maxRecoveryAttempts = [int](Get-WatchdogProperty $control "maxRecoveryAttempts" 5)
        backoffSeconds = @(Get-WatchdogProperty $control "backoffSeconds" @(0,10,30,60,120))
        logMaxBytes = [int](Get-WatchdogProperty $control "logMaxBytes" 2097152)
        historyLimit = [int](Get-WatchdogProperty $control "historyLimit" 500)
    }
    if ($settings.localProbeSeconds -lt 3 -or $settings.localProbeSeconds -gt 60) { throw "localProbeSeconds must be from 3 through 60." }
    if ($settings.publicProbeSeconds -lt 30 -or $settings.publicProbeSeconds -gt 86400) { throw "publicProbeSeconds must be from 30 through 86400." }
    $publicBackoff = @()
    foreach ($value in $settings.publicProbeBackoffSeconds) {
        $seconds = 0
        if (-not [int]::TryParse([string]$value, [ref]$seconds) -or $seconds -lt 30 -or $seconds -gt 86400) { throw "publicProbeBackoffSeconds entries must be from 30 through 86400." }
        $publicBackoff += $seconds
    }
    if ($publicBackoff.Count -eq 0) { throw "publicProbeBackoffSeconds cannot be empty." }
    for ($i = 1; $i -lt $publicBackoff.Count; $i++) {
        if ($publicBackoff[$i] -lt $publicBackoff[$i - 1]) { throw "publicProbeBackoffSeconds must be nondecreasing." }
    }
    $settings.publicProbeBackoffSeconds = $publicBackoff
    if ($settings.failureThreshold -lt 2 -or $settings.failureThreshold -gt 10) { throw "failureThreshold must be from 2 through 10." }
    if ($settings.busyTransportFailureThreshold -lt 3 -or $settings.busyTransportFailureThreshold -gt 120) { throw "busyTransportFailureThreshold must be from 3 through 120." }
    if ($settings.maxRecoveryAttempts -lt 1 -or $settings.maxRecoveryAttempts -gt 10) { throw "maxRecoveryAttempts must be from 1 through 10." }
    if ($settings.logMaxBytes -lt 65536 -or $settings.logMaxBytes -gt 16777216) { throw "logMaxBytes must be from 65536 through 16777216." }
    if ($settings.historyLimit -lt 50 -or $settings.historyLimit -gt 5000) { throw "historyLimit must be from 50 through 5000." }
    $backoff = @()
    foreach ($value in $settings.backoffSeconds) {
        $seconds = 0
        if (-not [int]::TryParse([string]$value, [ref]$seconds) -or $seconds -lt 0 -or $seconds -gt 3600) { throw "backoffSeconds entries must be from 0 through 3600." }
        $backoff += $seconds
    }
    if ($backoff.Count -eq 0) { throw "backoffSeconds cannot be empty." }
    for ($i = 1; $i -lt $backoff.Count; $i++) {
        if ($backoff[$i] -lt $backoff[$i - 1]) { throw "backoffSeconds must be nondecreasing." }
    }
    $settings.backoffSeconds = $backoff
    return $settings
}

function New-WatchdogRecoveryRecord {
    return [pscustomobject][ordered]@{
        phase = "Checking"
        consecutiveFailures = 0
        failureSeries = ""
        attemptCount = 0
        lastError = ""
        lastRecoveryUtc = $null
        nextRetryUtc = $null
        lastHealthyUtc = $null
    }
}

function New-WatchdogState($Config, [switch]$SafeMode) {
    $desired = [ordered]@{}
    $recovery = [ordered]@{}
    foreach ($service in $script:WatchdogServiceNames) {
        $desired[$service] = "running"
        $recovery[$service] = New-WatchdogRecoveryRecord
    }
    return [pscustomobject][ordered]@{
        schemaVersion = 1
        desired = [pscustomobject]$desired
        maintenanceMode = [bool]$SafeMode
        recovery = [pscustomobject]$recovery
        publicProbe = [pscustomobject][ordered]@{
            consecutiveFailures = 0
            nextProbeUtc = $null
            lastAttemptUtc = $null
            lastSuccessUtc = $null
        }
        updatedUtc = ConvertTo-WatchdogIso ([DateTimeOffset]::UtcNow)
        stateLoadError = ""
    }
}

function Repair-WatchdogState($State, $Config) {
    if ($null -eq $State) { return New-WatchdogState $Config }
    $desired = Get-WatchdogProperty $State "desired" $null
    if ($null -eq $desired) { $desired = [pscustomobject]@{}; Set-WatchdogProperty $State "desired" $desired }
    $recovery = Get-WatchdogProperty $State "recovery" $null
    if ($null -eq $recovery) { $recovery = [pscustomobject]@{}; Set-WatchdogProperty $State "recovery" $recovery }
    foreach ($service in $script:WatchdogServiceNames) {
        $value = [string](Get-WatchdogProperty $desired $service "running")
        if ($value -notin @("running", "stopped_by_user")) { throw "Invalid desired state for $service." }
        Set-WatchdogProperty $desired $service $value
        $record = Get-WatchdogProperty $recovery $service $null
        if ($null -eq $record) {
            Set-WatchdogProperty $recovery $service (New-WatchdogRecoveryRecord)
        } else {
            $template = New-WatchdogRecoveryRecord
            foreach ($property in $template.PSObject.Properties) {
                if ($null -eq $record.PSObject.Properties[$property.Name]) { Set-WatchdogProperty $record $property.Name $property.Value }
            }
            if ([int]$record.consecutiveFailures -lt 0 -or [int]$record.attemptCount -lt 0) { throw "Invalid recovery counters for $service." }
        }
    }
    $publicProbe = Get-WatchdogProperty $State "publicProbe" $null
    if ($null -eq $publicProbe) {
        $publicProbe = [pscustomobject][ordered]@{ consecutiveFailures=0; nextProbeUtc=$null; lastAttemptUtc=$null; lastSuccessUtc=$null }
        Set-WatchdogProperty $State "publicProbe" $publicProbe
    } else {
        foreach ($property in @("nextProbeUtc","lastAttemptUtc","lastSuccessUtc")) {
            if ($null -eq $publicProbe.PSObject.Properties[$property]) { Set-WatchdogProperty $publicProbe $property $null }
        }
        if ($null -eq $publicProbe.PSObject.Properties["consecutiveFailures"]) { Set-WatchdogProperty $publicProbe "consecutiveFailures" 0 }
        if ([int](Get-WatchdogProperty $publicProbe "consecutiveFailures" 0) -lt 0) { throw "Invalid public probe failure counter." }
        foreach ($property in @("nextProbeUtc","lastAttemptUtc","lastSuccessUtc")) {
            $value = [string](Get-WatchdogProperty $publicProbe $property "")
            if (-not $value) { continue }
            $parsed = [DateTimeOffset]::MinValue
            if (-not [DateTimeOffset]::TryParse($value, [ref]$parsed)) { throw "Invalid public probe timestamp: $property" }
        }
    }
    Set-WatchdogProperty $State "schemaVersion" 1
    Set-WatchdogProperty $State "maintenanceMode" ([bool](Get-WatchdogProperty $State "maintenanceMode" $false))
    Set-WatchdogProperty $State "stateLoadError" ([string](Get-WatchdogProperty $State "stateLoadError" ""))
    return $State
}

function Read-WatchdogState([string]$Path, $Config) {
    if (-not [System.IO.File]::Exists($Path)) { return New-WatchdogState $Config }
    try {
        return Repair-WatchdogState (Read-WatchdogJson $Path) $Config
    } catch {
        $safe = New-WatchdogState $Config -SafeMode
        $safe.stateLoadError = Protect-WatchdogText $_.Exception.Message
        return $safe
    }
}

function Save-WatchdogState([string]$Path, $State) {
    $State.updatedUtc = ConvertTo-WatchdogIso ([DateTimeOffset]::UtcNow)
    Write-WatchdogAtomicJson $Path $State 20
}

function Set-WatchdogDesiredState($State, [string]$Service, [string]$Desired) {
    if ($Service -notin $script:WatchdogServiceNames) { throw "Unknown service: $Service" }
    if ($Desired -notin @("running", "stopped_by_user")) { throw "Invalid desired state: $Desired" }
    Set-WatchdogProperty $State.desired $Service $Desired
    if ($Desired -eq "running") {
        Set-WatchdogProperty $State.recovery $Service (New-WatchdogRecoveryRecord)
    } else {
        $record = Get-WatchdogProperty $State.recovery $Service (New-WatchdogRecoveryRecord)
        $record.phase = "ManualStop"
        $record.nextRetryUtc = $null
        Set-WatchdogProperty $State.recovery $Service $record
    }
}

function Reset-WatchdogRecoveryForRetry($State, [string]$Service) {
    if ($Service -notin $script:WatchdogServiceNames) { throw "Unknown service: $Service" }
    Set-WatchdogProperty $State.desired $Service "running"
    Set-WatchdogProperty $State.recovery $Service (New-WatchdogRecoveryRecord)
}

function Register-WatchdogRecoveryAttempt($Record, [DateTimeOffset]$Now) {
    $Record.attemptCount = [int]$Record.attemptCount + 1
    $Record.phase = "Recovering"
    $Record.lastRecoveryUtc = ConvertTo-WatchdogIso $Now
    $Record.nextRetryUtc = $null
}

function Update-WatchdogRecoveryDecision($State, [string]$Service, $Health, $Settings, [DateTimeOffset]$Now = [DateTimeOffset]::UtcNow, [switch]$DeferAttempt) {
    $record = Get-WatchdogProperty $State.recovery $Service $null
    if ($null -eq $record) { $record = New-WatchdogRecoveryRecord; Set-WatchdogProperty $State.recovery $Service $record }
    $desired = [string](Get-WatchdogProperty $State.desired $Service "running")
    # Only consecutive failures of the same kind count. Older persisted records
    # have no series, so their mixed failure counts cannot authorize recovery.
    $previousSeries = [string](Get-WatchdogProperty $record "failureSeries" "")
    $previousCount = [int]$record.consecutiveFailures
    Set-WatchdogProperty $record "failureSeries" ""
    $record.consecutiveFailures = 0
    if ($desired -eq "stopped_by_user") {
        $record.phase = "ManualStop"; $record.nextRetryUtc = $null
        return [pscustomobject]@{ action="None"; reason="stopped_by_user"; record=$record }
    }
    if ([bool]$State.maintenanceMode) {
        $record.phase = "Maintenance"; $record.nextRetryUtc = $null
        return [pscustomobject]@{ action="None"; reason="maintenance"; record=$record }
    }
    if ([bool](Get-WatchdogProperty $Health "healthy" $false)) {
        $record.phase = "Healthy"
        $record.attemptCount = 0
        $record.lastError = ""
        $record.nextRetryUtc = $null
        $record.lastHealthyUtc = ConvertTo-WatchdogIso $Now
        return [pscustomobject]@{ action="None"; reason="healthy"; record=$record }
    }
    $record.lastError = Protect-WatchdogText ([string](Get-WatchdogProperty $Health "error" "health check failed"))
    if ([bool](Get-WatchdogProperty $Health "identityConflict" $false)) {
        $record.phase = "RecoveryFailed"; $record.nextRetryUtc = $null
        return [pscustomobject]@{ action="None"; reason="identity_conflict"; record=$record }
    }
    if ([bool](Get-WatchdogProperty $Health "busyIndeterminate" $false) -and [bool](Get-WatchdogProperty $Health "activeRequestProtected" $false)) {
        $record.phase = "Busy"
        $record.nextRetryUtc = $null
        return [pscustomobject]@{ action="None"; reason="active_request"; record=$record }
    }
    $busy = [bool](Get-WatchdogProperty $Health "busyIndeterminate" $false)
    if ($busy) {
        $series = Get-WatchdogTransportIdentity $Health
        if ($series -and $false.Equals((Get-WatchdogProperty $Health "httpReachable" $null))) {
            $record.failureSeries = $series
        }
    } else {
        $record.failureSeries = "service"
    }
    if ($record.failureSeries) {
        $record.consecutiveFailures = if ($previousSeries -ceq $record.failureSeries) { $previousCount + 1 } else { 1 }
    }
    if ($busy -and $record.consecutiveFailures -lt [int]$Settings.busyTransportFailureThreshold) {
        $record.phase = "Confirming"; $record.nextRetryUtc = $null
        return [pscustomobject]@{ action="None"; reason="busy_indeterminate"; record=$record }
    }
    if ([int]$record.consecutiveFailures -lt [int]$Settings.failureThreshold) {
        $record.phase = if ([int]$record.consecutiveFailures -eq 1) { "Suspect" } else { "Confirming" }
        return [pscustomobject]@{ action="None"; reason="confirming"; record=$record }
    }
    if ([int]$record.attemptCount -ge [int]$Settings.maxRecoveryAttempts) {
        $record.phase = "RecoveryFailed"; $record.nextRetryUtc = $null
        return [pscustomobject]@{ action="None"; reason="max_retry"; record=$record }
    }
    if ($record.nextRetryUtc) {
        $next = [DateTimeOffset]::Parse([string]$record.nextRetryUtc)
        if ($Now -lt $next) {
            $record.phase = "Confirming"
            return [pscustomobject]@{ action="Wait"; reason="backoff"; record=$record }
        }
    } else {
        $index = [Math]::Min([int]$record.attemptCount, $Settings.backoffSeconds.Count - 1)
        $delay = [int]$Settings.backoffSeconds[$index]
        $record.nextRetryUtc = ConvertTo-WatchdogIso $Now.AddSeconds($delay)
        if ($delay -gt 0) {
            $record.phase = "Confirming"
            return [pscustomobject]@{ action="Wait"; reason="backoff"; record=$record }
        }
    }
    if (-not $DeferAttempt) { Register-WatchdogRecoveryAttempt $record $Now }
    return [pscustomobject]@{ action="Recover"; reason="confirmed_failure"; record=$record }
}

function Complete-WatchdogRecoveryAttempt($State, [string]$Service, $Result) {
    $record = Get-WatchdogProperty $State.recovery $Service (New-WatchdogRecoveryRecord)
    if (-not [bool](Get-WatchdogProperty $Result "success" $false)) {
        $record.lastError = Protect-WatchdogText ([string](Get-WatchdogProperty $Result "error" "recovery dispatch failed"))
    }
    Set-WatchdogProperty $State.recovery $Service $record
}

function Write-WatchdogEvent([string]$StateDir, $Config, [string]$Service, [string]$Event, [string]$Cause, [string]$Action, [string]$Result) {
    $settings = Get-WatchdogControlSettings $Config
    $path = Join-Path $StateDir "watchdog-tray-events.jsonl"
    if ([System.IO.File]::Exists($path) -and (Get-Item -LiteralPath $path).Length -ge $settings.logMaxBytes) {
        $rotated = "$path.1"
        if ([System.IO.File]::Exists($rotated)) { [System.IO.File]::Delete($rotated) }
        [System.IO.File]::Move($path, $rotated)
    }
    $entry = [pscustomobject][ordered]@{
        timestamp = ConvertTo-WatchdogIso ([DateTimeOffset]::UtcNow)
        service = $Service
        event = $Event
        cause = Protect-WatchdogText $Cause
        action = Protect-WatchdogText $Action
        result = Protect-WatchdogText $Result
    }
    $line = ($entry | ConvertTo-Json -Compress) + [Environment]::NewLine
    $encoding = New-Object System.Text.UTF8Encoding($false)
    $stream = [System.IO.File]::Open($path, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write, [System.IO.FileShare]::ReadWrite)
    try {
        $writer = New-Object System.IO.StreamWriter($stream, $encoding)
        try { $writer.Write($line) } finally { $writer.Dispose() }
    } finally { $stream.Dispose() }
}

function Get-WatchdogEventHistory([string]$StateDir, $Config, [int]$Limit = 0) {
    $settings = Get-WatchdogControlSettings $Config
    if ($Limit -le 0 -or $Limit -gt $settings.historyLimit) { $Limit = $settings.historyLimit }
    $entries = @()
    foreach ($path in @((Join-Path $StateDir "watchdog-tray-events.jsonl.1"), (Join-Path $StateDir "watchdog-tray-events.jsonl"))) {
        if (-not [System.IO.File]::Exists($path)) { continue }
        foreach ($line in [System.IO.File]::ReadAllLines($path)) {
            if (-not $line) { continue }
            try { $entries += ($line | ConvertFrom-Json) } catch { }
        }
    }
    return @($entries | Select-Object -Last $Limit | Sort-Object timestamp -Descending)
}

function Get-WatchdogBackupRoot([string]$StateDir) {
    return Join-Path ([System.IO.Path]::GetFullPath($StateDir)) "configuration-backups"
}

function New-WatchdogConfigurationBackup([string]$ConfigPath, $CurrentConfig, $AfterEditable, [string]$ChangeType) {
    $stateDir = [System.IO.Path]::GetFullPath([string](Get-WatchdogProperty $CurrentConfig "stateDir" (Split-Path -Parent $ConfigPath)))
    $root = Get-WatchdogBackupRoot $stateDir
    [void][System.IO.Directory]::CreateDirectory($root)
    $id = (Get-Date -Format "yyyyMMdd-HHmmss") + "-" + [Guid]::NewGuid().ToString("N").Substring(0, 8)
    $directory = Join-Path $root $id
    [void][System.IO.Directory]::CreateDirectory($directory)
    $files = @()
    $known = @([pscustomobject]@{ key="watchdogConfig"; source=[System.IO.Path]::GetFullPath($ConfigPath); name="devspace-watchdog.config.json" })
    if ([IO.File]::Exists((Join-Path $stateDir 'config.jsonc'))) {
        $known += [pscustomobject]@{ key='devspaceJsonc'; source=(Join-Path $stateDir 'config.jsonc'); name='config.jsonc' }
    } else {
        $known += [pscustomobject]@{ key='devspaceConfig'; source=(Join-Path $stateDir 'config.json'); name='config.json' }
    }
    foreach ($file in Get-WatchdogConfiguredCloudFiles $CurrentConfig $stateDir) {
        $known += [pscustomobject]@{ key=$file.key; source=$file.path; name=$file.name }
    }
    foreach ($file in Get-WatchdogGeneratedCloudFiles $AfterEditable $stateDir) {
        if ([System.IO.File]::Exists($file.path) -and $file.path -notin @($known | ForEach-Object { $_.source })) {
            $known += [pscustomobject]@{ key=$file.key; source=$file.path; name=$file.name }
        }
    }
    foreach ($file in @(Get-ChildItem -LiteralPath $stateDir -File -Filter "ngrok-cloud-endpoint-*.yml" -ErrorAction SilentlyContinue)) {
        if ($file.Name -match '^ngrok-cloud-endpoint-[a-z0-9]+(?:-[a-z0-9]+)*\.(policy|rule)\.yml$' -and $file.FullName -notin @($known | ForEach-Object { $_.source })) {
            $key = if ($file.Name.EndsWith(".policy.yml", [System.StringComparison]::OrdinalIgnoreCase)) { "cloudEndpointPolicyPath" } else { "cloudEndpointRulePath" }
            $known += [pscustomobject]@{ key=$key; source=$file.FullName; name=$file.Name }
        }
    }
    foreach ($item in $known) {
        if ($item.key -ne 'watchdogConfig' -and -not [System.IO.File]::Exists($item.source)) { continue }
        $destination = Join-Path $directory $item.name
        [System.IO.File]::Copy($item.source, $destination, $false)
        $files += [pscustomobject]@{ key=$item.key; name=$item.name; sha256=(Get-WatchdogFileSha256 $destination) }
    }
    $removeOnRestore = @(
        Get-WatchdogGeneratedCloudFiles $AfterEditable $stateDir |
            Where-Object { -not [System.IO.File]::Exists($_.path) } |
            ForEach-Object { $_.name }
    )
    $manifest = [pscustomobject][ordered]@{
        id = $id
        timestamp = ConvertTo-WatchdogIso ([DateTimeOffset]::UtcNow)
        changeType = $ChangeType
        before = Get-WatchdogEditableConfig $CurrentConfig
        after = $AfterEditable
        files = $files
        removeOnRestore = $removeOnRestore
    }
    Write-WatchdogAtomicJson (Join-Path $directory "manifest.json") $manifest 20
    return $manifest
}

function Assert-WatchdogConfigurationSnapshot($Manifest, [string]$BackupId, [bool]$UsesJsonc) {
    $id = Get-WatchdogProperty $Manifest 'id'
    if ($id -isnot [string] -or $id -cne $BackupId) { throw 'Configuration backup identifier does not match its directory.' }
    if (-not (Get-WatchdogProperty $Manifest 'changeType') -or -not (Get-WatchdogProperty $Manifest 'timestamp') -or
        $null -eq (Get-WatchdogProperty $Manifest 'before') -or $null -eq (Get-WatchdogProperty $Manifest 'after')) {
        throw 'Configuration backup change details are incomplete.'
    }
    $files = @(Get-WatchdogProperty $Manifest 'files' @())
    if (@($files | Where-Object { $_.key -eq 'watchdogConfig' }).Count -ne 1) {
        throw 'Backup must contain exactly one watchdog configuration.'
    }
    $jsoncCount = @($files | Where-Object { $_.key -eq 'devspaceJsonc' }).Count
    if ($jsoncCount -ne [int]$UsesJsonc -or ($UsesJsonc -and @($files | Where-Object { $_.key -eq 'devspaceConfig' }).Count)) {
        throw 'Backup does not match the active DevSpace configuration format.'
    }
}

function Get-WatchdogConfigurationBackups([string]$StateDir) {
    $root = Get-WatchdogBackupRoot $StateDir
    if (-not [System.IO.Directory]::Exists($root)) { return @() }
    $usesJsonc = [IO.File]::Exists((Join-Path $StateDir 'config.jsonc'))
    $items = @()
    foreach ($directory in Get-ChildItem -LiteralPath $root -Directory | Sort-Object Name -Descending) {
        # Installers and runtime upgrades share this parent but have separate restore procedures.
        if ($directory.Name -notmatch '^\d{8}-\d{6}-[a-f0-9]{8}$') { continue }
        $manifestPath = Join-Path $directory.FullName "manifest.json"
        if (-not [System.IO.File]::Exists($manifestPath)) { continue }
        try {
            $manifest = Read-WatchdogJson $manifestPath
            Assert-WatchdogConfigurationSnapshot $manifest $directory.Name $usesJsonc
            $items += [pscustomobject]@{ id=$manifest.id; timestamp=$manifest.timestamp; changeType=$manifest.changeType; before=$manifest.before; after=$manifest.after }
        } catch { }
    }
    return $items
}

function Restore-WatchdogBackupPayload([string]$ConfigPath, [string]$StateDir, [string]$Directory, $Manifest) {
    $allowedTargets = @{
        watchdogConfig = [System.IO.Path]::GetFullPath($ConfigPath)
        devspaceConfig = Join-Path $StateDir "config.json"
        devspaceJsonc = Join-Path $StateDir "config.jsonc"
    }
    $writes = @()
    if (@($Manifest.files | Where-Object { $_.key -eq 'watchdogConfig' }).Count -ne 1) {
        throw "Backup must contain exactly one watchdog configuration."
    }
    foreach ($file in @($Manifest.files)) {
        $name = [System.IO.Path]::GetFileName([string]$file.name)
        $source = Join-Path $Directory $name
        if (-not [System.IO.File]::Exists($source)) { throw "Backup payload missing: $name" }
        $target = $allowedTargets[[string]$file.key]
        if (-not $target -and [string]$file.key -in @("cloudEndpointPolicyPath", "cloudEndpointRulePath") -and $name -match '^ngrok-cloud-endpoint-[a-z0-9]+(?:-[a-z0-9]+)*\.(policy|rule)\.yml$') {
            $target = Join-Path $StateDir $name
        }
        if (-not $target) { throw "Backup contains an unsupported target." }
        $bytes = [System.IO.File]::ReadAllBytes($source)
        $sha = [System.Security.Cryptography.SHA256]::Create()
        try { $hash = [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace("-", "") }
        finally { $sha.Dispose() }
        if ($hash -ne [string]$file.sha256) { throw "Backup payload hash mismatch: $name" }
        $writes += [pscustomobject]@{ bytes=$bytes; target=$target }
    }
    $deletes = @()
    foreach ($nameValue in @(Get-WatchdogProperty $Manifest "removeOnRestore" @())) {
        $name = [string]$nameValue
        if ([System.IO.Path]::GetFileName($name) -ne $name -or $name -notmatch '^ngrok-cloud-endpoint-[a-z0-9]+(?:-[a-z0-9]+)*\.(policy|rule)\.yml$') {
            throw "Backup contains an unsupported generated-file target."
        }
        $deletes += (Join-Path $StateDir $name)
    }
    foreach ($item in $writes) { Write-WatchdogAtomicBytes $item.target $item.bytes }
    foreach ($target in $deletes) { if ([System.IO.File]::Exists($target)) { [System.IO.File]::Delete($target) } }
}

function Get-WatchdogUpdatedJsoncBytes($Config, [string]$StateDir, [string]$Url, [int]$TimeoutMilliseconds = 30000) {
    if (-not [IO.File]::Exists($Config.nodePath) -or -not [IO.File]::Exists($Config.cliPath)) {
        throw 'The configured DevSpace editor is missing.'
    }
    $path = Join-Path $StateDir 'config.jsonc'
    $stage = Join-Path $StateDir ('.config-edit-' + [Guid]::NewGuid().ToString('N'))
    $copy = Join-Path $stage 'config.jsonc'
    $legacy = Join-Path $stage 'config.json'
    [void][IO.Directory]::CreateDirectory($stage)
    try {
        [IO.File]::Copy($path, $copy)
        $before = Get-WatchdogFileSha256 $copy
        # A legacy CLI writes config.json. Give it only a copy so it cannot modify user files.
        $environment = @{ DEVSPACE_CONFIG_DIR=$stage }
        $code = Invoke-WatchdogNativeAndWait $Config.nodePath @($Config.cliPath,'config','set','publicBaseUrl',$Url) $TimeoutMilliseconds $environment -StagedEditor
        if ($code -ne 0 -or [IO.File]::Exists($legacy)) { throw 'DevSpace could not edit the active JSONC configuration.' }
        $settings = Invoke-WatchdogNativeAndWait $Config.nodePath @($Config.cliPath,'config','get') $TimeoutMilliseconds $environment -ReadOutput -StagedEditor | ConvertFrom-Json
        if ([string]$settings.server.publicBaseUrl -cne $Url) { throw 'DevSpace did not confirm the requested public URL.' }
        if ((Get-WatchdogFileSha256 $path) -ne $before) { throw 'DevSpace settings changed during the edit. Refresh before applying.' }
        return ,([IO.File]::ReadAllBytes($copy))
    } finally {
        [IO.File]::Delete($copy)
        [IO.File]::Delete($legacy)
        [IO.Directory]::Delete($stage)
    }
}

function Set-WatchdogConfiguration([string]$ConfigPath, $RequestedInput) {
    $current = Read-WatchdogJson $ConfigPath
    $editable = ConvertTo-WatchdogEditableConfig $RequestedInput $current
    $impact = New-WatchdogConfigImpact $current $editable
    if (@($impact.changes).Count -eq 0) { throw "No configuration changes to apply." }
    $proposed = New-WatchdogProposedConfig $current $editable
    $currentCloudFiles = @(Get-WatchdogConfiguredCloudFiles $current ([string]$current.stateDir))
    $stateDir = [System.IO.Path]::GetFullPath([string]$proposed.stateDir)
    $jsoncPath = Join-Path $stateDir 'config.jsonc'
    $usesJsonc = [IO.File]::Exists($jsoncPath)
    $updatedJsonc = $null
    if ($usesJsonc -and [string]$proposed.publicBaseUrl -cne [string]$current.publicBaseUrl) {
        $updatedJsonc = Get-WatchdogUpdatedJsoncBytes $current $stateDir ([string]$proposed.publicBaseUrl)
    }
    $backup = New-WatchdogConfigurationBackup $ConfigPath $current $editable "apply"
    try {
        if ($editable.endpointMode -eq "CloudEndpoint") {
            $routePaths = @($editable.devspaceRoutePath, $editable.hermesRoutePath)
            Write-WatchdogAtomicText ([string]$proposed.cloudEndpointPolicyPath) ((New-WatchdogNgrokPolicy $editable.machineSlug $editable.internalAgentEndpoint $routePaths) + [Environment]::NewLine)
            Write-WatchdogAtomicText ([string]$proposed.cloudEndpointRulePath) ((New-WatchdogNgrokRule $editable.machineSlug $editable.internalAgentEndpoint $routePaths) + [Environment]::NewLine)
        }
        $devspaceConfigPath = Join-Path $stateDir "config.json"
        if ($null -ne $updatedJsonc) {
            Write-WatchdogAtomicBytes $jsoncPath $updatedJsonc
        } elseif (-not $usesJsonc -and [System.IO.File]::Exists($devspaceConfigPath)) {
            $devspaceConfig = Read-WatchdogJson $devspaceConfigPath
            Set-WatchdogProperty $devspaceConfig "publicBaseUrl" ([string]$proposed.publicBaseUrl)
            Write-WatchdogAtomicJson $devspaceConfigPath $devspaceConfig 10
        }
        Write-WatchdogAtomicJson $ConfigPath $proposed 30
        $proposedCloudPaths = @(Get-WatchdogConfiguredCloudFiles $proposed $stateDir | ForEach-Object { $_.path })
        foreach ($file in $currentCloudFiles) {
            if ($file.path -notin $proposedCloudPaths -and [System.IO.File]::Exists($file.path)) { [System.IO.File]::Delete($file.path) }
        }
    } catch {
        $applyError = $_.Exception.Message
        $backupDirectory = Join-Path (Get-WatchdogBackupRoot $stateDir) $backup.id
        try { Restore-WatchdogBackupPayload $ConfigPath $stateDir $backupDirectory $backup }
        catch {
            $failure = New-Object System.InvalidOperationException("Configuration apply failed, and automatic rollback also failed: $applyError; rollback: $($_.Exception.Message)")
            $failure.Data["WatchdogRollbackNeedsAttention"] = $true
            throw $failure
        }
        throw "Configuration apply failed; the previous files were restored automatically: $applyError"
    }
    return [pscustomobject]@{ config=$proposed; editable=$editable; impact=$impact; backup=$backup }
}

function Restore-WatchdogConfigurationBackup([string]$ConfigPath, [string]$BackupId) {
    if ($BackupId -notmatch '^\d{8}-\d{6}-[a-f0-9]{8}$') { throw "Invalid backup identifier." }
    $current = Read-WatchdogJson $ConfigPath
    $stateDir = [System.IO.Path]::GetFullPath([string]$current.stateDir)
    $root = [System.IO.Path]::GetFullPath((Get-WatchdogBackupRoot $stateDir))
    $directory = [System.IO.Path]::GetFullPath((Join-Path $root $BackupId))
    if (-not $directory.StartsWith($root + [System.IO.Path]::DirectorySeparatorChar, [System.StringComparison]::OrdinalIgnoreCase) -or -not [System.IO.Directory]::Exists($directory)) {
        throw "Backup was not found."
    }
    $manifest = Read-WatchdogJson (Join-Path $directory "manifest.json")
    $usesJsonc = [IO.File]::Exists((Join-Path $stateDir 'config.jsonc'))
    Assert-WatchdogConfigurationSnapshot $manifest $BackupId $usesJsonc
    $safetyBackup = New-WatchdogConfigurationBackup $ConfigPath $current (Get-WatchdogEditableConfig $current) "rollback-before-$BackupId"
    $createdByRestore = @(
        $manifest.files |
            Where-Object { [string]$_.name -match '^ngrok-cloud-endpoint-[a-z0-9]+(?:-[a-z0-9]+)*\.(policy|rule)\.yml$' -and -not [System.IO.File]::Exists((Join-Path $stateDir ([string]$_.name))) } |
            ForEach-Object { [string]$_.name }
    )
    if ($createdByRestore.Count) {
        $safetyBackup.removeOnRestore = @((@($safetyBackup.removeOnRestore) + $createdByRestore) | Select-Object -Unique)
        Write-WatchdogAtomicJson (Join-Path (Join-Path $root $safetyBackup.id) "manifest.json") $safetyBackup 20
    }
    try {
        Restore-WatchdogBackupPayload $ConfigPath $stateDir $directory $manifest
    } catch {
        $restoreError = $_.Exception.Message
        $safetyDirectory = Join-Path $root $safetyBackup.id
        try { Restore-WatchdogBackupPayload $ConfigPath $stateDir $safetyDirectory $safetyBackup }
        catch { throw "Backup restore failed, and restoring the pre-rollback safety copy also failed: $restoreError; safety restore: $($_.Exception.Message)" }
        throw "Backup restore failed; the pre-rollback safety copy was restored: $restoreError"
    }
    return [pscustomobject]@{ restored=$BackupId; config=(Read-WatchdogJson $ConfigPath); safetyBackup=$safetyBackup }
}

function Read-WatchdogLimitedStream($Stream, [int]$MaximumBytes = 262144, [int]$TimeoutMilliseconds = 5000, [switch]$StopAtEventMessage) {
    $buffer = New-Object byte[] 8192
    $memory = New-Object System.IO.MemoryStream
    $timer = [Diagnostics.Stopwatch]::StartNew()
    try {
        while ($true) {
            $remaining = $TimeoutMilliseconds - $timer.ElapsedMilliseconds
            if ($remaining -le 0) { throw "HTTP response body timed out." }
            $readTask = $Stream.ReadAsync($buffer, 0, $buffer.Length)
            if (-not $readTask.Wait([int]$remaining)) { throw "HTTP response body timed out." }
            $read = $readTask.Result
            if ($read -le 0) { break }
            if (($memory.Length + $read) -gt $MaximumBytes) { throw "HTTP response exceeded $MaximumBytes bytes." }
            $memory.Write($buffer, 0, $read)
            if ($StopAtEventMessage) {
                $partial = [System.Text.Encoding]::UTF8.GetString($memory.ToArray())
                if ($partial -match '(?ms)^data:\s*.+?\r?\n\r?\n') { break }
            }
        }
        return [System.Text.Encoding]::UTF8.GetString($memory.ToArray())
    } finally { $memory.Dispose() }
}

function Invoke-WatchdogHttpRequest(
    [string]$Url,
    [string]$Method = "GET",
    [string]$Body = "",
    [int]$TimeoutSeconds = 4,
    [switch]$Local
) {
    Add-Type -AssemblyName System.Net.Http
    $handler = New-Object System.Net.Http.HttpClientHandler
    $handler.AllowAutoRedirect = $false
    if ($Local) { $handler.UseProxy = $false }
    $client = New-Object System.Net.Http.HttpClient($handler)
    $client.Timeout = [TimeSpan]::FromSeconds($TimeoutSeconds)
    $request = $null
    $response = $null
    $stream = $null
    try {
        $httpMethod = New-Object System.Net.Http.HttpMethod -ArgumentList $Method
        $request = New-Object System.Net.Http.HttpRequestMessage -ArgumentList $httpMethod, $Url
        [void]$request.Headers.TryAddWithoutValidation("Accept", "application/json, text/event-stream")
        [void]$request.Headers.TryAddWithoutValidation("ngrok-skip-browser-warning", "true")
        [void]$request.Headers.TryAddWithoutValidation("User-Agent", "DevSpace-Watchdog/1.0")
        if ($Body) { $request.Content = New-Object System.Net.Http.StringContent($Body, [System.Text.Encoding]::UTF8, "application/json") }
        $response = $client.SendAsync($request, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
        $headers = @{}
        foreach ($header in $response.Headers) { $headers[$header.Key.ToLowerInvariant()] = ($header.Value -join ", ") }
        foreach ($header in $response.Content.Headers) { $headers[$header.Key.ToLowerInvariant()] = ($header.Value -join ", ") }
        $stream = $response.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
        $contentType = [string]$response.Content.Headers.ContentType
        $responseBody = Read-WatchdogLimitedStream $stream 262144 ($TimeoutSeconds * 1000) -StopAtEventMessage:($contentType -match '(?i)text/event-stream')
        return [pscustomobject]@{ reachable=$true; status=[int]$response.StatusCode; body=$responseBody; headers=$headers; error="" }
    } catch {
        $failure = $_.Exception
        # .NET can wrap an aborted socket inside a timeout. Keep the timeout
        # before falling back to the innermost error for non-timeout failures.
        while ($failure.InnerException -and $failure -isnot [TimeoutException] -and $failure -isnot [OperationCanceledException]) {
            $failure = $failure.InnerException
        }
        $probeMessage = if ($failure -is [OperationCanceledException] -or $failure -is [TimeoutException]) {
            "HTTP probe timed out after $TimeoutSeconds seconds; service exit is not established."
        } else { Protect-WatchdogText $failure.Message }
        return [pscustomobject]@{ reachable=$false; status=0; body=""; headers=@{}; error=$probeMessage }
    } finally {
        if ($stream) { $stream.Dispose() }
        if ($response) { $response.Dispose() }
        if ($request) { $request.Dispose() }
        $client.Dispose()
        $handler.Dispose()
    }
}

function Test-WatchdogJsonRpcBody([string]$Body) {
    $candidates = @($Body)
    if ($Body -match '(?m)^data:\s*(.+)$') {
        $candidates = @([regex]::Matches($Body, '(?m)^data:\s*(.+)$') | ForEach-Object { $_.Groups[1].Value })
    }
    foreach ($candidate in $candidates) {
        try { $message = $candidate | ConvertFrom-Json } catch { continue }
        if ([string](Get-WatchdogProperty $message "jsonrpc" "") -ne "2.0") { continue }
        $result = Get-WatchdogProperty $message "result" $null
        if ($result -and ((Get-WatchdogProperty $result "protocolVersion" $null) -or (Get-WatchdogProperty $result "serverInfo" $null))) { return $true }
    }
    return $false
}

function Test-WatchdogMcpResponse([int]$Status, [string]$Body, $Headers) {
    $protocolHealthy = $false
    $behavior = "http_$Status"
    $challenge = [string]$Headers["www-authenticate"]
    $bearerChallenge = $challenge -match '(?i)^Bearer\b' -and $challenge -match '(?i)resource_metadata='
    if ($Status -eq 401) {
        $protocolHealthy = $bearerChallenge
        $behavior = if ($protocolHealthy) { "oauth_challenge" } else { "unexpected_401" }
    } elseif ($Status -ge 200 -and $Status -lt 300) {
        if ($bearerChallenge) {
            try {
                $oauthError = $Body | ConvertFrom-Json
                $protocolHealthy = [string](Get-WatchdogProperty $oauthError "error" "") -eq "invalid_token"
            } catch { $protocolHealthy = $false }
        }
        if ($protocolHealthy) {
            $behavior = "oauth_challenge"
        } else {
            $protocolHealthy = Test-WatchdogJsonRpcBody $Body
            $behavior = if ($protocolHealthy) { "jsonrpc" } else { "non_mcp_success" }
        }
    }
    return [pscustomobject]@{ protocolHealthy=[bool]$protocolHealthy; behavior=$behavior }
}

function Invoke-WatchdogMcpProbe([string]$Url, [switch]$Local, [int]$TimeoutSeconds = 5) {
    $payload = '{"jsonrpc":"2.0","id":"devspace-watchdog-health","method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"devspace-watchdog","version":"1.0"}}}'
    $response = Invoke-WatchdogHttpRequest $Url "POST" $payload $TimeoutSeconds -Local:$Local
    $protocolHealthy = $false
    $behavior = "unreachable"
    if ($response.reachable) {
        $classification = Test-WatchdogMcpResponse $response.status $response.body $response.headers
        $protocolHealthy = $classification.protocolHealthy
        $behavior = $classification.behavior
    }
    return [pscustomobject]@{
        httpReachable = [bool]$response.reachable
        protocolHealthy = [bool]$protocolHealthy
        status = [int]$response.status
        behavior = $behavior
        error = if ($protocolHealthy) { "" } elseif ($response.error) { $response.error } else { "MCP probe returned $behavior" }
    }
}

function Invoke-WatchdogJsonProbe([string]$Url, [scriptblock]$Validator) {
    $response = Invoke-WatchdogHttpRequest $Url "GET" "" 4 -Local
    $semantic = $false
    $json = $null
    # ConvertFrom-Json can unwrap a one-element array on the pipeline.
    # These endpoints all require an object, including on Windows PowerShell 5.1.
    if ($response.reachable -and $response.status -eq 200 -and $response.body -match '^\s*\{') {
        try { $json = $response.body | ConvertFrom-Json; $semantic = [bool](& $Validator $json) } catch { $semantic = $false }
    }
    return [pscustomobject]@{
        httpReachable = [bool]$response.reachable
        semanticHealthy = [bool]$semantic
        status = [int]$response.status
        json = $json
        error = if ($semantic) { "" } elseif ($response.error) { $response.error } else { "HTTP endpoint did not return the expected semantic response." }
    }
}

function Test-WatchdogLegacyHermesMcpFingerprint($Response) {
    if (-not $Response -or -not [bool](Get-WatchdogProperty $Response "reachable" $false) -or [int](Get-WatchdogProperty $Response "status" 0) -ne 405) { return $false }
    $headers = Get-WatchdogProperty $Response "headers" $null
    if ($null -eq $headers) { return $false }
    if ($headers -is [System.Collections.IDictionary]) {
        $allow = [string]$headers["allow"]
        $contentType = [string]$headers["content-type"]
    } else {
        $allow = [string](Get-WatchdogProperty $headers "allow" "")
        $contentType = [string](Get-WatchdogProperty $headers "content-type" "")
    }
    if ($contentType -notmatch '(?i)^application/json(?:\s*;|$)' -or
        $allow -notmatch '(?i)(?:^|,\s*)GET(?:\s*,|$)' -or
        $allow -notmatch '(?i)(?:^|,\s*)POST(?:\s*,|$)' -or
        $allow -notmatch '(?i)(?:^|,\s*)DELETE(?:\s*,|$)') { return $false }
    try {
        $payload = ([string](Get-WatchdogProperty $Response "body" "")) | ConvertFrom-Json
        $error = Get-WatchdogProperty $payload "error" $null
        return [string](Get-WatchdogProperty $payload "jsonrpc" "") -eq "2.0" -and
            [int](Get-WatchdogProperty $error "code" 0) -eq -32600 -and
            [string](Get-WatchdogProperty $error "message" "") -eq "Method Not Allowed"
    } catch { return $false }
}

function Get-WatchdogListenOwners([int]$Port) {
    return @(
        Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue |
            Select-Object -ExpandProperty OwningProcess -Unique |
            Where-Object { $_ -and $_ -ne 0 }
    )
}

function Test-WatchdogCommandContains([string]$CommandLine, [string]$Value) {
    return $Value -and $CommandLine -and $CommandLine.IndexOf($Value, [System.StringComparison]::OrdinalIgnoreCase) -ge 0
}

function Test-WatchdogCommandToken([string]$CommandLine, [string]$Value) {
    if (-not $Value -or -not $CommandLine) { return $false }
    return [regex]::IsMatch($CommandLine, '(?i)(?:^|\s)"?' + [regex]::Escape($Value) + '"?(?=$|\s)')
}

function Test-WatchdogExecutablePath($Process, [string]$ExpectedPath) {
    if (-not $Process -or -not $ExpectedPath -or -not [string](Get-WatchdogProperty $Process "ExecutablePath" "")) { return $false }
    try {
        return [System.IO.Path]::GetFullPath([string]$Process.ExecutablePath).Equals(
            [System.IO.Path]::GetFullPath($ExpectedPath),
            [System.StringComparison]::OrdinalIgnoreCase
        )
    } catch { return $false }
}

function Test-WatchdogTrayStatusReady($Status) {
    # A live Tray can still be waiting for its first Host response or have lost the link.
    # Keep service health separate from whether the Tray has received a status.
    return $Status -is [string] -and -not [string]::IsNullOrWhiteSpace($Status) -and
        $Status.Trim() -notin @('Checking', 'Host unavailable')
}

function Test-WatchdogDashboardOwner([int]$Port, [int]$HostPid) {
    $listeners = @(Get-NetTCPConnection -LocalAddress '127.0.0.1' -LocalPort $Port -State Listen -ErrorAction Stop)
    return $listeners.Count -eq 1 -and $listeners[0].OwningProcess -eq $HostPid
}

# The caller supplies the same Host heartbeat it checked for freshness and process identity.
function Test-WatchdogDashboardReady($Heartbeat, [int]$Port, [string]$ConfigPath) {
    try {
        $url = "http://127.0.0.1:$Port/"
        if ($Heartbeat.role -ne 'host' -or $Heartbeat.dashboard -cne $url -or
            -not (Test-WatchdogDashboardOwner $Port $Heartbeat.pid)) { return $false }
        $response = Invoke-WatchdogHttpRequest ($url + 'api/status') -TimeoutSeconds 2 -Local
        # ConvertFrom-Json otherwise unwraps a one-element array into an apparent status object.
        if (-not $response.reachable -or $response.status -ne 200 -or $response.body -notmatch '^\s*\{') { return $false }
        $status = $response.body | ConvertFrom-Json @script:WatchdogJsonReadOptions -ErrorAction Stop
        if ($status -isnot [pscustomobject] -or $status.stopping -or $status.overall.label -isnot [string] -or
            [string]::IsNullOrWhiteSpace($status.overall.label)) { return $false }
        $age = ([DateTimeOffset]::UtcNow - ([DateTimeOffset]$status.timestamp).ToUniversalTime()).TotalSeconds
        if ($age -lt -5 -or $age -gt 15) { return $false }
        # A degraded service still has a working dashboard. Health is checked separately.
        foreach ($name in $script:WatchdogServiceNames) {
            $service = $status.services.$name
            if ($service.enabled -isnot [bool] -or $service.healthy -isnot [bool]) { return $false }
        }
        # The socket or the process may have been replaced during the request.
        return (Test-WatchdogDashboardOwner $Port $Heartbeat.pid) -and
            (Test-WatchdogHeartbeatProcess $Heartbeat 'host' $ConfigPath)
    } catch { return $false }
}

function Test-WatchdogHeartbeatProcess($Heartbeat, [string]$Role, [string]$ConfigPath, [switch]$ForStartup) {
    try {
        $rolePid = [int]$Heartbeat.pid
        if ($rolePid -le 0) { return $false }
        $worker = Get-CimInstance Win32_Process -Filter "ProcessId=$rolePid" -ErrorAction Stop
        $powerShell = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
        if (-not $worker.CreationDate -or -not (Test-WatchdogExecutablePath $worker $powerShell) -or
            -not (Test-WatchdogCommandToken $worker.CommandLine $ConfigPath)) { return $false }
        $born = $worker.CreationDate.ToUniversalTime()
        # Older heartbeats omit the creation time. A replacement PID cannot have emitted a heartbeat before it started.
        if ($born -gt ([DateTimeOffset]$Heartbeat.timestamp).UtcDateTime) { return $false }
        if ($null -ne $Heartbeat.processStartUtc -and
            [Math]::Abs(($born - ([DateTimeOffset]$Heartbeat.processStartUtc).UtcDateTime).Ticks) -ge 10) { return $false }
        $root = Split-Path -Parent $ConfigPath
        $hostScript = Join-Path $root 'devspace-watchdog-tray.ps1'
        if ($ForStartup -and $Role -eq 'supervisor' -and -not (Test-WatchdogCommandToken $worker.CommandLine '-ScheduledSupervisor')) { return $false }
        if ($ForStartup -and $Role -eq 'tray-ui') {
            $activeSession = Get-WatchdogActiveConsoleSessionId
            if ($activeSession -ge 0 -and $worker.SessionId -ne $activeSession) { return $false }
        }
        switch ($Role) {
            'supervisor' { return (Test-WatchdogCommandToken $worker.CommandLine (Join-Path $root 'devspace-watchdog-bootstrap.ps1')) -and (Test-WatchdogCommandToken $worker.CommandLine 'Watch') }
            'host' { return (Test-WatchdogCommandToken $worker.CommandLine $hostScript) -and (Test-WatchdogCommandToken $worker.CommandLine 'Host') }
            'tray-ui' { if (Test-WatchdogCommandToken $worker.CommandLine (Join-Path $root 'devspace-watchdog-tray-ui.ps1')) { return $true } }
            '' { }
            default { return $false }
        }
        return (Test-WatchdogCommandToken $worker.CommandLine $hostScript) -and $worker.CommandLine -notmatch '(?i)\s"?-Mode"?\s+"?(?:Host|Stop|StopHost)"?(?=\s|$)'
    } catch { return $false }
}

function Test-WatchdogRoleHeartbeat($Heartbeat, [string]$Role, [string]$ConfigPath, [int]$MaxAgeSeconds = 15) {
    if (-not $Heartbeat -or [string]$Heartbeat.role -ne $Role) { return $false }
    if ($Role -eq 'tray-ui' -and -not (Test-WatchdogTrayStatusReady $Heartbeat.status)) { return $false }
    $stamp = [DateTimeOffset]::MinValue
    if (-not [DateTimeOffset]::TryParse([string]$Heartbeat.timestamp, [ref]$stamp)) { return $false }
    $age = ([DateTimeOffset]::UtcNow - $stamp.ToUniversalTime()).TotalSeconds
    if ($age -lt -5 -or $age -gt $MaxAgeSeconds) { return $false }
    return Test-WatchdogHeartbeatProcess $Heartbeat $Role $ConfigPath -ForStartup
}

function Wait-WatchdogRolesReady([string]$StateDir, [string]$ConfigPath, [int]$DashboardPort, [int]$TimeoutSeconds = 30) {
    # Task acceptance alone does not prove readiness. Never hold a new operation lease here.
    $timer = [Diagnostics.Stopwatch]::StartNew()
    do {
        try {
            $hostHeartbeat = Read-WatchdogJson (Join-Path $StateDir 'watchdog-host-heartbeat.json')
            $trayHeartbeat = Read-WatchdogJson (Join-Path $StateDir 'watchdog-tray-heartbeat.json')
            $supervisor = Read-WatchdogJson (Join-Path $StateDir 'watchdog-supervisor-heartbeat.json')
        } catch {
            # Files can be missing or incomplete during startup. Never reuse a previous sample.
            $hostHeartbeat = $null
        }
        if ($hostHeartbeat -and $trayHeartbeat.dashboard -ceq "http://127.0.0.1:$DashboardPort/" -and
            (Test-WatchdogRoleHeartbeat $hostHeartbeat 'host' $ConfigPath) -and
            (Test-WatchdogRoleHeartbeat $trayHeartbeat 'tray-ui' $ConfigPath) -and
            (Test-WatchdogRoleHeartbeat $supervisor 'supervisor' $ConfigPath 30) -and
            (Test-WatchdogDashboardReady $hostHeartbeat $DashboardPort $ConfigPath) -and
            # The dashboard probe rechecks its Host. Recheck the other two workers too.
            (Test-WatchdogRoleHeartbeat $trayHeartbeat 'tray-ui' $ConfigPath) -and
            (Test-WatchdogRoleHeartbeat $supervisor 'supervisor' $ConfigPath 30)) {
            # Zero requests one sample without retrying.
            return ($TimeoutSeconds -eq 0 -or $timer.Elapsed.TotalSeconds -lt $TimeoutSeconds)
        }
        if ($timer.Elapsed.TotalSeconds -ge $TimeoutSeconds) { break }
        Start-Sleep -Milliseconds 300
    } while ($timer.Elapsed.TotalSeconds -lt $TimeoutSeconds)
    return $false
}

function Test-WatchdogManagedProcess($Process, [string]$Service, $Config) {
    if (-not $Process) { return $false }
    $name = [string]$Process.Name
    $command = [string]$Process.CommandLine
    switch ($Service) {
        "devspace" {
            return $name -eq "node.exe" -and
                (Test-WatchdogExecutablePath $Process ([string](Get-WatchdogProperty $Config "nodePath" ""))) -and
                (Test-WatchdogCommandContains $command ([string](Get-WatchdogProperty $Config "cliPath" ""))) -and
                (Test-WatchdogCommandToken $command "serve")
        }
        "hermes" {
            $python = [string](Get-WatchdogProperty $Config "hermesPython" "")
            $server = [string](Get-WatchdogProperty $Config "hermesServer" "")
            $wrapper = [string](Get-WatchdogProperty $Config "hermesCommand" "")
            $port = [string](Get-WatchdogProperty $Config "hermesPort" "")
            $directCommand = $server -and $name -eq "python.exe" -and
                (Test-WatchdogCommandContains $command $server) -and
                (Test-WatchdogCommandToken $command "--port") -and
                (Test-WatchdogCommandToken $command $port)
            # uv/venv on Windows can launch the configured venv python.exe as a
            # parent shim while the actual listener is owned by the underlying
            # managed Python runtime. The exact server path + exact port tokens
            # still uniquely identify this Hermes instance, so do not require
            # the listener child executable path to equal the venv shim path.
            $direct = $python -and $directCommand
            $wrapped = $wrapper -and $name -eq "cmd.exe" -and (Test-WatchdogCommandContains $command $wrapper)
            return [bool]($direct -or $wrapped)
        }
        "router" {
            return $name -eq "node.exe" -and
                (Test-WatchdogExecutablePath $Process ([string](Get-WatchdogProperty $Config "nodePath" ""))) -and
                (Test-WatchdogCommandContains $command ([string](Get-WatchdogProperty $Config "routerPath" "")))
        }
        "ngrok" {
            if ($name -ne "ngrok.exe" -or -not (Test-WatchdogExecutablePath $Process ([string](Get-WatchdogProperty $Config "ngrokPath" "")))) { return $false }
            $upstreamPort = [int](Get-WatchdogProperty $Config "publicUpstreamPort" (Get-WatchdogProperty $Config "routerPort" 0))
            $upstream = "http://127.0.0.1:$upstreamPort"
            $agentUrl = [string](Get-WatchdogProperty $Config "ngrokAgentBaseUrl" (Get-WatchdogProperty $Config "publicBaseUrl" ""))
            try { $agentHost = ([Uri]$agentUrl).Host } catch { $agentHost = "" }
            $agentMatches = (Test-WatchdogCommandToken $command $agentUrl) -or (Test-WatchdogCommandToken $command $agentHost)
            $binding = [string](Get-WatchdogProperty $Config "ngrokBinding" "")
            $bindingMatches = -not $binding -or ((Test-WatchdogCommandToken $command "--binding") -and (Test-WatchdogCommandToken $command $binding))
            $inspectorPort = [int](Get-WatchdogProperty $Config 'ngrokInspectorPort' 4040)
            $inspector = "127.0.0.1:$inspectorPort"
            $hasExplicitInspector = Test-WatchdogCommandToken $command "--web-addr"
            $inspectorMatches = ($hasExplicitInspector -and (Test-WatchdogCommandToken $command $inspector)) -or (-not $hasExplicitInspector -and $inspectorPort -eq 4040)
            return (Test-WatchdogCommandToken $command $upstream) -and $agentMatches -and $bindingMatches -and $inspectorMatches
        }
    }
    return $false
}

function Test-WatchdogServiceEnabled([string]$Service, $Config) {
    switch ($Service) {
        "devspace" { return [bool](Get-WatchdogProperty $Config "devspaceEnabled" $true) }
        "hermes" { return [bool](Get-WatchdogProperty $Config "hermesEnabled" $false) -and [int](Get-WatchdogProperty $Config "hermesPort" 0) -gt 0 }
        "router" { return [int](Get-WatchdogProperty $Config "routerPort" 0) -gt 0 }
        "ngrok" { return [bool](Get-WatchdogProperty $Config "manageNgrok" $false) }
    }
    return $false
}

function Get-WatchdogServicePort([string]$Service, $Config) {
    switch ($Service) {
        "devspace" { return [int](Get-WatchdogProperty $Config "port" 0) }
        "hermes" { return [int](Get-WatchdogProperty $Config "hermesPort" 0) }
        "router" { return [int](Get-WatchdogProperty $Config "routerPort" 0) }
        "ngrok" { return [int](Get-WatchdogProperty $Config "ngrokInspectorPort" 4040) }
    }
    return 0
}

function Get-WatchdogTransportIdentity($Observation) {
    $ownerId = [string](Get-WatchdogProperty $Observation "pid" "")
    $birth = [string](Get-WatchdogProperty $Observation "processStartTicks" "")
    if ($ownerId -match '^[1-9][0-9]*$' -and $birth -match '^[1-9][0-9]*$') { return "transport/$ownerId/$birth" }
    return ""
}

function Get-WatchdogProcessLayer([string]$Service, $Config, $Processes) {
    $port = Get-WatchdogServicePort $Service $Config
    $listeners = if ($port -gt 0) { @(Get-WatchdogListenOwners $port) } else { @() }
    $managed = @($Processes | Where-Object { Test-WatchdogManagedProcess $_ $Service $Config })
    $managedPids = @($managed | ForEach-Object { [int]$_.ProcessId })
    $managedListeners = @($listeners | Where-Object { $_ -in $managedPids })
    $unknownListeners = @($listeners | Where-Object { $_ -notin $managedPids })
    $primary = @($managed | Where-Object { [int]$_.ProcessId -in $managedListeners } | Select-Object -First 1)
    if ($primary.Count -eq 0) { $primary = @($managed | Select-Object -First 1) }
    $uptime = $null
    $birth = $null
    if ($primary.Count -and $primary[0].CreationDate) {
        try {
            $created = [DateTimeOffset]$primary[0].CreationDate
            $birth = [string]$created.UtcDateTime.Ticks
            $uptime = [Math]::Max(0, [int]([DateTimeOffset]::Now - $created).TotalSeconds)
        } catch { }
    }
    return [pscustomobject]@{
        processFound = ($managed.Count -gt 0)
        listenerFound = ($managedListeners.Count -gt 0)
        identityConflict = ($unknownListeners.Count -gt 0)
        pid = if ($primary.Count) { [int]$primary[0].ProcessId } else { $null }
        processStartTicks = $birth
        uptimeSeconds = $uptime
        managedPids = $managedPids
        listenerPids = $listeners
        unknownListenerPids = $unknownListeners
    }
}

function New-WatchdogDisabledHealth([string]$Service, [int]$Port) {
    return [pscustomobject][ordered]@{
        service=$Service; enabled=$false; healthy=$true; processFound=$false; listenerFound=$false
        identityConflict=$false; busyIndeterminate=$false; pid=$null; port=$Port; uptimeSeconds=$null
        httpReachable=$false; protocolHealthy=$false; error=""; detail="disabled"; connections=$null
    }
}

function Get-WatchdogServiceHealth([string]$Service, $Config, $Processes) {
    $port = Get-WatchdogServicePort $Service $Config
    if (-not (Test-WatchdogServiceEnabled $Service $Config)) { return New-WatchdogDisabledHealth $Service $port }
    $layer = Get-WatchdogProcessLayer $Service $Config $Processes
    $httpReachable = $false
    $protocolHealthy = $false
    $detail = ""
    $probeError = ""
    $connectionMetrics = $null
    if ($layer.listenerFound -and -not $layer.identityConflict) {
        switch ($Service) {
            "devspace" {
                $healthProbe = Invoke-WatchdogJsonProbe "http://127.0.0.1:$port/healthz" { param($json)
                    $json.ok -is [bool] -and $json.ok -and
                    $json.name -is [string] -and $json.name -eq "devspace"
                }
                $mcpProbe = Invoke-WatchdogMcpProbe "http://127.0.0.1:$port/mcp" -Local
                $httpReachable = $healthProbe.httpReachable -or $mcpProbe.httpReachable
                $protocolHealthy = $healthProbe.semanticHealthy -and $mcpProbe.protocolHealthy
                $detail = "healthz=$($healthProbe.semanticHealthy); mcp=$($mcpProbe.behavior)"
                $probeError = if (-not $healthProbe.semanticHealthy) { $healthProbe.error } else { $mcpProbe.error }
            }
            "hermes" {
                # Prefer the lightweight v0.10+ root health endpoint. Older tested Hermes builds
                # return a fast 404 at / but expose a stable FastMCP OPTIONS fingerprint at /mcp.
                # Only that explicit 404 enables the compatibility probe; timeouts and other root
                # failures remain indeterminate so active-request protection and recovery gates apply.
                $healthProbe = Invoke-WatchdogJsonProbe "http://127.0.0.1:$port/" { param($json)
                    $json.status -is [string] -and $json.status -eq "ok" -and
                    $json.server -is [string] -and $json.server -eq "hermes-gpt" -and
                    $json.mcp_path -is [string] -and $json.mcp_path -eq "/mcp"
                }
                $legacyProbe = $null
                $legacyHealthy = $false
                if (-not $healthProbe.semanticHealthy -and $healthProbe.httpReachable -and $healthProbe.status -eq 404) {
                    $legacyProbe = Invoke-WatchdogHttpRequest "http://127.0.0.1:$port/mcp" "OPTIONS" "" 4 -Local
                    $legacyHealthy = Test-WatchdogLegacyHermesMcpFingerprint $legacyProbe
                }
                $httpReachable = $healthProbe.httpReachable -or ($legacyProbe -and $legacyProbe.reachable)
                $protocolHealthy = $healthProbe.semanticHealthy -or $legacyHealthy
                $detail = if ($healthProbe.semanticHealthy) { "health_root=True" } elseif ($legacyHealthy) { "health_legacy_mcp=True" } else { "health_root=False" }
                $probeError = if ($protocolHealthy) { "" } elseif ($legacyProbe -and $legacyProbe.error) { $legacyProbe.error } else { $healthProbe.error }
            }
            "router" {
                $machineSlug = [string](Get-WatchdogProperty $Config "machineSlug" "")
                $routerProbe = Invoke-WatchdogJsonProbe "http://127.0.0.1:$port/__router/status" { param($json)
                    $json.ok -is [bool] -and $json.ok -and
                    $machineSlug -and $json.machine -is [string] -and $json.machine -eq $machineSlug -and
                    $json.routes -is [System.Management.Automation.PSCustomObject]
                }
                $httpReachable = $routerProbe.httpReachable
                $protocolHealthy = $routerProbe.semanticHealthy
                $detail = "router_status=$($routerProbe.semanticHealthy)"
                # Preserve the JSON shape. A singleton array must not become an idle object.
                if ($routerProbe.json) {
                    $field = $routerProbe.json.PSObject.Properties['connections']
                    if ($field -and $field.Value -is [System.Management.Automation.PSCustomObject]) {
                        $connectionMetrics = $field.Value
                    }
                }
                $probeError = $routerProbe.error
            }
            "ngrok" {
                $inspector = Invoke-WatchdogHttpRequest "http://127.0.0.1:$port/api/tunnels" "GET" "" 4 -Local
                $matched = $false
                $active = ""
                if ($inspector.reachable -and $inspector.status -eq 200) {
                    try {
                        $payload = $inspector.body | ConvertFrom-Json
                        $expectedUrl = [string](Get-WatchdogProperty $Config "ngrokAgentBaseUrl" (Get-WatchdogProperty $Config "publicBaseUrl" ""))
                        $upstreamPort = [int](Get-WatchdogProperty $Config "publicUpstreamPort" (Get-WatchdogProperty $Config "routerPort" 0))
                        $expectedUpstream = "http://127.0.0.1:$upstreamPort"
                        foreach ($tunnel in @(Get-WatchdogProperty $payload "tunnels" @())) {
                            $active = [string](Get-WatchdogProperty $tunnel "public_url" "")
                            $address = [string](Get-WatchdogProperty (Get-WatchdogProperty $tunnel "config" $null) "addr" "")
                            if ($active.TrimEnd("/") -eq $expectedUrl.TrimEnd("/") -and $address -eq $expectedUpstream) { $matched = $true; break }
                        }
                    } catch { $probeError = Protect-WatchdogText $_.Exception.Message }
                }
                $httpReachable = $inspector.reachable
                $protocolHealthy = $matched
                $detail = if ($matched) { "tunnel=$active" } else { "expected tunnel not active" }
                if (-not $probeError -and -not $matched) { $probeError = if ($inspector.error) { $inspector.error } else { "ngrok Inspector did not report the expected endpoint and upstream." } }
            }
        }
    }
    $healthy = $layer.processFound -and $layer.listenerFound -and -not $layer.identityConflict -and $protocolHealthy
    $busy = $Service -in @("devspace", "hermes") -and $layer.processFound -and $layer.listenerFound -and -not $layer.identityConflict -and -not $healthy
    $error = if ($layer.identityConflict) { "Configured port is owned by an unrecognized process; automatic mutation is blocked." } elseif (-not $layer.processFound) { "Managed process is missing." } elseif (-not $layer.listenerFound) { "Managed process is not listening on the configured port." } elseif (-not $protocolHealthy) { $probeError } else { "" }
    return [pscustomobject][ordered]@{
        service=$Service; enabled=$true; healthy=[bool]$healthy; processFound=[bool]$layer.processFound; listenerFound=[bool]$layer.listenerFound
        identityConflict=[bool]$layer.identityConflict; busyIndeterminate=[bool]$busy; pid=$layer.pid; port=$port; uptimeSeconds=$layer.uptimeSeconds
        processStartTicks=(Get-WatchdogProperty $layer "processStartTicks" $null)
        httpReachable=[bool]$httpReachable; protocolHealthy=[bool]$protocolHealthy; error=(Protect-WatchdogText $error); detail=$detail; connections=$connectionMetrics
    }
}

function Get-WatchdogOptionalToolStatus($Config, $Processes) {
    $userProfile = if ($env:USERPROFILE) { $env:USERPROFILE } else { [Environment]::GetFolderPath('UserProfile') }
    $appData = if ($env:APPDATA) { $env:APPDATA } else { [Environment]::GetFolderPath('ApplicationData') }
    $codexPath = [string](Get-WatchdogProperty $Config "codexPath" "")
    if (-not $codexPath -and $appData) {
        foreach ($candidate in @((Join-Path $appData 'npm\codex.cmd'), (Join-Path $appData 'npm\codex.exe'))) {
            if ([System.IO.File]::Exists($candidate)) { $codexPath = $candidate; break }
        }
    }
    if (-not $codexPath) {
        try { $command = Get-Command codex -CommandType Application -ErrorAction Stop | Select-Object -First 1; $codexPath = [string]$command.Source } catch { }
    }
    $codexInstalled = [bool]($codexPath -and [System.IO.File]::Exists($codexPath))
    $codexRunning = @($Processes | Where-Object { ([string]$_.Name).ToLowerInvariant() -eq 'codex.exe' }).Count -gt 0

    $skillRoot = [string](Get-WatchdogProperty $Config "codexSkillRoot" "")
    if (-not $skillRoot -and $userProfile) { $skillRoot = Join-Path $userProfile '.codex\skills' }
    $officialSkill = $codexInstalled -and [System.IO.File]::Exists((Join-Path $skillRoot 'codex-with-chatgpt\SKILL.md'))
    $tyoSkill = $codexInstalled -and [System.IO.File]::Exists((Join-Path $skillRoot 'tyo-c2c-orchestrator\SKILL.md'))

    $openCodexHome = [string](Get-WatchdogProperty $Config "openCodexHome" "")
    if (-not $openCodexHome -and $userProfile) { $openCodexHome = Join-Path $userProfile '.opencodex' }
    $openCodexInstalled = [System.IO.Directory]::Exists($openCodexHome)
    $openCodexTrayScript = if ($openCodexInstalled) { Join-Path $openCodexHome 'opencodex-tray.ps1' } else { '' }
    $openCodexTrayInstalled = [System.IO.File]::Exists($openCodexTrayScript)
    $activeConsoleSession = Get-WatchdogActiveConsoleSessionId
    $openCodexTrayProcesses = @($Processes | Where-Object { ([string]$_.CommandLine) -like '*opencodex-tray.ps1*' })
    $openCodexTrayRunning = if ($activeConsoleSession -ge 0) {
        @($openCodexTrayProcesses | Where-Object { [int](Get-WatchdogProperty $_ 'SessionId' -1) -eq $activeConsoleSession }).Count -gt 0
    } else { $openCodexTrayProcesses.Count -gt 0 }
    $openCodexTrayBackgroundRunning = @($openCodexTrayProcesses | Where-Object { $activeConsoleSession -ge 0 -and [int](Get-WatchdogProperty $_ 'SessionId' -1) -ne $activeConsoleSession }).Count -gt 0
    $openCodexProxyRunning = @($Processes | Where-Object {
        $commandLine = [string]$_.CommandLine
        $commandLine -like '*opencodex*' -and $commandLine -match '(?i)(^|\s)start(\s|$)'
    }).Count -gt 0
    $openCodexProxyHealthy = $false
    $openCodexPort = 10100
    if ($openCodexInstalled) {
        foreach ($runtimeFile in @((Join-Path $openCodexHome 'runtime-port.json'), (Join-Path $openCodexHome 'config.json'))) {
            if (-not [System.IO.File]::Exists($runtimeFile)) { continue }
            try {
                $runtime = Read-WatchdogJson $runtimeFile
                $candidatePort = [int](Get-WatchdogProperty $runtime 'port' 0)
                if ($candidatePort -gt 0 -and $candidatePort -le 65535) { $openCodexPort = $candidatePort; break }
            } catch { }
        }
        if ($openCodexProxyRunning) {
            $probe = Invoke-WatchdogJsonProbe "http://127.0.0.1:$openCodexPort/healthz" { param($json)
                $json.status -is [string] -and $json.status -eq 'ok' -and
                $json.service -is [string] -and $json.service -eq 'opencodex'
            }
            $openCodexProxyHealthy = [bool]$probe.semanticHealthy
        }
    }

    return [pscustomobject][ordered]@{
        codex = [pscustomobject][ordered]@{
            installed=$codexInstalled; path=$codexPath; running=[bool]$codexRunning
            officialC2c=[bool]$officialSkill; tyoC2c=[bool]$tyoSkill
            visible=[bool]$codexInstalled
        }
        openCodex = [pscustomobject][ordered]@{
            installed=[bool]$openCodexInstalled; home=$openCodexHome; port=$openCodexPort
            proxyRunning=[bool]$openCodexProxyRunning; proxyHealthy=[bool]$openCodexProxyHealthy
            trayInstalled=[bool]$openCodexTrayInstalled; trayRunning=[bool]$openCodexTrayRunning; trayBackgroundRunning=[bool]$openCodexTrayBackgroundRunning
            activeSessionId=$activeConsoleSession
            repairTrayAvailable=([bool]$openCodexTrayInstalled -and -not [bool]$openCodexTrayRunning)
            visible=[bool]$openCodexInstalled
        }
    }
}

function Repair-WatchdogOptionalTool([string]$Tool, $Status) {
    if ($Tool -ne 'opencodex-tray') { return [pscustomobject]@{ success=$false; error='Unsupported optional tool repair.' } }
    $openCodex = Get-WatchdogProperty $Status 'openCodex' $null
    if (-not [bool](Get-WatchdogProperty $openCodex 'installed' $false)) { return [pscustomobject]@{ success=$false; error='OpenCodex is not installed; automatic installation is intentionally disabled.' } }
    if ([bool](Get-WatchdogProperty $openCodex 'trayRunning' $false)) { return [pscustomobject]@{ success=$true; error='already running' } }
    $home = [string](Get-WatchdogProperty $openCodex 'home' '')
    $trayScript = Join-Path $home 'opencodex-tray.ps1'
    if (-not [System.IO.File]::Exists($trayScript)) { return [pscustomobject]@{ success=$false; error='OpenCodex Tray script is missing.' } }
    try {
        $powershell = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $bootstrap = Join-Path $PSScriptRoot 'devspace-watchdog-bootstrap.ps1'
        $configPath = Join-Path $PSScriptRoot 'devspace-watchdog.config.json'
        if (-not [System.IO.File]::Exists($bootstrap) -or -not [System.IO.File]::Exists($configPath)) { throw 'Watchdog bootstrap/config is missing.' }
        $process = Start-WatchdogHiddenProcess $powershell @('-NoP','-W','Hidden','-File',$bootstrap,'-Mode','RepairOpenCodexTray','-ConfigPath',$configPath) $PSScriptRoot '' ''
        try {
            if (-not $process.WaitForExit(12000)) { throw 'OpenCodex Tray bootstrap did not finish within 12 seconds.' }
            if ($process.ExitCode -ne 0) { throw "OpenCodex Tray bootstrap exited with code $($process.ExitCode)." }
        } finally { $process.Dispose() }
        return [pscustomobject]@{ success=$true; sessionId=(Get-WatchdogActiveConsoleSessionId); interactiveBridge=$true; error='' }
    } catch {
        return [pscustomobject]@{ success=$false; error=(Protect-WatchdogText $_.Exception.Message) }
    }
}

function Get-WatchdogHealthSnapshot([string]$ConfigPath, [switch]$IncludePublic) {
    $config = Read-WatchdogJson $ConfigPath
    [void](Get-WatchdogControlSettings $config)
    $processes = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue)
    $services = [ordered]@{}
    foreach ($service in $script:WatchdogServiceNames) { $services[$service] = Get-WatchdogServiceHealth $service $config $processes }
    $optionalTools = Get-WatchdogOptionalToolStatus $config $processes
    $public = $null
    if ($IncludePublic) {
        $editable = Get-WatchdogEditableConfig $config
        $devspaceUrl = $editable.publicDomain.TrimEnd("/") + $editable.devspaceRoutePath + "/mcp"
        $hermesUrl = $editable.publicDomain.TrimEnd("/") + $editable.hermesRoutePath + "/mcp"
        $public = [pscustomobject][ordered]@{
            checkedUtc = ConvertTo-WatchdogIso ([DateTimeOffset]::UtcNow)
            devspace = if ([bool](Get-WatchdogProperty $config "devspaceEnabled" $true)) { Invoke-WatchdogMcpProbe $devspaceUrl -TimeoutSeconds 12 } else { $null }
            hermes = if ([bool](Get-WatchdogProperty $config "hermesEnabled" $false)) { Invoke-WatchdogMcpProbe $hermesUrl -TimeoutSeconds 12 } else { $null }
        }
    }
    return [pscustomobject][ordered]@{
        timestamp = ConvertTo-WatchdogIso ([DateTimeOffset]::UtcNow)
        services = [pscustomobject]$services
        optionalTools = $optionalTools
        public = $public
    }
}

function ConvertTo-WatchdogNativeArgument([string]$Value) {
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

function Start-WatchdogHiddenProcess([string]$FilePath, [string[]]$Arguments, [string]$WorkingDirectory, [string]$OutPath, [string]$ErrPath) {
    if (-not [System.IO.File]::Exists($FilePath)) { throw "Executable is missing: $FilePath" }
    $argumentText = (@($Arguments) | ForEach-Object { ConvertTo-WatchdogNativeArgument ([string]$_) }) -join " "
    $parameters = @{
        FilePath = $FilePath
        ArgumentList = $argumentText
        NoNewWindow = $true
        PassThru = $true
    }
    if ($WorkingDirectory) { $parameters.WorkingDirectory = $WorkingDirectory }
    if ($OutPath) { $parameters.RedirectStandardOutput = $OutPath }
    if ($ErrPath) { $parameters.RedirectStandardError = $ErrPath }
    return Start-Process @parameters
}

if (-not ("DevSpaceWatchdogCoreSessionNative" -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class DevSpaceWatchdogCoreSessionNative {
    [DllImport("kernel32.dll")]
    public static extern uint WTSGetActiveConsoleSessionId();
}
"@
}

function Get-WatchdogActiveConsoleSessionId {
    $value = [uint32][DevSpaceWatchdogCoreSessionNative]::WTSGetActiveConsoleSessionId()
    if ($value -eq [uint32]::MaxValue) { return -1 }
    return [int]$value
}

function Invoke-WatchdogNativeAndWait([string]$FilePath, [string[]]$Arguments, [int]$TimeoutMilliseconds = 10000, [hashtable]$Environment = @{}, [switch]$ReadOutput, [switch]$StagedEditor) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = (@($Arguments) | ForEach-Object { ConvertTo-WatchdogNativeArgument ([string]$_) }) -join " "
    $psi.WorkingDirectory = $PSScriptRoot
    $psi.UseShellExecute = $false
    if ($ReadOutput) {
        $psi.RedirectStandardOutput = $true
        $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    }
    foreach ($key in $Environment.Keys) { $psi.EnvironmentVariables[$key] = $Environment[$key] }
    $psi.CreateNoWindow = $true
    $psi.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Hidden
    $process = [System.Diagnostics.Process]::Start($psi)
    if (-not $process) { throw "Failed to start $FilePath" }
    try {
        if ($ReadOutput) { $outputTask = $process.StandardOutput.ReadToEndAsync() }
        if (-not $process.WaitForExit($TimeoutMilliseconds)) {
            if ($StagedEditor) {
                # Use the original child handle only. A late editor could recreate the copy after cleanup.
                try { $process.Kill() }
                catch { if (-not $process.HasExited) { throw } }
                if (-not $process.WaitForExit(5000)) { throw 'The staged configuration editor has not exited.' }
            }
            throw "$FilePath did not finish within $TimeoutMilliseconds ms."
        }
        if ($ReadOutput) {
            if ($process.ExitCode -ne 0 -or -not $outputTask.Wait($TimeoutMilliseconds)) { throw 'Unable to read the command output.' }
            return $outputTask.Result
        }
        return [int]$process.ExitCode
    } finally { $process.Dispose() }
}

function Start-WatchdogInteractiveProcess([string]$FilePath, [string[]]$Arguments, [string]$TaskLabel = "Process") {
    if (-not [System.IO.File]::Exists($FilePath)) { throw "Executable is missing: $FilePath" }
    $activeSession = Get-WatchdogActiveConsoleSessionId
    $currentSession = [System.Diagnostics.Process]::GetCurrentProcess().SessionId
    if ($activeSession -lt 0 -or $activeSession -eq $currentSession) {
        $process = Start-WatchdogHiddenProcess $FilePath $Arguments "" "" ""
        $pidValue = if ($process) { $process.Id } else { $null }
        if ($process) { $process.Dispose() }
        return [pscustomobject]@{ success=$true; sessionId=$currentSession; pid=$pidValue; interactiveBridge=$false; error="" }
    }

    $schtasks = Join-Path $env:WINDIR "System32\schtasks.exe"
    if (-not [System.IO.File]::Exists($schtasks)) { throw "Task Scheduler CLI is missing: $schtasks" }
    $safeLabel = ([regex]::Replace($TaskLabel, '[^A-Za-z0-9_-]', '')).Substring(0, [Math]::Min(24, ([regex]::Replace($TaskLabel, '[^A-Za-z0-9_-]', '')).Length))
    if (-not $safeLabel) { $safeLabel = "Process" }
    $taskName = "DevSpaceWatchdogInteractive-$safeLabel-" + [Guid]::NewGuid().ToString("N")
    $taskCommand = (ConvertTo-WatchdogNativeArgument $FilePath) + " " + ((@($Arguments) | ForEach-Object { ConvertTo-WatchdogNativeArgument ([string]$_) }) -join " ")
    $startAt = (Get-Date).AddMinutes(2).ToString("HH:mm")
    try {
        $create = Invoke-WatchdogNativeAndWait $schtasks @("/Create","/TN",$taskName,"/TR",$taskCommand,"/SC","ONCE","/ST",$startAt,"/RL","LIMITED","/IT","/F") 10000
        if ($create -ne 0) { throw "Could not create interactive launch task (exit $create)." }
        $run = Invoke-WatchdogNativeAndWait $schtasks @("/Run","/TN",$taskName) 10000
        if ($run -ne 0) { throw "Could not run interactive launch task (exit $run)." }
        return [pscustomobject]@{ success=$true; sessionId=$activeSession; pid=$null; interactiveBridge=$true; error="" }
    } finally {
        try { [void](Invoke-WatchdogNativeAndWait $schtasks @("/Delete","/TN",$taskName,"/F") 5000) } catch { }
    }
}

function New-WatchdogServiceLogPath([string]$StateDir, [string]$Service, [string]$Kind) {
    [void][System.IO.Directory]::CreateDirectory($StateDir)
    return Join-Path $StateDir ("$Service-" + (Get-Date -Format "yyyyMMdd-HHmmss") + ".$Kind.log")
}

function Invoke-WithWatchdogEnvironment($Variables, [scriptblock]$Action) {
    $before = @{}
    foreach ($key in $Variables.Keys) { $before[$key] = [Environment]::GetEnvironmentVariable($key, "Process") }
    try {
        foreach ($key in $Variables.Keys) { [Environment]::SetEnvironmentVariable($key, $Variables[$key], "Process") }
        return & $Action
    } finally {
        foreach ($key in $Variables.Keys) { [Environment]::SetEnvironmentVariable($key, $before[$key], "Process") }
    }
}

function Get-WatchdogHermesEnvironment($Config) {
    $profileHome = [string](Get-WatchdogProperty $Config 'hermesHome' '')
    if ($profileHome) {
        $prefix = [IO.Path]::GetPathRoot($profileHome)
        if (-not [IO.Path]::IsPathRooted($profileHome) -or $prefix -in @('\','/') -or $prefix -match '^[A-Za-z]:$' -or -not [IO.Directory]::Exists($profileHome)) {
            throw 'The configured Hermes home needs an existing absolute data directory.'
        }
        $profileHome = [IO.Path]::GetFullPath($profileHome)
    } else { $profileHome = Join-Path $env:LOCALAPPDATA 'hermes' }
    $values = @{
        HERMES_HOME = $profileHome
        HERMES_AGENT_ROOT = $null
    }
    $agentRoot = [string](Get-WatchdogProperty $Config 'hermesAgentWorkingDirectory' '')
    if ($agentRoot) {
        $prefix = [IO.Path]::GetPathRoot($agentRoot)
        if (-not [IO.Path]::IsPathRooted($agentRoot) -or $prefix -in @('\','/') -or $prefix -match '^[A-Za-z]:$' -or -not [IO.Directory]::Exists($agentRoot)) { throw 'The configured Hermes Agent needs an existing absolute source directory.' }
        $values['HERMES_AGENT_ROOT'] = [IO.Path]::GetFullPath($agentRoot)
    }
    $agentExecutable = [string](Get-WatchdogProperty $Config 'hermesAgentExe' '')
    if ($agentExecutable) {
        if (-not [IO.File]::Exists($agentExecutable)) { throw 'The configured Hermes Agent executable is missing.' }
        $values['PATH'] = (Split-Path $agentExecutable -Parent) + [IO.Path]::PathSeparator + $env:PATH
    }
    $caps = Get-WatchdogProperty (Get-WatchdogProperty $Config "capabilities" $null) "hermes" $null
    if ($caps) {
        $gates = [ordered]@{
            HERMES_GPT_ENABLE_CODEX="bridge"; HERMES_GPT_ENABLE_MCP="bridge"; HERMES_GPT_ENABLE_SESSION_SEARCH="readOnlyTools"
            HERMES_GPT_ENABLE_VISION="vision"; HERMES_GPT_ENABLE_WEB="web"; HERMES_GPT_ENABLE_DIAGNOSTICS="diagnostics"
            HERMES_GPT_ENABLE_CODEX_RUNNER="runner"; HERMES_GPT_ALLOW_CODEX_WRITE="runnerWrite"; HERMES_GPT_ENABLE_WRITE="workspaceWrite"
            HERMES_GPT_ENABLE_MEMORY_WRITE="memoryWrite"; HERMES_GPT_ENABLE_TERMINAL="terminal"; HERMES_GPT_OPERATOR_ENABLED="operator"
            HERMES_GPT_ENABLE_CRON="cron"; HERMES_GPT_ALLOW_CRON_WRITE="cronWrite"; HERMES_GPT_ALLOW_SKILL_WRITE="skillWrite"
            HERMES_GPT_ALLOW_PRIVATE_NETWORK="privateNetwork"
        }
        foreach ($gate in $gates.GetEnumerator()) { $values[$gate.Key] = if ([bool](Get-WatchdogProperty $caps $gate.Value $false)) { "1" } else { $null } }
        $values["HERMES_GPT_ALLOW_WRITE"] = if ([bool](Get-WatchdogProperty $caps "cronWrite" $false) -or [bool](Get-WatchdogProperty $caps "skillWrite" $false)) { "1" } else { $null }
        $roots = @(Get-WatchdogProperty $caps "allowedRoots" @())
        if ([string](Get-WatchdogProperty $caps "filesystemScope" "restricted") -eq "full") { $roots = @(@(Get-PSDrive -PSProvider FileSystem | ForEach-Object { $_.Root }) + @($roots))
            $roots = @($roots | Select-Object -Unique) }
        $rootText = $roots -join ","
        $values["HERMES_GPT_CODEX_ALLOWED_ROOTS"] = $rootText
        $values["HERMES_GPT_OPERATOR_ALLOWED_PATHS"] = $rootText
        $ownerMode = [bool](Get-WatchdogProperty $caps "ownerMode" $false)
        $values["HERMES_GPT_OPERATOR_LEVEL"] = if ($ownerMode) { "owner" } elseif ([bool](Get-WatchdogProperty $caps "workspaceWrite" $false) -or [bool](Get-WatchdogProperty $caps "runner" $false)) { "workspace" } elseif ([bool](Get-WatchdogProperty $caps "skillWrite" $false)) { "skills_config" } elseif ([bool](Get-WatchdogProperty $caps "cronWrite" $false)) { "cron" } else { "read_only" }
        $values["HERMES_GPT_OPERATOR_APPLY_MODE"] = if ([bool](Get-WatchdogProperty $caps "operatorDirect" $false)) { "direct" } else { "dry_run" }
        $values["HERMES_GPT_OWNER_ACTIVE"] = if ($ownerMode) { "1" } else { $null }
        $values["HERMES_GPT_OWNER_ACK"] = if ($ownerMode) { "I_UNDERSTAND_THIS_CAN_MUTATE_MY_MACHINE" } else { $null }
    }
    return $values
}

function Get-WatchdogNgrokCredentialPath($Config) {
    $stateDir = [System.IO.Path]::GetFullPath([string](Get-WatchdogProperty $Config "stateDir" ""))
    if (-not $stateDir) { throw "Watchdog configuration has no stateDir." }
    return Join-Path $stateDir "ngrok-auth.dpapi.json"
}

function Get-WatchdogManagedNgrokConfigPath($Config) {
    $stateDir = [System.IO.Path]::GetFullPath([string](Get-WatchdogProperty $Config "stateDir" ""))
    if (-not $stateDir) { throw "Watchdog configuration has no stateDir." }
    return Join-Path $stateDir "ngrok-managed-agent.yml"
}

function Ensure-WatchdogManagedNgrokConfig($Config) {
    $port = [int](Get-WatchdogProperty $Config "ngrokInspectorPort" 4040)
    if ($port -lt 1 -or $port -gt 65535) { throw "ngrok Inspector Port is invalid." }
    $path = Get-WatchdogManagedNgrokConfigPath $Config
    # This file is intentionally credential-free. When Watchdog owns the credential,
    # NGROK_AUTHTOKEN is injected into the child process and the user's default ngrok.yml
    # is excluded so an older account credential cannot override the selected profile.
    $content = "version: `"3`"`r`nagent:`r`n  web_addr: `"127.0.0.1:$port`"`r`n"
    $existing = if ([System.IO.File]::Exists($path)) { [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8) } else { "" }
    if ($existing -ne $content) { Write-WatchdogAtomicText $path $content }
    return $path
}

function Assert-WatchdogNgrokToken([string]$Token) {
    if ([string]::IsNullOrWhiteSpace($Token)) { throw "ngrok Auth Token is required." }
    if ($Token.Length -gt 4096 -or $Token.Contains("`r") -or $Token.Contains("`n") -or $Token.Contains([char]0)) {
        throw "ngrok Auth Token contains unsupported characters or is too long."
    }
}

function Set-WatchdogNgrokCredential($Config, [string]$Token) {
    Assert-WatchdogNgrokToken $Token
    Add-Type -AssemblyName System.Security
    $plain = [System.Text.Encoding]::UTF8.GetBytes($Token)
    $entropy = [System.Text.Encoding]::UTF8.GetBytes("DevSpaceWatchdogNgrokAuthV1")
    try {
        $protected = [System.Security.Cryptography.ProtectedData]::Protect($plain, $entropy, [System.Security.Cryptography.DataProtectionScope]::CurrentUser)
        $value = [pscustomobject][ordered]@{
            schemaVersion = 1
            scope = "CurrentUser"
            updatedUtc = ConvertTo-WatchdogIso ([DateTimeOffset]::UtcNow)
            protected = [Convert]::ToBase64String($protected)
        }
        $path = Get-WatchdogNgrokCredentialPath $Config
        Write-WatchdogAtomicJson $path $value 5
        return $path
    } finally {
        if ($plain) { [Array]::Clear($plain, 0, $plain.Length) }
    }
}

function Get-WatchdogNgrokCredential($Config) {
    $path = Get-WatchdogNgrokCredentialPath $Config
    if (-not [System.IO.File]::Exists($path)) { return "" }
    Add-Type -AssemblyName System.Security
    try {
        $record = Read-WatchdogJson $path
        if ([int](Get-WatchdogProperty $record "schemaVersion" 0) -ne 1 -or [string](Get-WatchdogProperty $record "scope" "") -ne "CurrentUser") {
            throw "Unsupported ngrok credential record."
        }
        $protected = [Convert]::FromBase64String([string](Get-WatchdogProperty $record "protected" ""))
        $entropy = [System.Text.Encoding]::UTF8.GetBytes("DevSpaceWatchdogNgrokAuthV1")
        $plain = [System.Security.Cryptography.ProtectedData]::Unprotect($protected, $entropy, [System.Security.Cryptography.DataProtectionScope]::CurrentUser)
        try { return [System.Text.Encoding]::UTF8.GetString($plain) }
        finally { if ($plain) { [Array]::Clear($plain, 0, $plain.Length) } }
    } catch {
        throw "Stored ngrok credential cannot be decrypted for the current Windows user."
    }
}

function Get-WatchdogNgrokProfileStorePath($Config) {
    $stateDir = [System.IO.Path]::GetFullPath([string](Get-WatchdogProperty $Config "stateDir" ""))
    if (-not $stateDir) { throw "Watchdog configuration has no stateDir." }
    return Join-Path $stateDir "ngrok-profiles.dpapi.json"
}

function Read-WatchdogNgrokProfileStore($Config) {
    $path = Get-WatchdogNgrokProfileStorePath $Config
    if (-not [System.IO.File]::Exists($path)) {
        return [pscustomobject][ordered]@{ schemaVersion=1; activeProfileId=""; profiles=@() }
    }
    $store = Read-WatchdogJson $path
    if ([int](Get-WatchdogProperty $store "schemaVersion" 0) -ne 1) { throw "Unsupported ngrok profile store." }
    $profiles = @(Get-WatchdogProperty $store "profiles" @())
    if ($profiles.Count -gt 20) { throw "ngrok profile store exceeds the supported profile count." }
    return [pscustomobject][ordered]@{
        schemaVersion = 1
        activeProfileId = [string](Get-WatchdogProperty $store "activeProfileId" "")
        profiles = $profiles
    }
}

function Write-WatchdogNgrokProfileStore($Config, $Store) {
    $path = Get-WatchdogNgrokProfileStorePath $Config
    Write-WatchdogAtomicJson $path ([pscustomobject][ordered]@{
        schemaVersion = 1
        activeProfileId = [string](Get-WatchdogProperty $Store "activeProfileId" "")
        profiles = @(Get-WatchdogProperty $Store "profiles" @())
    }) 5
    return $path
}

function Protect-WatchdogNgrokProfileToken([string]$Token) {
    if ([string]::IsNullOrWhiteSpace($Token)) { throw "ngrok Auth Token is required." }
    if ($Token.Length -gt 4096 -or $Token.Contains("`r") -or $Token.Contains("`n") -or $Token.Contains([char]0)) { throw "ngrok Auth Token contains unsupported characters or is too long." }
    Add-Type -AssemblyName System.Security
    $plain = [System.Text.Encoding]::UTF8.GetBytes($Token)
    $entropy = [System.Text.Encoding]::UTF8.GetBytes("DevSpaceWatchdogNgrokProfileV1")
    try {
        $protected = [System.Security.Cryptography.ProtectedData]::Protect($plain, $entropy, [System.Security.Cryptography.DataProtectionScope]::CurrentUser)
        return [Convert]::ToBase64String($protected)
    } finally { if ($plain) { [Array]::Clear($plain, 0, $plain.Length) } }
}

function Unprotect-WatchdogNgrokProfileToken([string]$ProtectedText) {
    Add-Type -AssemblyName System.Security
    try {
        $protected = [Convert]::FromBase64String($ProtectedText)
        $entropy = [System.Text.Encoding]::UTF8.GetBytes("DevSpaceWatchdogNgrokProfileV1")
        $plain = [System.Security.Cryptography.ProtectedData]::Unprotect($protected, $entropy, [System.Security.Cryptography.DataProtectionScope]::CurrentUser)
        try { return [System.Text.Encoding]::UTF8.GetString($plain) }
        finally { if ($plain) { [Array]::Clear($plain, 0, $plain.Length) } }
    } catch { throw "Stored ngrok profile token cannot be decrypted for the current Windows user." }
}

function Get-WatchdogNgrokProfiles($Config) {
    $store = Read-WatchdogNgrokProfileStore $Config
    $activeId = [string]$store.activeProfileId
    $editable = Get-WatchdogEditableConfig $Config
    $devspaceRoute = [string]$editable.devspaceRoutePath
    $hermesRoute = [string]$editable.hermesRoutePath
    return @($store.profiles | ForEach-Object {
        $domain = [string](Get-WatchdogProperty $_ "publicDomain" "")
        [pscustomobject][ordered]@{
            id = [string](Get-WatchdogProperty $_ "id" "")
            name = [string](Get-WatchdogProperty $_ "name" "")
            endpointMode = [string](Get-WatchdogProperty $_ "endpointMode" "AgentEndpoint")
            publicDomain = $domain
            internalAgentEndpoint = [string](Get-WatchdogProperty $_ "internalAgentEndpoint" "")
            devspaceUrl = if ($domain) { $domain.TrimEnd("/") + $devspaceRoute + "/mcp" } else { "" }
            hermesUrl = if ($domain) { $domain.TrimEnd("/") + $hermesRoute + "/mcp" } else { "" }
            testStatus = [string](Get-WatchdogProperty $_ "testStatus" "untested")
            testedUtc = [string](Get-WatchdogProperty $_ "testedUtc" "")
            testDetail = [string](Get-WatchdogProperty $_ "testDetail" (Get-WatchdogProperty $_ "testError" ""))
            updatedUtc = [string](Get-WatchdogProperty $_ "updatedUtc" "")
            active = ([string](Get-WatchdogProperty $_ "id" "") -eq $activeId -and -not [string]::IsNullOrWhiteSpace($activeId))
        }
    })
}

function Save-WatchdogNgrokProfile($Config, $Payload) {
    $store = Read-WatchdogNgrokProfileStore $Config
    $id = [string](Get-WatchdogProperty $Payload "id" "")
    if ($id -and $id -notmatch '^[a-f0-9]{32}$') { throw "Invalid ngrok profile id." }
    $name = ([string](Get-WatchdogProperty $Payload "name" "")).Trim()
    if ([string]::IsNullOrWhiteSpace($name) -or $name.Length -gt 64 -or $name.Contains("`r") -or $name.Contains("`n") -or $name.Contains([char]0)) { throw "ngrok profile name must be 1-64 characters without control characters." }
    $existing = $null
    if ($id) { $existing = @($store.profiles | Where-Object { [string](Get-WatchdogProperty $_ "id" "") -eq $id } | Select-Object -First 1)[0] }
    if ($id -and -not $existing) { throw "ngrok profile was not found." }
    if (-not $id -and @($store.profiles).Count -ge 20) { throw "At most 20 ngrok profiles are supported." }
    $duplicateName = @($store.profiles | Where-Object { [string](Get-WatchdogProperty $_ "id" "") -ne $id -and [string](Get-WatchdogProperty $_ "name" "") -ieq $name }).Count -gt 0
    if ($duplicateName) { throw "Another ngrok profile already uses this name." }

    $editable = Get-WatchdogEditableConfig $Config
    $editable.endpointMode = [string](Get-WatchdogProperty $Payload "endpointMode" $editable.endpointMode)
    $editable.publicDomain = [string](Get-WatchdogProperty $Payload "publicDomain" $editable.publicDomain)
    $editable.internalAgentEndpoint = [string](Get-WatchdogProperty $Payload "internalAgentEndpoint" $editable.internalAgentEndpoint)
    $validated = ConvertTo-WatchdogEditableConfig $editable $Config
    $token = [string](Get-WatchdogProperty $Payload "authToken" "")
    $protectedToken = if (-not [string]::IsNullOrWhiteSpace($token)) { Protect-WatchdogNgrokProfileToken $token } elseif ($existing) { [string](Get-WatchdogProperty $existing "protectedToken" "") } else { throw "ngrok Auth Token is required for a new profile." }
    $token = $null
    if ([string]::IsNullOrWhiteSpace($protectedToken)) { throw "ngrok profile has no stored Auth Token." }
    if (-not $id) { $id = [Guid]::NewGuid().ToString("N") }
    $record = [pscustomobject][ordered]@{
        id=$id; name=$name; endpointMode=$validated.endpointMode; publicDomain=$validated.publicDomain
        internalAgentEndpoint=$validated.internalAgentEndpoint; protectedToken=$protectedToken
        testStatus="untested"; testedUtc=""; testDetail=""
        updatedUtc=(ConvertTo-WatchdogIso ([DateTimeOffset]::UtcNow))
    }
    $profiles = New-Object System.Collections.Generic.List[object]
    foreach ($profile in @($store.profiles)) {
        if ([string](Get-WatchdogProperty $profile "id" "") -eq $id) { [void]$profiles.Add($record) } else { [void]$profiles.Add($profile) }
    }
    if (-not $existing) { [void]$profiles.Add($record) }
    $store.profiles = $profiles.ToArray()
    if ([string]$store.activeProfileId -eq $id -and $existing) { $store.activeProfileId = "" }
    [void](Write-WatchdogNgrokProfileStore $Config $store)
    return [pscustomobject]@{ success=$true; id=$id; profiles=@(Get-WatchdogNgrokProfiles $Config) }
}

function Save-WatchdogCurrentNgrokProfile($Config, $Payload) {
    $store = Read-WatchdogNgrokProfileStore $Config
    $name = ([string](Get-WatchdogProperty $Payload "name" "")).Trim()
    if ([string]::IsNullOrWhiteSpace($name) -or $name.Length -gt 64 -or $name.Contains("`r") -or $name.Contains("`n") -or $name.Contains([char]0)) { throw "ngrok profile name must be 1-64 characters without control characters." }
    $editable = Get-WatchdogEditableConfig $Config
    $matching = $store.profiles | Where-Object {
        [string](Get-WatchdogProperty $_ "endpointMode" "AgentEndpoint") -eq $editable.endpointMode -and
        [string](Get-WatchdogProperty $_ "publicDomain" "") -ieq $editable.publicDomain -and
        [string](Get-WatchdogProperty $_ "internalAgentEndpoint" "") -ieq $editable.internalAgentEndpoint
    } | Select-Object -First 1
    $id = if ($matching) { [string](Get-WatchdogProperty $matching "id" "") } else { [Guid]::NewGuid().ToString("N") }
    if (-not $matching -and @($store.profiles).Count -ge 20) { throw "At most 20 ngrok profiles are supported." }
    $duplicateName = @($store.profiles | Where-Object { [string](Get-WatchdogProperty $_ "id" "") -ne $id -and [string](Get-WatchdogProperty $_ "name" "") -ieq $name }).Count -gt 0
    if ($duplicateName) { throw "Another ngrok profile already uses this name." }

    $token = [string](Get-WatchdogProperty $Payload "authToken" "")
    $managedToken = ""
    $effectiveToken = ""
    try {
        if ([string]::IsNullOrWhiteSpace($token)) { $managedToken = Get-WatchdogNgrokCredential $Config }
        $effectiveToken = if (-not [string]::IsNullOrWhiteSpace($token)) { $token } else { $managedToken }
        $protectedToken = ""
        $credentialVerified = $false
        if (-not [string]::IsNullOrWhiteSpace($effectiveToken)) {
            Assert-WatchdogNgrokToken $effectiveToken
            $protectedToken = Protect-WatchdogNgrokProfileToken $effectiveToken
            $credentialVerified = -not [string]::IsNullOrWhiteSpace($managedToken) -and [string]::IsNullOrWhiteSpace($token)
        } elseif ($matching) {
            $protectedToken = [string](Get-WatchdogProperty $matching "protectedToken" "")
        }
        if ([string]::IsNullOrWhiteSpace($protectedToken)) {
            throw "The current ngrok account still uses an unmanaged credential. Enter its Auth Token once to save the current account securely."
        }
        $now = ConvertTo-WatchdogIso ([DateTimeOffset]::UtcNow)
        $existingStatus = if ($matching) { [string](Get-WatchdogProperty $matching "testStatus" "untested") } else { "untested" }
        $status = if ($credentialVerified -or $existingStatus -eq "ready") { "ready" } else { "untested" }
        $record = [pscustomobject][ordered]@{
            id=$id; name=$name; endpointMode=$editable.endpointMode; publicDomain=$editable.publicDomain
            internalAgentEndpoint=$editable.internalAgentEndpoint; protectedToken=$protectedToken
            testStatus=$status
            testedUtc=$(if ($status -eq "ready") { if ($matching -and (Get-WatchdogProperty $matching "testedUtc" "")) { [string](Get-WatchdogProperty $matching "testedUtc" "") } else { $now } } else { "" })
            testDetail=$(if ($status -eq "ready") { if ($credentialVerified) { "Current live account uses the Watchdog-managed credential." } else { [string](Get-WatchdogProperty $matching "testDetail" "Previously preflight-verified credential.") } } else { "Saved from the current live account; run Test after switching away to verify this stored credential." })
            updatedUtc=$now
        }
        $profiles = New-Object System.Collections.Generic.List[object]
        foreach ($profile in @($store.profiles)) {
            if ([string](Get-WatchdogProperty $profile "id" "") -eq $id) { [void]$profiles.Add($record) } else { [void]$profiles.Add($profile) }
        }
        if (-not $matching) { [void]$profiles.Add($record) }
        $store.profiles = $profiles.ToArray()
        $store.activeProfileId = $id
        [void](Write-WatchdogNgrokProfileStore $Config $store)
        return [pscustomobject]@{ success=$true; id=$id; profiles=@(Get-WatchdogNgrokProfiles $Config) }
    } finally {
        $token = $null
        $managedToken = $null
        $effectiveToken = $null
    }
}

function Remove-WatchdogNgrokProfile($Config, [string]$Id) {
    if ($Id -notmatch '^[a-f0-9]{32}$') { throw "Invalid ngrok profile id." }
    $store = Read-WatchdogNgrokProfileStore $Config
    $before = @($store.profiles).Count
    $store.profiles = @($store.profiles | Where-Object { [string](Get-WatchdogProperty $_ "id" "") -ne $Id })
    if (@($store.profiles).Count -eq $before) { throw "ngrok profile was not found." }
    if ([string]$store.activeProfileId -eq $Id) { $store.activeProfileId = "" }
    [void](Write-WatchdogNgrokProfileStore $Config $store)
    return [pscustomobject]@{ success=$true; profiles=@(Get-WatchdogNgrokProfiles $Config) }
}

function Get-WatchdogNgrokProfileForSwitch($Config, [string]$Id) {
    if ($Id -notmatch '^[a-f0-9]{32}$') { throw "Invalid ngrok profile id." }
    $store = Read-WatchdogNgrokProfileStore $Config
    $profile = @($store.profiles | Where-Object { [string](Get-WatchdogProperty $_ "id" "") -eq $Id } | Select-Object -First 1)[0]
    if (-not $profile) { throw "ngrok profile was not found." }
    return [pscustomobject]@{
        id=$Id; name=[string](Get-WatchdogProperty $profile "name" "")
        endpointMode=[string](Get-WatchdogProperty $profile "endpointMode" "AgentEndpoint")
        publicDomain=[string](Get-WatchdogProperty $profile "publicDomain" "")
        internalAgentEndpoint=[string](Get-WatchdogProperty $profile "internalAgentEndpoint" "")
        authToken=(Unprotect-WatchdogNgrokProfileToken ([string](Get-WatchdogProperty $profile "protectedToken" "")))
    }
}

function Set-WatchdogNgrokActiveProfile($Config, [string]$Id) {
    $store = Read-WatchdogNgrokProfileStore $Config
    if ($Id -and -not @($store.profiles | Where-Object { [string](Get-WatchdogProperty $_ "id" "") -eq $Id }).Count) { throw "ngrok profile was not found." }
    $store.activeProfileId = $Id
    [void](Write-WatchdogNgrokProfileStore $Config $store)
}

function Set-WatchdogNgrokProfileTestState($Config, [string]$Id, [string]$Status, [string]$Detail = "") {
    if ($Id -notmatch '^[a-f0-9]{32}$') { throw "Invalid ngrok profile id." }
    if ($Status -notin @("untested", "ready", "failed", "switch_only")) { throw "Invalid ngrok profile test status." }
    $store = Read-WatchdogNgrokProfileStore $Config
    $found = $false
    $safeDetail = if ($Detail) { (Protect-WatchdogText $Detail) -replace '[\r\n]+',' ' } else { "" }
    if ($safeDetail.Length -gt 300) { $safeDetail = $safeDetail.Substring(0, 300) }
    $profiles = @($store.profiles | ForEach-Object {
        if ([string](Get-WatchdogProperty $_ "id" "") -eq $Id) {
            $found = $true
            $copy = Copy-WatchdogObject $_
            Set-WatchdogProperty $copy "testStatus" $Status
            Set-WatchdogProperty $copy "testedUtc" $(if ($Status -eq "untested") { "" } else { ConvertTo-WatchdogIso ([DateTimeOffset]::UtcNow) })
            Set-WatchdogProperty $copy "testDetail" $(if ($Status -eq "untested") { "" } else { $safeDetail })
            $copy
        } else { $_ }
    })
    if (-not $found) { throw "ngrok profile was not found." }
    $store.profiles = $profiles
    [void](Write-WatchdogNgrokProfileStore $Config $store)
}

function Get-WatchdogEphemeralLoopbackPort {
    $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
    try {
        $listener.Start()
        return [int]$listener.LocalEndpoint.Port
    } finally { $listener.Stop() }
}

function Test-WatchdogNgrokProfile($Config, [string]$Id) {
    $profile = Get-WatchdogNgrokProfileForSwitch $Config $Id
    $process = $null
    $stdoutPath = $null
    $stderrPath = $null
    $temporaryAgentConfigPath = $null
    try {
        if ($profile.endpointMode -ne "AgentEndpoint") {
            $detail = "CloudEndpoint profiles require their cloud Traffic Policy and endpoint resource, so they are verified during the real switch instead of a parallel local tunnel test."
            Set-WatchdogNgrokProfileTestState $Config $Id "switch_only" $detail
            return [pscustomobject]@{ success=$true; status="switch_only"; message=$detail; profiles=@(Get-WatchdogNgrokProfiles $Config) }
        }
        Assert-WatchdogNgrokToken ([string]$profile.authToken)
        $ngrok = [string](Get-WatchdogProperty $Config "ngrokPath" "")
        if (-not [System.IO.File]::Exists($ngrok)) { throw "ngrok executable is missing." }
        $upstreamPort = [int](Get-WatchdogProperty $Config "publicUpstreamPort" (Get-WatchdogProperty $Config "routerPort" 0))
        if ($upstreamPort -lt 1) { throw "Router upstream port is invalid." }
        $inspectorPort = Get-WatchdogEphemeralLoopbackPort
        $stateDir = [System.IO.Path]::GetFullPath([string](Get-WatchdogProperty $Config "stateDir" ""))
        $stamp = [Guid]::NewGuid().ToString("N")
        $stdoutPath = Join-Path $stateDir "ngrok-profile-test-$stamp.out.log"
        $stderrPath = Join-Path $stateDir "ngrok-profile-test-$stamp.err.log"
        if ([bool](Get-WatchdogProperty $Config "ngrokWebAddrSupported" $false)) {
            $arguments = @("http", "http://127.0.0.1:$upstreamPort", "--url", [string]$profile.publicDomain, "--web-addr", "127.0.0.1:$inspectorPort", "--log", "stdout")
        } else {
            # Current ngrok v3 builds may expose agent.web_addr only through YAML rather than `ngrok http --web-addr`.
            # Use an isolated temporary config so the candidate gets its own local inspector without touching the live agent.
            $temporaryAgentConfigPath = Join-Path $stateDir "ngrok-profile-test-$stamp.yml"
            $temporaryAgentConfig = "version: `"3`"`r`nagent:`r`n  web_addr: `"127.0.0.1:$inspectorPort`"`r`n"
            Write-WatchdogAtomicText $temporaryAgentConfigPath $temporaryAgentConfig
            $configCheck = Invoke-WatchdogNativeAndWait $ngrok @("config", "check", "--config", $temporaryAgentConfigPath) 10000
            if ($configCheck -ne 0) {
                $detail = "This ngrok binary does not accept an isolated v3 agent.web_addr override; verify this profile during the real switch."
                Set-WatchdogNgrokProfileTestState $Config $Id "switch_only" $detail
                return [pscustomobject]@{ success=$true; status="switch_only"; message=$detail; profiles=@(Get-WatchdogNgrokProfiles $Config) }
            }
            $arguments = @("http", "http://127.0.0.1:$upstreamPort", "--url", [string]$profile.publicDomain, "--config", $temporaryAgentConfigPath, "--log", "stdout")
        }
        $environment = @{ NGROK_AUTHTOKEN = [string]$profile.authToken }
        $process = Invoke-WithWatchdogEnvironment $environment { Start-WatchdogHiddenProcess $ngrok $arguments (Split-Path -Parent $ngrok) $stdoutPath $stderrPath }
        $environment["NGROK_AUTHTOKEN"] = $null
        $deadline = [DateTimeOffset]::UtcNow.AddSeconds(15)
        $matched = $false
        do {
            if ($process.HasExited) { throw "ngrok rejected the candidate credential/domain before the tunnel became ready." }
            $probe = Invoke-WatchdogHttpRequest "http://127.0.0.1:$inspectorPort/api/tunnels" "GET" "" 2 -Local
            if ($probe.reachable -and $probe.status -eq 200) {
                try {
                    $payload = $probe.body | ConvertFrom-Json
                    $targetOrigin = ([Uri]$profile.publicDomain).GetLeftPart([UriPartial]::Authority)
                    $matched = @($payload.tunnels | Where-Object { ([string]$_.public_url).TrimEnd("/") -ieq $targetOrigin.TrimEnd("/") }).Count -gt 0
                } catch { $matched = $false }
                if ($matched) { break }
            }
            Start-Sleep -Milliseconds 300
        } while ([DateTimeOffset]::UtcNow -lt $deadline)
        if (-not $matched) { throw "ngrok candidate tunnel did not bind the saved domain within 15 seconds." }
        Set-WatchdogNgrokProfileTestState $Config $Id "ready"
        $safe = @(Get-WatchdogNgrokProfiles $Config | Where-Object { $_.id -eq $Id } | Select-Object -First 1)[0]
        return [pscustomobject]@{
            success=$true; status="ready"; message="Candidate Auth Token and Development Domain opened a parallel ngrok tunnel successfully. The live stack was not switched."
            devspaceUrl=$safe.devspaceUrl; hermesUrl=$safe.hermesUrl; profiles=@(Get-WatchdogNgrokProfiles $Config)
        }
    } catch {
        $detail = Protect-WatchdogText $_.Exception.Message
        try { Set-WatchdogNgrokProfileTestState $Config $Id "failed" $detail } catch { }
        return [pscustomobject]@{ success=$false; status="failed"; message=$detail; profiles=@(Get-WatchdogNgrokProfiles $Config) }
    } finally {
        if ($process) {
            try { if (-not $process.HasExited) { Stop-Process -Id $process.Id -Force -ErrorAction Stop } } catch { }
            try { $process.Dispose() } catch { }
        }
        foreach ($path in @($stdoutPath, $stderrPath, $temporaryAgentConfigPath)) { if ($path) { try { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue } catch { } } }
        if ($profile) { $profile.authToken = $null }
    }
}

function Get-WatchdogNgrokSwitchSnapshot([string]$ConfigPath, $Config) {
    $deadline = [DateTimeOffset]::UtcNow.AddSeconds(30)
    do {
        Start-Sleep -Seconds 2
        $snapshot = Get-WatchdogHealthSnapshot -ConfigPath $ConfigPath
        $ready = [bool](Get-WatchdogProperty $snapshot.services.ngrok "healthy" $false)
    } while (-not $ready -and [DateTimeOffset]::UtcNow -lt $deadline)
    if (-not $ready) { throw "ngrok did not become locally healthy within 30 seconds." }
    # Public verification runs once, after the local agent is ready. Preserve
    # per-service diagnostics so a rollback explains exactly which MCP path failed.
    $snapshot = Get-WatchdogHealthSnapshot -ConfigPath $ConfigPath -IncludePublic
    $failures = @()
    $ngrokHealth = Get-WatchdogProperty $snapshot.services "ngrok" $null
    if (-not [bool](Get-WatchdogProperty $ngrokHealth "healthy" $false)) {
        $failures += "ngrok local tunnel unhealthy: $([string](Get-WatchdogProperty $ngrokHealth 'error' 'unknown ngrok health failure'))"
    }
    foreach ($service in @("devspace", "hermes")) {
        if (-not (Test-WatchdogServiceEnabled $service $Config)) { continue }
        $publicHealth = Get-WatchdogProperty $snapshot.public $service $null
        if ([bool](Get-WatchdogProperty $publicHealth "protocolHealthy" $false)) { continue }
        $status = [int](Get-WatchdogProperty $publicHealth "status" 0)
        $behavior = [string](Get-WatchdogProperty $publicHealth "behavior" "unknown")
        $error = [string](Get-WatchdogProperty $publicHealth "error" "MCP verification failed")
        $failures += "$service public MCP verification failed: status=$status; behavior=$behavior; error=$error"
    }
    if ($failures.Count) { throw ("ngrok public MCP verification failed: " + ($failures -join "; ")) }
    return $snapshot
}

function Invoke-WatchdogNgrokAccountSwitch([string]$ConfigPath, $Payload, $Desired, [string]$ActiveProfileId = "", $PreviousAccount = $null) {
    if ([string](Get-WatchdogProperty $Payload "confirmation" "") -ne "SWITCH NGROK") { throw "SWITCH NGROK confirmation is required." }
    $oldConfig = Read-WatchdogJson $ConfigPath
    $editable = Get-WatchdogEditableConfig $oldConfig
    foreach ($field in @("publicDomain", "endpointMode", "internalAgentEndpoint")) {
        $editable.$field = [string](Get-WatchdogProperty $Payload $field $editable.$field)
    }
    $editable = ConvertTo-WatchdogEditableConfig $editable $oldConfig
    $impact = New-WatchdogConfigImpact $oldConfig $editable
    Assert-WatchdogRouterCanStop $oldConfig $ConfigPath
    $credentialPath = Get-WatchdogNgrokCredentialPath $oldConfig
    $oldCredential = if ([System.IO.File]::Exists($credentialPath)) { [System.IO.File]::ReadAllText($credentialPath, [System.Text.Encoding]::UTF8) } else { $null }
    $applied = $null
    $activeConfig = $oldConfig
    $stopped = @()
    $started = @()
    try {
        if ($PreviousAccount) {
            if ($null -ne $PreviousAccount.credential) { Write-WatchdogAtomicText $credentialPath ([string]$PreviousAccount.credential) }
            elseif ([System.IO.File]::Exists($credentialPath)) { [System.IO.File]::Delete($credentialPath) }
        } else {
            Assert-WatchdogNgrokToken ([string](Get-WatchdogProperty $Payload "authToken" ""))
            # Keep the original DPAPI record (or absence, for ngrok.yml credentials).
            # Restore attempts never overwrite this recovery point.
            $previous = [pscustomobject]@{
                schemaVersion=1; configPath=[System.IO.Path]::GetFullPath($ConfigPath); machineSlug=$oldConfig.machineSlug
                timestamp=ConvertTo-WatchdogIso ([DateTimeOffset]::UtcNow)
                config=Get-WatchdogEditableConfig $oldConfig; credential=$oldCredential
                activeProfileId=(Read-WatchdogNgrokProfileStore $oldConfig).activeProfileId
            }
            Write-WatchdogAtomicJson (Join-Path $oldConfig.stateDir "ngrok-previous-account.json") $previous 10
            [void](Set-WatchdogNgrokCredential $oldConfig ([string](Get-WatchdogProperty $Payload "authToken" "")))
        }
        # Credential rotation is also valid when all editable fields are unchanged.
        if (@($impact.changes).Count) {
            $applied = Set-WatchdogConfiguration $ConfigPath $editable
            $activeConfig = $applied.config
        }
        # An ngrok account/profile switch changes the public connectivity boundary.
        # Restart every enabled core service so process state, public-base settings,
        # connectors, and Dashboard uptime all begin from the same switch boundary.
        $targets = @(@("devspace", "hermes", "router", "ngrok") | Where-Object { Test-WatchdogServiceEnabled $_ $oldConfig })
        Set-WatchdogProperty $impact "requiresServiceRestart" $targets
        foreach ($service in @("ngrok", "router", "devspace", "hermes")) {
            if ($service -notin $targets -or -not (Test-WatchdogServiceEnabled $service $oldConfig)) { continue }
            $result = Stop-WatchdogManagedService $service $oldConfig
            if (-not $result.success) { throw "Could not stop $service for account switch: $($result.error)" }
            $stopped += $service
        }
        foreach ($service in @("devspace", "hermes", "router", "ngrok")) {
            if ($service -notin $stopped -or [string](Get-WatchdogProperty $Desired $service "running") -ne "running") { continue }
            $result = Start-WatchdogManagedService $service $ConfigPath $activeConfig
            if (-not $result.success) { throw "Could not start $service for account switch: $($result.error)" }
            $started += $service
        }
        $snapshot = Get-WatchdogNgrokSwitchSnapshot $ConfigPath $activeConfig
        Write-WatchdogEvent ([string]$activeConfig.stateDir) $activeConfig "ngrok" "account_switch" "user request" "credential/domain switch" "verified; token redacted"
        Set-WatchdogNgrokActiveProfile $activeConfig $ActiveProfileId
        if ($ActiveProfileId) { Set-WatchdogNgrokProfileTestState $activeConfig $ActiveProfileId "ready" }
        return [pscustomobject]@{
            config=$activeConfig; snapshot=$snapshot
            result=[pscustomobject]@{
                success=$true; backupId=$(if ($applied) { $applied.backup.id } else { $null }); impact=$impact
                credentialStorage="Windows DPAPI CurrentUser"
                devspaceUrl=$editable.publicDomain.TrimEnd("/") + $editable.devspaceRoutePath + "/mcp"
                hermesUrl=$editable.publicDomain.TrimEnd("/") + $editable.hermesRoutePath + "/mcp"
                requiresChatGptReconnect=[bool]$impact.requiresChatGptReconnect
            }
        }
    } catch {
        $switchError = Protect-WatchdogText $_.Exception.Message
        $rollbackErrors = @()
        $filesRestored = -not [bool]$_.Exception.Data["WatchdogRollbackNeedsAttention"]
        if (-not $filesRestored) { $rollbackErrors += "configuration apply rollback did not complete" }
        $blockedStarts = @()
        foreach ($service in @("ngrok", "router", "devspace", "hermes")) {
            if ($service -notin $started) { continue }
            $result = Stop-WatchdogManagedService $service $activeConfig
            if (-not $result.success) { $rollbackErrors += "stop new $service`: $($result.error)"; $blockedStarts += $service }
        }
        try {
            if ($null -ne $oldCredential) { Write-WatchdogAtomicText $credentialPath $oldCredential }
            elseif ([System.IO.File]::Exists($credentialPath)) { [System.IO.File]::Delete($credentialPath) }
        } catch { $rollbackErrors += "restore credential: $($_.Exception.Message)"; $filesRestored = $false }
        if ($applied) {
            try { [void](Restore-WatchdogConfigurationBackup $ConfigPath ([string]$applied.backup.id)) }
            catch { $rollbackErrors += "restore configuration: $($_.Exception.Message)"; $filesRestored = $false }
        }
        if ($filesRestored) {
            foreach ($service in @("devspace", "hermes", "router", "ngrok")) {
                if ($service -notin $stopped -or $service -in $blockedStarts -or [string](Get-WatchdogProperty $Desired $service "running") -ne "running") { continue }
                $result = Start-WatchdogManagedService $service $ConfigPath $oldConfig
                if (-not $result.success) { $rollbackErrors += "restart old $service`: $($result.error)" }
            }
        }
        if (-not $rollbackErrors.Count -and "ngrok" -in $stopped -and [string](Get-WatchdogProperty $Desired "ngrok" "running") -eq "running") {
            try { [void](Get-WatchdogNgrokSwitchSnapshot $ConfigPath $oldConfig) }
            catch { $rollbackErrors += "verify restored ngrok: $($_.Exception.Message)" }
        }
        if ($rollbackErrors.Count) {
            $failure = New-Object System.InvalidOperationException("ngrok switch failed and rollback needs operator attention: $switchError; $($rollbackErrors -join '; ')")
            $failure.Data["WatchdogRollbackNeedsAttention"] = $true
            throw $failure
        }
        throw "ngrok account/domain switch was rolled back: $switchError"
    }
}

function Invoke-WatchdogNgrokSwitch([string]$ConfigPath, $Payload, $Desired, [switch]$SavedProfile) {
    if (-not $SavedProfile -and [string](Get-WatchdogProperty $Payload "confirmation" "") -eq "RESTORE PREVIOUS NGROK") {
        $config = Read-WatchdogJson $ConfigPath
        $previousPath = Join-Path $config.stateDir "ngrok-previous-account.json"
        if (-not [System.IO.File]::Exists($previousPath)) { throw "No previous ngrok account is saved. Enter the previous domain and Auth Token in Quick switch." }
        $previous = Read-WatchdogJson $previousPath
        if ([int](Get-WatchdogProperty $previous "schemaVersion" 0) -ne 1 -or
            [string](Get-WatchdogProperty $previous "configPath" "") -ne [System.IO.Path]::GetFullPath($ConfigPath) -or
            [string](Get-WatchdogProperty $previous "machineSlug" "") -ne [string]$config.machineSlug -or
            -not $previous.PSObject.Properties["credential"]) { throw "Previous ngrok account does not match this installation." }
        $restorePayload = [pscustomobject]@{
            confirmation="SWITCH NGROK"; publicDomain=$previous.config.publicDomain
            endpointMode=$previous.config.endpointMode; internalAgentEndpoint=$previous.config.internalAgentEndpoint
        }
        return Invoke-WatchdogNgrokAccountSwitch $ConfigPath $restorePayload $Desired ([string]$previous.activeProfileId) $previous
    }
    if (-not $SavedProfile) { return Invoke-WatchdogNgrokAccountSwitch $ConfigPath $Payload $Desired }
    if ([string](Get-WatchdogProperty $Payload "confirmation" "") -ne "SWITCH NGROK PROFILE") { throw "SWITCH NGROK PROFILE confirmation is required." }
    $config = Read-WatchdogJson $ConfigPath
    $profile = Get-WatchdogNgrokProfileForSwitch $config ([string](Get-WatchdogProperty $Payload "id" ""))
    try {
        $switchPayload = [pscustomobject]@{
            confirmation="SWITCH NGROK"; authToken=$profile.authToken
            publicDomain=$profile.publicDomain; endpointMode=$profile.endpointMode; internalAgentEndpoint=$profile.internalAgentEndpoint
        }
        $outcome = Invoke-WatchdogNgrokAccountSwitch $ConfigPath $switchPayload $Desired $profile.id
        Set-WatchdogProperty $outcome.result "profileId" $profile.id
        Set-WatchdogProperty $outcome.result "profileName" $profile.name
        return $outcome
    } finally {
        $profile.authToken = $null
        if ($switchPayload) { $switchPayload.authToken = $null }
    }
}

function Start-WatchdogManagedService([string]$Service, [string]$ConfigPath, $Config) {
    $serviceLease = $null
    try {
        $serviceLease = Enter-StackOperation -InstallDir (Split-Path $ConfigPath -Parent)
        if (-not (Test-WatchdogServiceEnabled $Service $Config)) { throw "$Service is disabled in configuration." }
        $stateDir = [System.IO.Path]::GetFullPath([string]$Config.stateDir)
        $outPath = New-WatchdogServiceLogPath $stateDir $Service "out"
        $errPath = New-WatchdogServiceLogPath $stateDir $Service "err"
        $process = $null
        switch ($Service) {
            "devspace" {
                $node = [string]$Config.nodePath; $cli = [string]$Config.cliPath
                if (-not [System.IO.File]::Exists($cli)) { throw "DevSpace CLI is missing: $cli" }
                $caps = Get-WatchdogProperty (Get-WatchdogProperty $Config "capabilities" $null) "devspace" $null
                $environment = @{
                    DEVSPACE_CONFIG_DIR = $stateDir
                    PORT = [string]$Config.port
                    DEVSPACE_TRUST_PROXY = "true"
                    DEVSPACE_PUBLIC_BASE_URL = [string]$Config.publicBaseUrl
                    DEVSPACE_TOOL_MODE = [string](Get-WatchdogProperty $caps "toolMode" "minimal")
                    DEVSPACE_WIDGETS = [string](Get-WatchdogProperty $caps "widgets" "off")
                    DEVSPACE_MCP_TRANSPORT = [string](Get-WatchdogProperty $caps "mcpTransport" "stateful")
                    DEVSPACE_SKILLS = if ([bool](Get-WatchdogProperty $caps "skills" $false)) { "1" } else { "0" }
                    DEVSPACE_SUBAGENTS = if ([bool](Get-WatchdogProperty $caps "subagents" $false)) { "1" } else { "0" }
                }
                $process = Invoke-WithWatchdogEnvironment $environment { Start-WatchdogHiddenProcess $node @($cli, "serve") (Split-Path -Parent $cli) $outPath $errPath }
            }
            "hermes" {
                $python = [string]$Config.hermesPython; $server = [string]$Config.hermesServer
                if (-not [System.IO.File]::Exists($server)) { throw "Hermes server is missing: $server" }
                $working = [string](Get-WatchdogProperty $Config "hermesWorkingDirectory" (Split-Path -Parent $server))
                $environment = Get-WatchdogHermesEnvironment $Config
                $process = Invoke-WithWatchdogEnvironment $environment { Start-WatchdogHiddenProcess $python @($server, "--http", "--host", "127.0.0.1", "--port", [string]$Config.hermesPort) $working $outPath $errPath }
            }
            "router" {
                $node = [string]$Config.nodePath; $router = [string]$Config.routerPath
                if (-not [System.IO.File]::Exists($router)) { throw "Router is missing: $router" }
                [void](Get-WatchdogRouterControlDirectory $stateDir -Create)
                $process = Start-WatchdogHiddenProcess $node @($router, $ConfigPath, '--managed-shutdown') (Split-Path -Parent $router) $outPath $errPath
            }
            "ngrok" {
                $ngrok = [string]$Config.ngrokPath
                $upstreamPort = [int](Get-WatchdogProperty $Config "publicUpstreamPort" $Config.routerPort)
                $storedToken = Get-WatchdogNgrokCredential $Config
                $arguments = @("http", "http://127.0.0.1:$upstreamPort", "--url", [string]$Config.ngrokAgentBaseUrl)
                if ($storedToken) {
                    # A Watchdog-managed credential must never be combined with the user's
                    # default ngrok.yml, because that file may belong to a different account.
                    $arguments += @("--config", (Ensure-WatchdogManagedNgrokConfig $Config))
                } else {
                    $webSupported = [bool](Get-WatchdogProperty $Config "ngrokWebAddrSupported" $false)
                    if (-not $webSupported -and [int](Get-WatchdogProperty $Config "ngrokInspectorPort" 4040) -ne 4040) { throw "ngrok --web-addr support is not confirmed; ngrok Inspector Port must remain 4040." }
                    if ($webSupported) { $arguments += @("--web-addr", "127.0.0.1:$([int]$Config.ngrokInspectorPort)") }
                }
                if ([string](Get-WatchdogProperty $Config "ngrokBinding" "")) { $arguments += @("--binding", [string]$Config.ngrokBinding) }
                $arguments += @("--log", "stdout")
                $environment = @{}
                if ($storedToken) { $environment["NGROK_AUTHTOKEN"] = $storedToken }
                $process = Invoke-WithWatchdogEnvironment $environment { Start-WatchdogHiddenProcess $ngrok $arguments (Split-Path -Parent $ngrok) $outPath $errPath }
                $storedToken = $null
            }
            default { throw "Unknown service: $Service" }
        }
        return [pscustomobject]@{ success=$true; pid=if ($process) { $process.Id } else { $null }; error="" }
    } catch {
        return [pscustomobject]@{ success=$false; pid=$null; error=(Protect-WatchdogText $_.Exception.Message) }
    } finally { Exit-StackOperation $serviceLease }
}

function Get-WatchdogProcessTreeOrder([int[]]$RootPids, $Processes) {
    $ordered = New-Object System.Collections.Generic.List[int]
    $seen = @{}
    function Add-WatchdogChildren([int]$Parent) {
        if ($script:WatchdogTreeSeen[$Parent]) { return }
        $script:WatchdogTreeSeen[$Parent] = $true
        $parentProcess = @($script:WatchdogTreeProcesses | Where-Object { [int]$_.ProcessId -eq $Parent })
        if ($parentProcess.Count -ne 1 -or -not $parentProcess[0].CreationDate) { throw "Cannot verify process identity $Parent." }
        foreach ($child in @($script:WatchdogTreeProcesses | Where-Object { [int]$_.ParentProcessId -eq $Parent })) {
            if (-not $child.CreationDate -or ([datetime]$child.CreationDate) -lt ([datetime]$parentProcess[0].CreationDate)) {
                throw "Cannot verify parent identity for child $($child.ProcessId)."
            }
            Add-WatchdogChildren ([int]$child.ProcessId)
        }
        $script:WatchdogTreeOrder.Add($Parent)
    }
    $script:WatchdogTreeSeen = $seen
    $script:WatchdogTreeProcesses = $Processes
    $script:WatchdogTreeOrder = $ordered
    try {
        foreach ($root in $RootPids) { Add-WatchdogChildren $root }
        return @($ordered)
    } finally { Remove-Variable WatchdogTreeSeen,WatchdogTreeProcesses,WatchdogTreeOrder -Scope Script -ErrorAction SilentlyContinue }
}

function Stop-WatchdogProcessTree([object[]]$Roots, [object[]]$Processes) {
    $stopProcesses = New-Object System.Collections.Generic.List[object]
    try {
        $rootPids = @()
        foreach ($root in $Roots) {
            if (-not $root.CreationDate -or [int]$root.ProcessId -le 0 -or [int]$root.ProcessId -eq $PID) { throw 'Invalid planned process identity.' }
            $current = @($Processes | Where-Object { [int]$_.ProcessId -eq [int]$root.ProcessId })
            if (-not $current.Count) { throw "Planned process $($root.ProcessId) disappeared; its descendants cannot be verified." }
            if ($current.Count -ne 1 -or -not $current[0].CreationDate -or
                [Math]::Abs((([datetime]$current[0].CreationDate).ToUniversalTime() - ([datetime]$root.CreationDate).ToUniversalTime()).Ticks) -ge 10) {
                throw "Planned process identity changed for PID $($root.ProcessId); refusing to stop it."
            }
            $rootPids += [int]$root.ProcessId
        }
        foreach ($processId in Get-WatchdogProcessTreeOrder $rootPids $Processes) {
            if ($processId -le 0 -or $processId -eq $PID) { throw "Refusing to stop invalid or current process $processId." }
            $observed = @($Processes | Where-Object { [int]$_.ProcessId -eq $processId })[0]
            try { $process = Get-Process -Id $processId -ErrorAction Stop }
            catch {
                if ($_.FullyQualifiedErrorId -like 'NoProcessFoundForGivenId*') { continue }
                throw
            }
            if (-not $process) { throw "Cannot open process $processId." }
            $stopProcesses.Add($process)
            # Retain the same kernel handle for identity, termination and exit proof.
            if ($process.Handle -eq [IntPtr]::Zero -or
                [Math]::Abs(($process.StartTime.ToUniversalTime() - ([datetime]$observed.CreationDate).ToUniversalTime()).Ticks) -ge 10) {
                throw "Process identity changed for PID $processId; refusing to stop it."
            }
        }
        foreach ($process in $stopProcesses) {
            try { if (-not $process.HasExited) { $process.Kill() } }
            catch { if (-not $process.HasExited) { throw } }
            if (-not $process.WaitForExit(3000)) { throw "Process $($process.Id) did not exit; service stop is incomplete." }
        }
    } finally {
        foreach ($process in $stopProcesses) { $process.Dispose() }
    }
}

function Get-WatchdogIdleRouterIdentity($Config, [string]$ConfigPath, [object[]]$Processes) {
    $roots = @($Processes | Where-Object { Test-WatchdogManagedProcess $_ 'router' $Config })
    if ($roots.Count -ne 1 -or -not (Test-WatchdogCommandToken $roots[0].CommandLine $Config.routerPath) -or
        -not (Test-WatchdogCommandToken $roots[0].CommandLine $ConfigPath)) {
        throw 'Cannot identify a unique Router for this configuration. Update deferred.'
    }
    $health = Get-WatchdogServiceHealth 'router' $Config $Processes
    $identity = Get-WatchdogTransportIdentity $health
    if (-not $health.enabled -or -not $health.healthy -or -not $identity -or $health.pid -ne $roots[0].ProcessId) {
        throw 'Cannot verify the running Router listener. Update deferred.'
    }
    $metrics = $health.connections
    if ($metrics -isnot [System.Management.Automation.PSCustomObject] -or -not $metrics.PSObject.Properties['services'] -or
        $metrics.services -isnot [System.Management.Automation.PSCustomObject]) {
        throw 'Router request counts unavailable. Update deferred.'
    }
    $counters = @($metrics)
    foreach ($service in $metrics.services.PSObject.Properties) {
        if ($service.Value -isnot [System.Management.Automation.PSCustomObject]) { throw 'Invalid Router service metrics. Update deferred.' }
        $counters += $service.Value
    }
    foreach ($counter in $counters) {
        $field = $counter.PSObject.Properties['activeRequests']
        if (-not $field -or ($field.Value -isnot [int] -and $field.Value -isnot [long]) -or $field.Value -ne 0) {
            throw 'Router has active requests or unverified request counts. Update deferred.'
        }
    }
    $channel = $metrics.PSObject.Properties['shutdownId']
    if (-not $channel -or $channel.Value -isnot [string] -or $channel.Value -cnotmatch '\A[a-f0-9]{32}\z') {
        throw 'The running Router does not support confirmed graceful shutdown. Leave it running until a normal maintenance shutdown.'
    }
    return "$identity/$($health.port)/$($channel.Value)"
}

function Assert-WatchdogRouterCanStop($Config, [string]$ConfigPath) {
    if (-not (Test-WatchdogServiceEnabled 'router' $Config)) { return }
    $inventory = @(Get-CimInstance Win32_Process -ErrorAction Stop)
    $layer = Get-WatchdogProcessLayer 'router' $Config $inventory
    if ($layer.identityConflict) { throw 'Router listener changed. No services were stopped.' }
    if ($layer.processFound) {
        [void](Get-WatchdogIdleRouterIdentity $Config $ConfigPath $inventory)
        [void](Get-WatchdogRouterControlDirectory $Config.stateDir)
    }
}

function Get-WatchdogRouterControlDirectory([string]$StateDir, [switch]$Create) {
    $path = Join-Path ([IO.Path]::GetFullPath($StateDir)) 'router-control'
    if ($path.StartsWith('\\') -or ([IO.File]::GetAttributes($StateDir) -band [IO.FileAttributes]::ReparsePoint)) {
        throw 'Router control requires a local state directory.'
    }
    $account = [Security.Principal.WindowsIdentity]::GetCurrent().User
    $network = [Security.Principal.SecurityIdentifier]::new('S-1-5-2')
    $security = [Security.AccessControl.DirectorySecurity]::new()
    # The token's default owner can be a group even for a local directory.
    $security.SetOwner($account)
    $security.SetAccessRuleProtection($true,$false)
    $security.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($network,'FullControl','ContainerInherit, ObjectInherit','None','Deny'))
    $security.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($account,'FullControl','ContainerInherit, ObjectInherit','None','Allow'))
    $dir = [IO.DirectoryInfo]::new($path)
    if ($Create -and -not $dir.Exists) {
        if ($PSVersionTable.PSEdition -eq 'Desktop') { $dir.Create($security) }
        else { [IO.FileSystemAclExtensions]::Create($dir, $security) }
    }
    # A Node parent may pass the other PowerShell edition's module path.
    $actual = if ($PSVersionTable.PSEdition -eq 'Desktop') { $dir.GetAccessControl() }
              else { [IO.FileSystemAclExtensions]::GetAccessControl($dir) }
    if (([IO.File]::GetAttributes($path) -band [IO.FileAttributes]::ReparsePoint) -or
        $actual.GetOwner([Security.Principal.SecurityIdentifier]) -ne $account -or
        $actual.GetSecurityDescriptorSddlForm('Access') -cne $security.GetSecurityDescriptorSddlForm('Access')) {
        throw 'Router control directory has an unexpected owner or permissions.'
    }
    return $path
}

function Request-WatchdogRouterExit($Root, [string]$ShutdownId, [string]$StateDir) {
    $directory = Get-WatchdogRouterControlDirectory $StateDir
    $process = Get-Process -Id $Root.ProcessId -ErrorAction Stop
    try {
        if ($process.Handle -eq [IntPtr]::Zero -or -not $Root.CreationDate -or
            [Math]::Abs(($process.StartTime.ToUniversalTime() - ([datetime]$Root.CreationDate).ToUniversalTime()).Ticks) -ge 10) {
            throw 'Router process changed before shutdown.'
        }
        $request = Join-Path $directory "stop-$ShutdownId-$([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())-$([guid]::NewGuid().ToString('N'))"
        [void][IO.Directory]::CreateDirectory($request)
        try {
            $timeout = [Diagnostics.Stopwatch]::StartNew()
            while (-not $process.WaitForExit(50)) {
                if ([IO.Directory]::Exists("$request.refused")) { throw 'Router refused shutdown. Active requests were preserved.' }
                if ($timeout.ElapsedMilliseconds -ge 5000) { throw 'Router shutdown timed out. Restart cancelled.' }
            }
            if ($process.ExitCode -ne 0 -or -not [IO.Directory]::Exists("$request.accepted")) {
                throw 'Router did not confirm a clean exit.'
            }
            [IO.Directory]::Delete("$request.accepted")
        } finally {
            # Leave an unconfirmed acceptance on disk so rollback will not race a pending exit.
            foreach ($name in @($request,"$request.refused")) {
                if ([IO.Directory]::Exists($name)) { [IO.Directory]::Delete($name) }
            }
        }
    } finally { $process.Dispose() }
}

function Stop-WatchdogManagedService([string]$Service, $Config, $RecoveryHealth = $null, $RouterPlan = $null) {
    $serviceLease = $null
    try {
        $serviceInstallDir = if ([string](Get-WatchdogProperty $Config 'configPath' '')) { Split-Path ([string]$Config.configPath) -Parent } else { [string]$Config.stateDir }
        $serviceLease = Enter-StackOperation -InstallDir $serviceInstallDir
        $processes = @(Get-CimInstance Win32_Process -ErrorAction Stop)
        $layer = Get-WatchdogProcessLayer $Service $Config $processes
        if ($layer.identityConflict) { throw 'Configured port is owned by an unrecognized process; refusing to stop it.' }
        if ([bool](Get-WatchdogProperty $RecoveryHealth "busyIndeterminate" $false)) {
            $expected = Get-WatchdogTransportIdentity $RecoveryHealth
            if (-not $expected -or -not $layer.listenerFound -or (Get-WatchdogTransportIdentity $layer) -cne $expected) {
                throw 'Listener changed since the timeout checks; recovery cancelled.'
            }
        }
        $roots = @($processes | Where-Object { Test-WatchdogManagedProcess $_ $Service $Config })
        if ($null -ne $RouterPlan -and $Service -ne 'router') { throw 'Unexpected Router plan.' }
        if ($Service -eq 'router') {
            if (-not $roots.Count -and $null -eq $RouterPlan) {
                return [pscustomobject]@{ success=$true; stopped=@(); error='' }
            }
            $routerConfig = if ($null -ne $RouterPlan) { $RouterPlan.configPath }
                else { Get-WatchdogProperty $Config 'configPath' (Join-Path $serviceInstallDir 'devspace-watchdog.config.json') }
            $identity = Get-WatchdogIdleRouterIdentity $Config $routerConfig $processes
            if ($null -ne $RecoveryHealth) {
                # The fresh probe just proved this listener is healthy. An old failure cannot authorize a restart.
                throw 'Router is healthy again or was replaced. Stale recovery cancelled.'
            }
            if ($null -ne $RouterPlan -and (-not $RouterPlan.configHash -or
                (Get-WatchdogFileSha256 $routerConfig) -cne $RouterPlan.configHash -or $identity -cne $RouterPlan.identity)) {
                throw 'Router or configuration changed during update. Restart cancelled.'
            }
            Request-WatchdogRouterExit $roots[0] ($identity.Split('/')[-1]) $Config.stateDir
        } else { Stop-WatchdogProcessTree $roots $processes }
        return [pscustomobject]@{ success=$true; stopped=@($roots | ForEach-Object { [int]$_.ProcessId }); error='' }
    } catch {
        return [pscustomobject]@{ success=$false; stopped=@(); error=(Protect-WatchdogText $_.Exception.Message) }
    } finally { Exit-StackOperation $serviceLease }
}

function Restart-WatchdogManagedService([string]$Service, [string]$ConfigPath, $Config, $RouterPlan = $null) {
    $restartLease = Enter-StackOperation -InstallDir (Split-Path $ConfigPath -Parent)
    try {
    $stopped = Stop-WatchdogManagedService $Service $Config -RouterPlan $RouterPlan
    if (-not $stopped.success) { return $stopped }
    return Start-WatchdogManagedService $Service $ConfigPath $Config
    } finally { Exit-StackOperation $restartLease }
}

function Invoke-WatchdogServiceRecovery([string]$Service, [string]$ConfigPath, $Config, $Health) {
    if ([bool](Get-WatchdogProperty $Health "identityConflict" $false)) { return [pscustomobject]@{ success=$false; error="Identity conflict blocks automatic recovery." } }
    $recoveryLease = $null
    try {
    $recoveryLease = Enter-StackOperation -InstallDir (Split-Path $ConfigPath -Parent)
    # busyIndeterminate is intentionally not blocked here. The recovery decision layer
    # is the single gate: normal busy/indeterminate states return None, while a service
    # whose HTTP transport remains unreachable past busyTransportFailureThreshold may
    # return Recover. Once that decision is made, the executor must actually stop/start.
    $stopped = Stop-WatchdogManagedService $Service $Config -RecoveryHealth $Health
    if (-not $stopped.success) { return $stopped }
    return Start-WatchdogManagedService $Service $ConfigPath $Config
    } catch { return [pscustomobject]@{ success=$false; error=(Protect-WatchdogText $_.Exception.Message) } }
    finally { Exit-StackOperation $recoveryLease }
}
