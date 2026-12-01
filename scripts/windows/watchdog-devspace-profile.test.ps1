param([string]$RuntimeCli)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'watchdog-control-core.ps1')

$root = Join-Path ([IO.Path]::GetTempPath()) ('watchdog-profile-' + [guid]::NewGuid().ToString('N'))
$stateDir = Join-Path $root 'managed [profile]'
$inherited = Join-Path $root 'unrelated profile'
$nodePath = (Get-Command node.exe).Source
$cliDir = Join-Path $root 'runtime with spaces'
$cliPath = Join-Path $cliDir 'sample cli.js'
$configPath = Join-Path $stateDir 'devspace-watchdog.config.json'
$port = 19761
$config = @{stateDir=$stateDir;devspaceEnabled=$true;nodePath=$nodePath;cliPath=$cliPath;port=$port;publicBaseUrl="http://127.0.0.1:$port"}

# Inspect the child launch arguments without starting a service or installing a task.
function Start-Process {
    param($FilePath,$ArgumentList,$WindowStyle,$WorkingDirectory,$RedirectStandardError,$RedirectStandardOutput,[switch]$NoNewWindow,[switch]$PassThru)
    $capture.calls++
    if ($env:DEVSPACE_CONFIG_DIR -cne $stateDir) { throw 'DevSpace inherited the wrong configuration directory.' }
    $probe = Microsoft.PowerShell.Management\Start-Process -FilePath $FilePath -ArgumentList $ArgumentList -WorkingDirectory $WorkingDirectory -WindowStyle Hidden -Wait -PassThru
    if ($probe.ExitCode -ne 0) { throw 'Windows did not pass the CLI path, serve argument and managed profile to the child.' }
    if ($RuntimeCli) {
        $settings = & $nodePath $RuntimeCli config get | Out-String | ConvertFrom-Json
        if ($LASTEXITCODE -ne 0 -or ($settings.port -ne $port -and $settings.server.port -ne $port)) {
            throw 'The real CLI did not load the managed settings.'
        }
    }
    if ($capture.fail) { throw 'Test launch failure.' }
    return [pscustomobject]@{ Id=123 }
}
function Write-WatchdogLog { param($Message) }
function New-ServeLogPath { param($Kind) return (Join-Path $stateDir $Kind) }

$capture = @{calls=0;fail=$false}
try {
    foreach ($dir in @($stateDir,$inherited)) {
        [void][IO.Directory]::CreateDirectory($dir)
        $fixturePort = if ($dir -eq $stateDir) { $port } else { 19762 }
        [IO.File]::WriteAllText((Join-Path $dir 'config.json'), (@{port=$fixturePort} | ConvertTo-Json))
        [IO.File]::WriteAllText((Join-Path $dir 'config.jsonc'), (@{configVersion=1;server=@{port=$fixturePort}} | ConvertTo-Json))
    }
    [void][IO.Directory]::CreateDirectory($cliDir)
    [IO.File]::WriteAllText($cliPath,'const profile=require("node:path").resolve(__dirname,"../managed [profile]"); process.exitCode=Number(process.argv.length!==3 || process.argv[2]!=="serve" || process.env.DEVSPACE_CONFIG_DIR!==profile || process.cwd()!==__dirname);')
    $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'devspace-watchdog-legacy.ps1'),[ref]$null,[ref]$null)
    $legacyStart = $ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Start-DevSpace'},$true)
    . ([scriptblock]::Create($legacyStart.Extent.Text))
    Invoke-WithWatchdogEnvironment @{DEVSPACE_CONFIG_DIR=$inherited;HOME=$root;USERPROFILE=$root} {
        $result = Start-WatchdogManagedService 'devspace' $configPath $config
        if (-not $result.success) { throw $result.error }
        if ($env:DEVSPACE_CONFIG_DIR -cne $inherited) { throw 'Tray changed the parent profile.' }
        Start-DevSpace
        if ($env:DEVSPACE_CONFIG_DIR -cne $inherited) { throw 'Legacy watchdog changed the parent profile.' }
        $capture.fail=$true
        $result = Start-WatchdogManagedService 'devspace' $configPath $config
        if ($result.success -or $result.error -notmatch 'Test launch failure' -or $env:DEVSPACE_CONFIG_DIR -cne $inherited) { throw 'Failed Tray launch did not restore the parent profile.' }
        try { Start-DevSpace; throw 'Unexpected success.' } catch { if ($_.Exception.Message -ne 'Test launch failure.') { throw } }
        if ($env:DEVSPACE_CONFIG_DIR -cne $inherited -or $capture.calls -ne 4) { throw 'Failed legacy launch did not restore the parent profile.' }
    }
    Write-Output 'PASS managed and legacy DevSpace profile selection and Windows CLI arguments.'
} finally {
    if ([IO.Path]::GetDirectoryName($root) -eq [IO.Path]::GetTempPath().TrimEnd('\') -and [IO.Directory]::Exists($root)) {
        [IO.Directory]::Delete($root,$true)
    }
}
