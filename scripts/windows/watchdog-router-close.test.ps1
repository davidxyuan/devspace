# A separate loopback listener and a private copy of the shipped Router. Never use the installed config.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'watchdog-control-core.ps1')
$area = Join-Path ([IO.Path]::GetTempPath()) ('router-close-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($area)
$child = $null
try {
    $path = Join-Path $area 'mcp-router.cjs'
    [IO.File]::Copy((Join-Path $PSScriptRoot 'mcp-router.cjs'), $path)
    $reserve = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $reserve.Start()
    $port = $reserve.LocalEndpoint.Port
    $reserve.Stop()
    $configPath = Join-Path $area 'devspace-watchdog.config.json'
    $node = (Get-Command node.exe).Source
    $config = [pscustomobject]@{nodePath=$node; routerPath=$path; routerPort=$port; configPath=$configPath; stateDir=$area; machineSlug='test-router'; port=1}
    [IO.File]::WriteAllText($configPath, ($config|ConvertTo-Json), [Text.UTF8Encoding]::new($false))
    $control = Get-WatchdogRouterControlDirectory $area -Create
    Import-Module (Join-Path $PSHOME 'Modules\Microsoft.PowerShell.Security\Microsoft.PowerShell.Security.psd1') -ErrorAction Stop
    $owner = (Get-Acl -LiteralPath $control).GetOwner([Security.Principal.SecurityIdentifier])
    if ($owner -ne [Security.Principal.WindowsIdentity]::GetCurrent().User) { throw 'Router control owner is not the current account.' }
    $child = Start-Process -WindowStyle Hidden -FilePath $node -ArgumentList ('"'+$path+'" "'+$configPath+'" --managed-shutdown') -WorkingDirectory $area -RedirectStandardOutput "$area/stdout.log" -RedirectStandardError "$area/stderr.log" -PassThru
    [void]$child.Handle
    $until = [DateTime]::UtcNow.AddSeconds(10)
    while (!(Get-Content "$area/stdout.log") -and !$child.HasExited -and [DateTime]::UtcNow -lt $until) { Start-Sleep -Milliseconds 100 }
    if ($child.HasExited) { throw 'Child exited before ready.' }
    $identity = Get-WatchdogIdleRouterIdentity $config $configPath @(Get-CimInstance Win32_Process -ErrorAction Stop)
    if (!$identity.StartsWith("transport/$($child.Id)/")) { throw 'Wrong test process.' }
    $plan = @{configPath=$configPath; configHash=Get-WatchdogFileSha256 $configPath; identity="$identity-wrong"}
    $refusal = Stop-WatchdogManagedService 'router' $config -RouterPlan $plan
    if ($refusal.success -or $child.HasExited -or $refusal.error -notmatch 'changed during update') { throw 'Stale plan did not preserve Router.' }
    $plan.identity = $identity
    $result = Stop-WatchdogManagedService 'router' $config -RouterPlan $plan
    if (!$result.success -or $result.stopped.Count -ne 1 -or $result.stopped[0] -ne $child.Id -or !$child.WaitForExit(0) -or $child.ExitCode -ne 0) {
        throw "Failed graceful exit: $($result.error)"
    }
    if (Get-ChildItem -LiteralPath $control -Force) { throw 'Unexpected pending requests.' }
    $again = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback,$port)
    $again.Start()
    $again.Stop()
    Write-Output 'PASS managed Windows Router rejected stale plan, acknowledged shutdown, exited cleanly and released the port.'
} finally {
    if ($child) {
        if (!$child.HasExited) { $child.Kill(); [void]$child.WaitForExit(3000) }
        $child.Dispose()
    }
    $resolved = [IO.Path]::GetFullPath($area)
    if ([IO.Path]::GetDirectoryName($resolved) -ne [IO.Path]::GetTempPath().TrimEnd('\') -or
        [IO.Path]::GetFileName($resolved) -notmatch '^router-close-[a-f0-9]{32}$') { throw 'Unexpected test directory.' }
    Remove-Item -LiteralPath $resolved -Recurse -Force
}
