param([switch]$LeaseOnly)
$ErrorActionPreference = 'Stop'
if ($LeaseOnly) {
    # Exercise the shared lock independently on machines that prohibit batch updates.
    $root = (Get-Location).Path
    if ([IO.Path]::GetDirectoryName($root) -ne [IO.Path]::GetTempPath().TrimEnd('\') -or
        [IO.Path]::GetFileName($root) -notmatch '^watchdog-update-lease-[a-f0-9]{32}$') { throw 'Expected a disposable lease fixture.' }
    . (Join-Path $PSScriptRoot 'stack-operation.ps1')
    $lease = Enter-StackOperation (Join-Path $root "installed-'fixture")
    try { throw 'fixture failure after acquiring lease' } finally { Exit-StackOperation $lease }
}
# npm can inherit module locations from PowerShell 7 while this test runs in Windows PowerShell.
foreach ($module in 'Microsoft.PowerShell.Utility','Microsoft.PowerShell.Security') {
    Import-Module (Join-Path $PSHOME "Modules\$module\$module.psd1") -ErrorAction Stop
}
$path = Join-Path $PSScriptRoot 'update-installed-watchdog-runtime.ps1'
$missingInstall = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N'))
foreach ($blankSlug in @('', " `t ")) {
    try {
        & $path -InstallDir $missingInstall -ExpectedMachineSlug $blankSlug
        throw 'Updater accepted a blank machine slug.'
    } catch {
        if ($_.Exception.Message -ne 'ExpectedMachineSlug requires a nonblank value.') { throw }
    }
}
$errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$errors)
if ($errors.Count) { throw $errors[0].Message }
$source = [IO.File]::ReadAllText($path)
& {
    # Unit check of fields *after* gh has verified the signature. No deployment.
    $fn = $ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Test-TrayWindowsChecks'}, $true)
    if (!$fn) { throw 'Windows release evidence validator missing.' }
    . ([scriptblock]::Create($fn.Extent.Text))
    $expected = '792c332b5a1412afa6bc9c207d01be99e8e7210c'
    $claim = @{commit=$expected; buildRun='51291563017'; windowsJob='158443841153'; rollbackArtifact='17644328560'; scope='windows-ci-only'}
    if (!(Test-TrayWindowsChecks $claim $expected '51291563017')) { throw 'Expected verified Windows checks.' }
    if ((Test-TrayWindowsChecks $null $expected '51291563017') -or (Test-TrayWindowsChecks $claim ('a'*40) '51291563017')) { throw 'Expected candidate mismatch.' }
    if (Test-TrayWindowsChecks $claim $expected '51291563018') { throw 'Accepted a different build run.' }
    foreach ($k in $claim.Keys) {
        $copy = $claim.Clone()
        $copy[$k] = 'other'
        if (Test-TrayWindowsChecks $copy $expected '51291563017') { throw "Accepted unrelated Windows evidence for $k." }
        $copy.Remove($k)
        if (Test-TrayWindowsChecks $copy $expected '51291563017') { throw "Missing Windows evidence for $k." }
    }
    Write-Host 'PASS: release evidence binds build, Windows job, rollback and verification scope.'
}
& {
    $release = @{ReviewedArchive=$missingInstall; ReviewedArchiveSHA256='AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
        InstallDir=$missingInstall; SourceDir=$missingInstall; TrayOnly=$true; ExpectedMachineSlug='fixture'; ReviewedTrayPlanSHA256=('A'*64)}
    foreach ($action in @(@{SignTrayPlan=$true}, @{TrayPlanSignature=(('A'*86)+'==')})) {
        try { & $path @release @action; throw 'Accepted an unverified Tray 35 owner operation.' }
        catch { if ($_.Exception.Message -notlike 'Signing or accepting this Tray 35 ZIP requires*') { throw } }
    }
    if (Test-Path -LiteralPath $missingInstall) { throw 'Release checks created an install directory.' }
    Write-Host 'PASS: the reviewed Tray 35 ZIP cannot drop the second proof at personal signing or verification.'
}
& {
    $workflow = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\..\.github\workflows\oneclick-fresh-windows.yml'))
    $branch = 'release/tray-35-build5'
    if (!$workflow.Contains("github.ref == 'refs/heads/$branch'") -or !$workflow.Contains("github.event_name == 'push'") -or
        !$workflow.Contains('github.event.created') -or !$workflow.Contains('github.ref_protected') -or
        !$source.Contains("refs/heads/$branch") -or !$source.Contains("buildTrigger -ceq 'push'") -or
        !$source.Contains("DevSpace.GitHub.OneClick.$branch.v1")) { throw 'Unexpected Tray 35 provenance scope.' }
}
& {
    $approval = @{ TrayOnly=$true; ExpectedMachineSlug='fixture'; ReviewedTrayPlanSHA256=('1'*64); ApproveTrayCatalogSHA256=('2'*64) }
    $sign = @{SourceDir=$missingInstall; SignTrayCatalogWith=('A'*40); UnsignedCatalogSHA256=('B'*64)}
    foreach ($params in @($approval, ($approval + @{Apply=$true;AllowHermesBusyTransport=$true}),
        ($sign + @{Apply=$true}), ($sign + @{PrepareTrayCatalog=$true}))) {
        try { & $path @params; throw 'Invalid owner options were accepted.' }
        catch { if ($_.Exception.Message -notmatch '^(Owner approval requires|Catalog preparation and signing are separate)') { throw } }
    }
    if (Test-Path -LiteralPath $missingInstall) { throw 'Owner argument validation created a directory.' }
    $publisher = $source.IndexOf('Assert-UpdateCatalog $PSScriptRoot $catalogNames')
    $consent = $source.IndexOf('Confirm-TrayOwnerAction "APPROVE $computer"')
    $proof = $source.IndexOf('Invoke-TrayPlanApproval $ReviewedTrayPlanSHA256')
    $review = $source.IndexOf('. $readUpdatePlan')
    $lockedReview = $source.IndexOf('. $readUpdatePlan 6>$null')
    if ($proof -lt 0 -or $proof -ge $review -or $review -ge $consent -or
        $lockedReview -le $source.IndexOf('$lease = Enter-StackOperation') -or
        $lockedReview -ge $source.IndexOf('$backupSet = New-UpdateBackup')) {
        throw 'Verify the actual target, plan and proof before owner consent and again under the lease.'
    }
    if ($publisher -lt 0 -or $consent -le $publisher -or $consent -ge $source.IndexOf('$lease = Enter-StackOperation') -or
        $source.IndexOf('Assert-ReviewedTrayPlan $ReviewedTrayPlanSHA256') -ge $source.IndexOf('$backupSet = New-UpdateBackup')) {
        throw 'Owner approval must follow signed release verification, with a plan check before backup.'
    }
    Write-Host 'PASS: signing cannot apply, approval requires reviewed scope and catalog verification.'
}
& {
    $opts = @{TrayOnly=$true; ExpectedMachineSlug='fixture'; ReviewedTrayPlanSHA256=('A'*64)}
    $signature = [Convert]::ToBase64String([byte[]]::new(64))
    foreach ($invalid in @(@{SignTrayPlan=$true}, ($opts + @{SignTrayPlan=$true;Apply=$true}),
        ($opts + @{SignTrayPlan=$true;TrayPlanSignature=$signature}), ($opts + @{TrayPlanSignature=''}),
        ($opts + @{TrayPlanSignature=$signature;AllowHermesBusyTransport=$true}))) {
        try { & $path -InstallDir $missingInstall @invalid; throw 'Unexpected plan options accepted.' }
        catch { if ($_.Exception.Message -notlike 'Personal plan approval needs*') { throw } }
    }
    $approvalIndex = $source.IndexOf('Invoke-TrayPlanApproval $ReviewedTrayPlanSHA256')
    $zipReview = @{ReviewedArchive='test.zip'; ReviewedArchiveSHA256=('D'*64)}
    foreach ($unsafe in @(@{GitHubBuildCommit=('a'*40)}, ($zipReview + @{GitHubBuildCommit='short'; VerifyBuildOnly=$true}),
        ($zipReview + @{VerifyBuildOnly=$true}), ($zipReview + @{GitHubBuildCommit=('a'*40);VerifyBuildOnly=$true;Apply=$true}))) {
        try { & $path @unsafe; throw 'Unexpected GitHub build options accepted.' }
        catch { if ($_.Exception.Message -notlike 'GitHub build*') { throw } }
    }
    $useReview = $opts + $zipReview + @{ApproveArchive=$true;Apply=$true}
    foreach ($invalidApproval in @($useReview, ($useReview + @{SignTrayPlan=$true}),
        ($opts + @{ApproveArchive=$true;TrayPlanSignature=$signature;Apply=$true}),
        ($opts + $zipReview + @{ApproveArchive=$true;TrayPlanSignature=$signature}))) {
        try { & $path -InstallDir $missingInstall @invalidApproval; throw 'Unexpected archive approval.' }
        catch { if ($_.Exception.Message -notlike 'Personal archive review*') { throw } }
    }
    # Use an absent source so the real updater must stop at the required catalog, without any transaction.
    try {
        & $path -SourceDir $missingInstall -InstallDir $missingInstall @useReview -GitHubBuildCommit ('a'*40) -TrayPlanSignature $signature -ApproveTrayCatalogSHA256 ('C'*64)
        throw 'Archive signature accepted without a signed release.'
    } catch { if ($_.Exception.Message -notlike '*Runtime release verification failed*') { throw } }
    if (Test-Path -LiteralPath $missingInstall) { throw 'Approval created an install directory.' }
    foreach ($unsafe in @($zipReview, ($opts + $zipReview), ($opts + $zipReview + @{TrayPlanSignature=$signature;Apply=$true}),
        ($opts + @{SignTrayPlan=$true;ReviewedArchiveSHA256=('D'*64)}))) {
        try { & $path -InstallDir $missingInstall @unsafe; throw 'Unsafe archive review accepted.' }
        catch { if ($_.Exception.Message -notlike 'Personal archive review*') { throw } }
    }
    if ($approvalIndex -le $source.IndexOf('Assert-ReviewedTrayPlan $ReviewedTrayPlanSHA256') -or
        $approvalIndex -le $source.IndexOf('throw $applyRestriction') -or
        $approvalIndex -ge $source.IndexOf('$backupSet = New-UpdateBackup')) { throw 'Unsafe personal approval order.' }
    $proofFn = $ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-TrayPlanProof'}, $true)
    . ([scriptblock]::Create($proofFn.Extent.Text))
    # Real Windows signatures on ephemeral keys, never the current user's signing identity.
    $key = [Security.Cryptography.CngKey]::Create([Security.Cryptography.CngAlgorithm]::ECDsaP256)
    $other = [Security.Cryptography.CngKey]::Create([Security.Cryptography.CngAlgorithm]::ECDsaP256)
    try {
        $values = @{Key=$key; PlanHash=('A'*64); ReceiptHash=('B'*64); ConfigHash=('C'*64)}
        $signed = Get-TrayPlanProof @values
        if ((Get-TrayPlanProof @values -Signature $signed) -cne $signed) { throw 'Lost personal plan signature.' }
        $release = Get-TrayPlanProof @values -CatalogHash ('D'*64)
        $zipProof = Get-TrayPlanProof @values -ArchiveHash ('D'*64)
        $combined = Get-TrayPlanProof @values -ArchiveHash ('D'*64) -CatalogHash ('C'*64)
        $attested = Get-TrayPlanProof @values -ArchiveHash ('D'*64) -BuildCommit ('a'*40)
        if ((Get-TrayPlanProof @values -ArchiveHash ('D'*64) -BuildCommit ('a'*40) -Signature $attested) -cne $attested) {
            throw 'Lost GitHub build approval.'
        }
        if ((Get-TrayPlanProof @values -Signature $combined -ArchiveHash ('D'*64) -CatalogHash ('C'*64)) -cne $combined) {
            throw 'Lost catalog and archive approval.'
        }
        if ((Get-TrayPlanProof @values -Signature $zipProof -ArchiveHash ('d'*64)) -cne $zipProof) { throw 'Lost archive approval.' }
        if ((Get-TrayPlanProof @values -Signature $release -CatalogHash ('d'*64)) -cne $release) { throw 'Lost release-bound signature.' }
        foreach ($otherScope in @(
            @{Signature=$attested; ArchiveHash=('D'*64)},
            @{Signature=$attested; ArchiveHash=('D'*64); BuildCommit=('b'*40)},
            @{Signature=$attested; ArchiveHash=('E'*64); BuildCommit=('a'*40)},
            @{Signature=$zipProof; ArchiveHash=('D'*64); BuildCommit=('a'*40)},
            @{Signature=$zipProof; ArchiveHash=('D'*64); CatalogHash=('C'*64)},
            @{Signature=$combined; ArchiveHash=('D'*64); CatalogHash=('B'*64)},
            @{Signature=$combined; ArchiveHash=('D'*64)},
            @{Signature=$zipProof; ArchiveHash=('E'*64)},
            @{Signature=$zipProof; CatalogHash=('D'*64)},
            @{Signature=$zipProof},
            @{Signature=$signed; ArchiveHash=('D'*64)},
            @{Signature=$release; ArchiveHash=('D'*64)},
            @{Signature=$release; CatalogHash=('E'*64)},
            @{Signature=$release},
            @{Signature=$signed; CatalogHash=('D'*64)}
        )) {
            try { [void](Get-TrayPlanProof @values @otherScope); throw 'Accepted an approval from a different release or an unsigned preview.' }
            catch { if ($_.Exception.Message -notlike 'Personal Tray approval does not match*') { throw } }
        }
        try { [void](Get-TrayPlanProof @values -CatalogHash 'bad'); throw 'Accepted an invalid catalog digest.' }
        catch { if ($_.Exception.Message -ne 'Invalid verified release digest.') { throw } }
        foreach ($field in @('PlanHash','ReceiptHash','ConfigHash','Key','Signature')) {
            $changed = $values.Clone()
            $changed.Signature = $signed
            $changed[$field] = if ($field -eq 'Key') { $other } elseif ($field -eq 'Signature') { $signature } else { 'F'*64 }
            try { Get-TrayPlanProof @changed; throw "Accepted changed $field" }
            catch { if ($_.Exception.Message -notlike 'Personal Tray approval does not match*') { throw } }
        }
    } finally { $key.Dispose(); $other.Dispose() }
    Write-Host 'PASS: Windows plan signatures bind the account key, plan, receipt, configuration, archive and verified catalog when present.'
}
& {
    $fn = $ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Assert-TrayArchive'}, $true)
    . ([scriptblock]::Create($fn.Extent.Text))
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $root = Join-Path ([IO.Path]::GetTempPath()) ('tray-archive-' + [guid]::NewGuid().ToString('N'))
    $inputs = Join-Path $root 'package\scripts\windows'
    $file = Join-Path $inputs 'payload.txt'
    $archive = Join-Path $root 'input.zip'
    [void][IO.Directory]::CreateDirectory($inputs)
    try {
        [IO.File]::WriteAllText($file, 'original')
        $z = [IO.Compression.ZipFile]::Open($archive, 'Create')
        try { [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($z, $file, 'package/scripts/windows/payload.txt') }
        finally { $z.Dispose() }
        $digest = (Get-FileHash -LiteralPath $archive).Hash
        foreach ($case in 'valid','wrong-zip','wrong-payload') {
            $handles = [Collections.Generic.List[IO.FileStream]]::new()
            if ($case -eq 'wrong-payload') { [IO.File]::WriteAllText($file, 'modified') }
            $expected = if ($case -eq 'wrong-zip') { 'F'*64 } else { $digest }
            try {
                Assert-TrayArchive $archive $expected $inputs @('payload.txt') $handles
                if ($case -ne 'valid') { throw 'Accepted a changed archive or source.' }
                foreach ($pathToPin in $file,$archive) {
                    try { [IO.File]::OpenWrite($pathToPin).Dispose(); throw 'Reviewed input remained writable.' }
                    catch [IO.IOException] {}
                }
            } catch {
                if ($case -eq 'valid' -or ($case -eq 'wrong-zip' -and $_.Exception.Message -ne 'ZIP changed after review.') -or
                    ($case -eq 'wrong-payload' -and $_.Exception.Message -ne 'Runtime differs from reviewed ZIP: payload.txt')) { throw }
            } finally { foreach ($handle in $handles) { $handle.Dispose() } }
        }
    } finally {
        [IO.File]::Delete($file)
        [IO.File]::Delete($archive)
        foreach ($leaf in 'package\scripts\windows','package\scripts','package') { [IO.Directory]::Delete((Join-Path $root $leaf)) }
        [IO.Directory]::Delete($root)
    }
    Write-Host 'PASS: reviewed ZIP and runtime inputs are checked and pinned, then released.'
}
$legacyLauncher = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'devspace-watchdog.ps1'))
if ($legacyLauncher.Length -gt 4096) { throw 'legacy watchdog launcher must remain tiny so ACL-protected pollers exit before parsing the full implementation.' }
if (-not $legacyLauncher.Contains('legacy-watchdog-poller.disabled') -or -not $legacyLauncher.Contains('devspace-watchdog-legacy.ps1') -or -not $legacyLauncher.Contains('if ($Once -and (Test-Path -LiteralPath $disableMarker)) { exit 0 }')) { throw 'legacy watchdog launcher does not preserve fast logical quiesce.' }
function Assert-Contains([string]$Name,[string]$Text) { if (-not $source.Contains($Text)) { throw "$Name failed." } }
function Assert-NotContains([string]$Name,[string]$Text) { if ($source.Contains($Text)) { throw "$Name failed." } }
foreach ($name in @(
    'watchdog-control-core.ps1','stack-operation.ps1','stack-host-management.ps1','watchdog-install-transaction.ps1',
    'devspace-watchdog-tray.ps1','devspace-watchdog-tray-ui.ps1','devspace-watchdog-bootstrap.ps1','devspace-control-center.html',
    'run-devspace-watchdog-tray-hidden.vbs','uninstall-devspace-watchdog-tray.ps1','restore-old-watchdog.ps1',
    'devspace-watchdog.ps1','devspace-watchdog-legacy.ps1','mcp-router.cjs')) { Assert-Contains "tracks $name" "'$name'" }
Assert-Contains 'requires existing install record' "watchdog-tray-install.json"
Assert-Contains 'verifies current payload hashes' 'Installed payload changed since the install record'
Assert-Contains 'backs up changed runtime files' 'runtime-update-manifest.json'
Assert-Contains 'permits additive legacy backend migration only' "-and `$name -ne 'devspace-watchdog-legacy.ps1'"
Assert-Contains 'tracks whether changed files existed before update' 'targetExisted=$targetExists'
Assert-Contains 'rollback removes files added by migration' "elseif ([IO.File]::Exists(`$target))"
Assert-Contains 'ignores line-ending-only differences' 'function Test-UpdateContentEqual'
Assert-Contains 'normalizes CRLF before deciding a runtime change' '.Replace("`r`n", "`n")'
Assert-Contains 'verifies backup hashes' 'Backup hash mismatch'
Assert-Contains 'bounded transient-health preflight' 'function Get-UpdateStableHealth'
Assert-Contains 'requires consecutive healthy checks' '$consecutiveHealthy -ge 2'
Assert-Contains 'identity conflict fails immediately' 'Identity conflict detected for'
Assert-Contains 'Hermes self-maintenance opt-in is explicit' '[switch]$AllowHermesBusyTransport'
Assert-Contains 'Hermes busy transport requires live process' '$Service.processFound'
Assert-Contains 'Hermes busy transport requires listener' '$Service.listenerFound'
Assert-Contains 'Hermes busy transport requires indeterminate busy proof' '$Service.busyIndeterminate'
Assert-Contains 'retries runtime copies instead of File.Replace' 'Could not replace $Destination after retrying transient locks'
Assert-NotContains 'does not use File.Replace for runtime rollback' '[IO.File]::Replace'
Assert-Contains 'uses lifecycle stop' '-Mode Stop'
Assert-Contains 'proves roles stopped' '-Mode CheckStopped'
Assert-Contains 'waits for existing supervisor' 'Wait-InstallSupervisorTaskStopped'
Assert-Contains 'restarts only changed backend router' "Restart-WatchdogManagedService 'router'"
Assert-Contains 'leaves a disabled Router stopped' "(Test-WatchdogServiceEnabled 'router' "
$guardIndex = $source.IndexOf('identity=Get-WatchdogIdleRouterIdentity')
if ($guardIndex -lt $source.IndexOf('if (-not $Apply)') -or $guardIndex -gt $source.IndexOf('$backupSet = New-UpdateBackup')) {
    throw 'Router activity must be checked after preview and before backup and downtime.'
}
Assert-Contains 'restores payload on update failure' 'payload was restored'
Assert-Contains 'requires explicit apply' 'if (-not $Apply)'
Assert-Contains 'detects Kaspersky before batch mutation' 'function Test-UpdateKasperskyEndpointSecurity'
Assert-Contains 'checks protection for preview and apply' '$applyRestriction = if (Test-UpdateKasperskyEndpointSecurity)'
Assert-Contains 'blocks restricted Apply' 'if ($applyRestriction) { throw $applyRestriction }'
Assert-Contains 'attributes the restriction to DevSpace' 'DevSpace updater rule'
Assert-Contains 'does not infer a company ban from endpoint presence' 'No file verdict was queried. Company signing policy was not assessed.'
& {
    $fn = $ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Assert-ReviewedTrayPlan'}, $true)
    . ([scriptblock]::Create($fn.Extent.Text))
    $digest = '3b41afa21a04c6c1fcbbe05c987168ab99e8467e3bef8517bd8d818a639dc222'
    $change = @{name='watchdog-control-core.ps1';targetHash=('A'*64);sourceHash=('B'*64)}
    Assert-ReviewedTrayPlan $digest 'fixture' 'C:\Tray' @($change)
    $change.targetHash = 'C'*64
    try {
        Assert-ReviewedTrayPlan $digest 'fixture' 'C:\Tray' @($change)
        throw 'Accepted a changed installation after review.'
    } catch { if ($_.Exception.Message -ne 'Tray changes differ from the reviewed plan.') { throw } }
}
$loginCheck = $source.IndexOf('$plannedLogin = Get-InstallUpdateAutostart')
$loginRecheck = $source.IndexOf('Get-InstallUpdateAutostart $record $InstallDir $runPath -Expected $plannedLogin')
if ($loginCheck -lt 0 -or $loginCheck -ge $source.IndexOf('if (-not $Apply)') -or
    $loginRecheck -le $source.IndexOf('$recordBackupHash = $backupSet.recordHash') -or
    $loginRecheck -ge $source.IndexOf('$rolesStopped = $false')) {
    throw 'Login must be checked before preview and rechecked after backup outside the stop/rollback block.'
}
if ($source.IndexOf('throw $applyRestriction') -gt $source.IndexOf('$lease = Enter-StackOperation')) { throw 'Restricted Apply must stop before acquiring the lease.' }
if ($source.IndexOf('throw $applyRestriction') -gt $source.IndexOf('. (Join-Path $PSScriptRoot')) { throw 'Restricted Apply must stop before loading helpers.' }
& {
    # Real Windows catalogs. A matching SHA-256 set alone never constitutes publisher approval.
    $fn = $ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Assert-UpdateCatalog'}, $true)
    . ([scriptblock]::Create($fn.Extent.Text))
    $dir = Join-Path ([IO.Path]::GetTempPath()) ('tray-catalog-' + [guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($dir)
    $data = Join-Path $dir 'payload.txt'
    $cat = Join-Path $dir 'devspace-watchdog-runtime.cat'
    try {
        [IO.File]::WriteAllText($data, 'original')
        [void](New-FileCatalog -Path $data -CatalogFilePath $cat -CatalogVersion 2.0 -ErrorAction Stop)
        foreach ($case in @('unsigned','modified')) {
            if ($case -eq 'modified') { [IO.File]::WriteAllText($data, 'edited') }
            $handles = [Collections.Generic.List[IO.FileStream]]::new()
            $errorText = ''
            try { Assert-UpdateCatalog $dir @('payload.txt') $handles }
            catch { $errorText = $_.Exception.Message }
            finally { foreach ($h in $handles) { $h.Dispose() } }
            $expectedError = if ($case -eq 'unsigned') { '*signature is missing or invalid*' } else { '*does not match the release*' }
            if ($errorText -notlike $expectedError) { throw "Catalog case $case failed: $errorText" }
        }
        Write-Host 'PASS: machine trust required even with matching hashes. Changed catalog payload rejected.'
    } finally {
        [IO.File]::Delete($cat)
        [IO.File]::Delete($data)
        [IO.Directory]::Delete($dir)
    }
}
& {
    $preview = $ast.Find({param($node) $node -is [Management.Automation.Language.IfStatementAst] -and $node.Clauses[0].Item1.Extent.Text -eq '-not $Apply'}, $true)
    $Apply = $false
    foreach ($applyRestriction in @('Batch updates are disabled.', $null)) {
        $message = & ([scriptblock]::Create($preview.Extent.Text)) 6>&1 | Out-String
        if ($applyRestriction) {
            if (-not $message.Contains($applyRestriction) -or $message.Contains('Re-run with')) { throw 'Restricted preview suggested applying the update.' }
        } elseif (-not $message.Contains('Re-run with -Apply')) { throw 'Eligible preview omitted the apply command.' }
    }
}
Assert-NotContains 'does not disable legacy scheduled task' 'Disable-ScheduledTask'
Assert-NotContains 'does not unregister legacy scheduled task' 'Unregister-ScheduledTask'
Assert-Contains 'migrates only verified supervisor action' 'Convert-InstallSupervisorTaskAction $InstallDir'
Assert-Contains 'backs up supervisor XML before action migration' '$previousSupervisorTaskXml = Export-ScheduledTask'
Assert-Contains 'rollback checks the migrated supervisor before restoring the original' 'Restore-InstallSupervisorTaskXml $supervisorSpec.name $previousSupervisorTaskXml $supervisorChange'
Assert-NotContains 'does not stop DevSpace service' "Stop-WatchdogManagedService 'devspace'"
Assert-NotContains 'does not stop Hermes service' "Stop-WatchdogManagedService 'hermes'"
Assert-NotContains 'does not stop ngrok service' "Stop-WatchdogManagedService 'ngrok'"
& {
    . (Join-Path $PSScriptRoot 'watchdog-control-core.ps1')
    foreach ($check in 'Assert-UpdateRouterOwner','Assert-UpdateRetainedRouter') {
        $fn = $ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $check},$true)
        if (-not $fn) { throw 'Missing retained Router check.' }
        . ([scriptblock]::Create($fn.Extent.Text))
    }
    $InstallDir = $PSScriptRoot
    $configPath = Join-Path $InstallDir 'fixture.json'
    $config = @{routerPath=(Join-Path $InstallDir 'mcp-router.cjs');routerPort=8766;machineSlug='fixture'
        mcpRoutes=@(@{name='one';prefix='/one';targetHost='127.0.0.1';targetPort=7676})}
    $owner = @{pid=42;processStartTicks='123';enabled=$true}
    $layer = @{pid=42;processStartTicks='123';managedPids=@(42);listenerFound=$true;identityConflict=$false}
    $route = '/one/* -> http://127.0.0.1:7676/*'
    function Get-CimInstance { [pscustomobject]@{ProcessId=42;CommandLine=('"node.exe" "'+$config.routerPath+'" "'+$configPath+'"')} }
    function Get-WatchdogProcessLayer { $layer }
    function Invoke-WatchdogJsonProbe($url,$validator) {
        $json = [pscustomobject]@{ok=$true;machine='fixture';routes=[pscustomobject]@{one=$route}}
        if ($change -eq 'during') { $layer.processStartTicks = '125' }
        @{semanticHealthy=(& $validator $json);json=$json}
    }
    Assert-UpdateRetainedRouter $owner
    foreach ($change in 'start','listener','duplicate','route','during') {
        & {
            $layer = $layer.Clone()
            switch ($change) {
                start { $layer.processStartTicks = '124' }
                listener { $layer.listenerFound = $false }
                duplicate { $layer.managedPids = @(42,43) }
                route { $route = '/other/* -> http://127.0.0.1:7676/*' }
            }
            try { Assert-UpdateRetainedRouter $owner }
            catch { if ($_.Exception.Message -like 'Retained Router*') { return }; throw }
            throw "Tray-only accepted Router drift: $change"
        }
    }
    Write-Host 'PASS: Tray-only retains an older Router and rejects changed identity, listener, count or route.'
}

& {
    . (Join-Path $PSScriptRoot 'watchdog-control-core.ps1')
    $configPath = 'C:\test instance\devspace-watchdog.config.json'
    $born = [DateTime]::UtcNow.AddMinutes(-1)
    $worker = [pscustomobject]@{CreationDate=$born; ExecutablePath=(Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'); CommandLine='powershell -File "C:\test instance\devspace-watchdog-bootstrap.ps1" -Mode Watch -ScheduledSupervisor -ConfigPath "C:\test instance\devspace-watchdog.config.json"'}
    $sample = [pscustomobject]@{pid=42;role='supervisor';timestamp=[DateTimeOffset]::UtcNow.ToString('o');processStartUtc=$born.ToString('o')}
    function Get-CimInstance { [CmdletBinding()]param($ClassName,$Filter) if ($Filter -eq 'ProcessId=42') { $worker } }
    function Get-WatchdogActiveConsoleSessionId { 7 }
    if (-not (Test-WatchdogRoleHeartbeat $sample 'supervisor' $configPath)) { throw 'Matching worker was rejected.' }
    $savedCommand = $worker.CommandLine
    $worker.CommandLine = $savedCommand.Replace('-ScheduledSupervisor','')
    if (Test-WatchdogRoleHeartbeat $sample 'supervisor' $configPath) { throw 'Unscheduled supervisor was accepted.' }
    $worker.CommandLine = $savedCommand
    $sample.processStartUtc = $born.AddSeconds(-1).ToString('o')
    if (Test-WatchdogRoleHeartbeat $sample 'supervisor' $configPath) { throw 'Reused PID was accepted.' }
    $sample.PSObject.Properties.Remove('processStartUtc')
    if (-not (Test-WatchdogRoleHeartbeat $sample 'supervisor' $configPath)) { throw 'Verified legacy worker was rejected.' }
    $worker.CreationDate = [DateTime]::UtcNow.AddSeconds(1)
    if (Test-WatchdogRoleHeartbeat $sample 'supervisor' $configPath) { throw 'Legacy heartbeat predating its worker was accepted.' }
    $worker.CreationDate = $born
    $worker.CommandLine = $worker.CommandLine.Replace('C:\test instance\devspace-watchdog.config.json', 'C:\other\devspace-watchdog.config.json')
    if (Test-WatchdogRoleHeartbeat $sample 'supervisor' $configPath) { throw 'Another installation was accepted.' }

    $worker.CommandLine = 'powershell -File "C:\test instance\devspace-watchdog-tray-ui.ps1" -ConfigPath "C:\test instance\devspace-watchdog.config.json"'
    $sample = [pscustomobject]@{pid=42;role='tray-ui';timestamp=[DateTimeOffset]::UtcNow.ToString('o');processStartUtc=$born.ToString('o');status='Healthy'}
    $worker | Add-Member -NotePropertyName SessionId -NotePropertyValue 8
    if (Test-WatchdogRoleHeartbeat $sample 'tray-ui' $configPath) { throw 'Tray in wrong session accepted.' }
    $worker.SessionId = 7
    if (-not (Test-WatchdogRoleHeartbeat $sample 'tray-ui' $configPath)) { throw 'Connected Tray was rejected.' }
    foreach ($status in @('Host unavailable', 'Checking', ' ', $null, $false)) {
        $sample.status = $status
        if (Test-WatchdogRoleHeartbeat $sample 'tray-ui' $configPath) { throw "Tray with status '$status' was accepted as ready." }
    }
    $sample.status = 'Healthy (public verification pending)'
    if (-not (Test-WatchdogRoleHeartbeat $sample 'tray-ui' $configPath)) { throw 'Connected Tray was rejected after recovery.' }
    $sample.processStartUtc = $born.AddSeconds(-1).ToString('o')
    if (Test-WatchdogRoleHeartbeat $sample 'tray-ui' $configPath) { throw 'A healthy label masked a reused Tray PID.' }
}

& {
    $healthFunction = $ast.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Test-UpdateServiceAcceptable'}, $true)
    . ([scriptblock]::Create($healthFunction.Extent.Text))
    $AllowHermesBusyTransport = $false
    foreach ($service in @($null, @{}, @{healthy=$true}, @{enabled=$null}, @{enabled=0}, @{enabled='false';healthy=$true}, @{enabled=$true;healthy='false'}, @{enabled=$true;healthy=1})) {
        if (Test-UpdateServiceAcceptable 'devspace' $service) { throw 'Missing or invalid service state must block updates.' }
    }
    $AllowHermesBusyTransport = $true
    foreach ($field in 'processFound','listenerFound','busyIndeterminate') {
        $service = @{enabled=$true;healthy=$false;processFound=$true;listenerFound=$true;busyIndeterminate=$true}
        $service[$field] = 'false'
        if (Test-UpdateServiceAcceptable 'hermes' $service) { throw "Text in $field was accepted as proof of a busy Hermes transport." }
    }
    if (-not (Test-UpdateServiceAcceptable 'devspace' @{enabled=$false})) { throw 'Explicitly disabled services must remain supported.' }
    if (-not (Test-UpdateServiceAcceptable 'devspace' @{enabled=$true;healthy=$true})) { throw 'Healthy services must remain supported.' }
}

& {
    . (Join-Path $PSScriptRoot 'watchdog-control-core.ps1')
    foreach ($name in @('Test-UpdateServiceAcceptable','Assert-UpdateServiceHealth','Wait-UpdateServiceHealth')) {
        $definition = $ast.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name}, $true)
        . ([scriptblock]::Create($definition.Extent.Text))
    }
    $healthy = [pscustomobject]@{enabled=$true;healthy=$true}
    $busy = [pscustomobject]@{enabled=$true;healthy=$false;processFound=$true;listenerFound=$true;busyIndeterminate=$true}
    $services = [pscustomobject]@{devspace=$healthy;hermes=$healthy;router=$healthy;ngrok=$healthy}
    $snapshot = [pscustomobject]@{services=$services}
    $incomplete = [pscustomobject]@{services=[pscustomobject]@{devspace=$healthy;hermes=$healthy;ngrok=$healthy}}
    $reads = [Collections.Queue]::new()
    function Get-WatchdogHealthSnapshot {
        if (-not $reads.Count) { throw 'fixture has no fresh health snapshot' }
        $reads.Dequeue()
    }
    $StartupTimeoutSeconds = 2
    $reads.Enqueue($incomplete)
    $reads.Enqueue($snapshot)
    Wait-UpdateServiceHealth
    if ($reads.Count) { throw 'Final health check accepted an incomplete snapshot.' }

    $services.hermes = $busy
    $AllowHermesBusyTransport = $true
    $reads.Enqueue($snapshot)
    $failure = ''
    try { Wait-UpdateServiceHealth } catch { $failure = $_.Exception.Message }
    if ($failure -ne 'fixture has no fresh health snapshot') { throw 'An earlier busy snapshot survived a later read failure.' }
    $StartupTimeoutSeconds = 0
    $reads.Enqueue($snapshot)
    Wait-UpdateServiceHealth
    $services.router = [pscustomobject]@{enabled=$true;healthy=$true;pid=100;connections=@{shutdownId='a' * 32}}
    $reads.Enqueue($snapshot)
    $failure = ''
    try { Wait-UpdateServiceHealth -ExpectedRouterPid 101 } catch { $failure = $_.Exception.Message }
    if ($failure -notlike '*did not take ownership*') { throw 'Accepted the wrong Router after update.' }
    $reads.Enqueue($snapshot)
    Wait-UpdateServiceHealth -ExpectedRouterPid 100
}

& {
    $definition = $ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-UpdateRouterRecovery'}, $true)
    . ([scriptblock]::Create($definition.Extent.Text))
    $plan = @{configHash='old';configPath='fixture';identity='transport/100/101/0/instance'}
    $layer = @{processFound=$true;listenerFound=$true;pid=100;processStartTicks=101;managedPids=@(100)}
    function Get-WatchdogFileSha256 { 'old' }
    function Get-WatchdogRouterControlDirectory { 'fixture' }
    function Get-ChildItem { if ($pending) { 'pending.accepted' } }
    $pending = $true
    $failure = ''
    try { Get-UpdateRouterRecovery @{routerPort=0} $plan } catch { $failure=$_.Exception.Message }
    if ($failure -notlike '*exit is unconfirmed*') { throw 'Pending shutdown must block rollback.' }
    $pending = $false
    function Get-CimInstance { @() }
    function Get-WatchdogProcessLayer { $layer }
    function Get-WatchdogTransportIdentity($p) { "transport/$($p.pid)/$($p.processStartTicks)" }
    if (Get-UpdateRouterRecovery @{routerPort=0} $plan) { throw 'Refused stop would start a duplicate router.' }
    $layer.processStartTicks=102
    $failure = ''
    try { Get-UpdateRouterRecovery @{routerPort=0} $plan } catch { $failure=$_.Exception.Message }
    if ($failure -notlike 'Different Router*') { throw 'Reused PID accepted during recovery.' }
    $layer.processFound=$false; $layer.listenerFound=$false
    if (-not (Get-UpdateRouterRecovery @{routerPort=0} $plan)) { throw 'Failed launch should restore the original Router.' }
}

& {
    $definition = $ast.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Confirm-UpdatedServices'}, $true)
    if (-not $definition) { throw 'Cannot verify the final service checks.' }
    . ([scriptblock]::Create($definition.Extent.Text))
    $backupDir = 'C:\fixture path\configuration-backups\runtime-update-one'
    $configPath = 'C:\fixture path\devspace-watchdog.config.json'
    $plan = @{identity='original';configPath=$configPath}
    function Read-WatchdogJson { @{} }
    function Restart-WatchdogManagedService($Service,$Path,$Config,$RouterPlan) {
        if ($RouterPlan -ne $plan) { throw 'Lost Router plan at restart.' }
        @{success=$false;error='fixture router restart failed'}
    }
    function Wait-UpdateServiceHealth { throw 'fixture service is unhealthy' }
    $message = ''
    try { Confirm-UpdatedServices -RouterChanged $true -BackupDirectory $backupDir } catch { $message=$_.Exception.Message }
    if (-not $message.Contains('Missing Router restart plan')) { throw 'Router restart allowed without a plan.' }
    foreach ($changed in @($true,$false)) {
        $expected = if ($changed) { 'fixture router restart failed' } else { 'fixture service is unhealthy' }
        $message = ''
        try { Confirm-UpdatedServices -RouterChanged $changed -BackupDirectory $backupDir -RouterPlan $plan } catch { $message=$_.Exception.Message }
        if (-not $message.Contains($expected) -or -not $message.Contains($backupDir) -or -not $message.Contains('Runtime files were updated')) {
            throw "Final service check omitted the installed state, failure, or backup: $message"
        }
    }
}

& {
    . (Join-Path $PSScriptRoot 'watchdog-control-core.ps1')
    $configPath = 'C:\fixture\devspace-watchdog.config.json'
    $fixture = @{ owner=42; requests=0; port=18777; replace=$false; worker=$true; response=@{} }
    function Start-Sleep { param($Milliseconds) }
    function Read-WatchdogJson($Path) {
        $Name = Split-Path $Path -Leaf
        $role = switch ($Name) {
            'watchdog-host-heartbeat.json' { 'host' }
            'watchdog-tray-heartbeat.json' { 'tray-ui' }
            'watchdog-supervisor-heartbeat.json' { 'supervisor' }
        }
        if ($role -eq $missingRole) { return $null }
        $port = if ($role -eq 'tray-ui' -and $fixture.otherTray) { 18778 } else { $fixture.port }
        return [pscustomobject]@{role=$role;pid=42;timestamp=[DateTimeOffset]::UtcNow.ToString('o');status='Healthy';dashboard="http://127.0.0.1:$port/"}
    }
    function Test-WatchdogHeartbeatProcess($Heartbeat,$Role) {
        return $fixture.worker -and ($fixture.exitRole -ne $Role -or !$fixture.exited)
    }
    function Get-NetTCPConnection {
        [CmdletBinding()]param($LocalAddress,$LocalPort,$State)
        if ($LocalAddress -ne '127.0.0.1' -or $LocalPort -ne 18777 -or $State -ne 'Listen') { throw 'Unexpected owner query.' }
        foreach ($owner in $fixture.owner) { [pscustomobject]@{OwningProcess=$owner} }
    }
    function Invoke-WatchdogHttpRequest {
        param($Url,$Method,$Body,$TimeoutSeconds,[switch]$Local)
        if ($Url -cne 'http://127.0.0.1:18777/api/status' -or -not $Local) { throw 'Unexpected dashboard request.' }
        $fixture.requests++
        if ($fixture.replace) { $fixture.owner = 43 }
        if ($fixture.exit) { $fixture.worker = $false }
        if ($fixture.exitRole) { $fixture.exited=$true }
        if ($fixture.slow) { Microsoft.PowerShell.Utility\Start-Sleep -Milliseconds 1100 }
        return $fixture.response
    }
    $status = @{overall=@{label='Degraded'};timestamp=[DateTimeOffset]::UtcNow.ToString('o');services=@{};stopping=$false}
    foreach ($service in @('devspace','hermes','router','ngrok')) { $status.services[$service]=@{enabled=$true;healthy=$false} }
    $valid = @{reachable=$true;status=200;body=($status | ConvertTo-Json -Depth 5 -Compress)}
    $fixture.response = $valid
    foreach ($missingRole in @('host','tray-ui','supervisor')) {
        if (Wait-WatchdogRolesReady 'C:\fixture' $configPath 18777 0) { throw "Missing $missingRole was accepted as ready." }
    }
    $missingRole = ''
    $fixture.port = 18778
    if (Wait-WatchdogRolesReady 'C:\fixture' $configPath 18777 0) { throw 'Dashboard URL mismatch was accepted.' }
    $fixture.port = 18777
    $fixture.otherTray=$true
    if (Wait-WatchdogRolesReady 'C:\fixture' $configPath 18777 0) { throw 'Tray attached to another dashboard was accepted.' }
    $fixture.otherTray=$false
    foreach ($other in @($null,43,@(42,43))) {
        $fixture.owner = $other
        if (Wait-WatchdogRolesReady 'C:\fixture' $configPath 18777 0) { throw 'Missing, foreign or ambiguous listener was accepted.' }
    }
    if ($fixture.requests) { throw 'Unverified listener received a status probe.' }
    $fixture.owner = 42
    if (-not (Wait-WatchdogRolesReady 'C:\fixture' $configPath 18777 0)) { throw 'Valid dashboard rejected. Service health is verified separately.' }
    foreach ($role in 'tray-ui','supervisor') {
        $fixture.exitRole=$role; $fixture.exited=$false
        if (Wait-WatchdogRolesReady 'C:\fixture' $configPath 18777 0) { throw "$role exited during dashboard probe." }
    }
    $fixture.exitRole=$null
    $fixture.slow=$true
    if (Wait-WatchdogRolesReady 'C:\fixture' $configPath 18777 1) { throw 'Readiness after timeout was accepted.' }
    $fixture.slow=$false
    $fixture.replace = $true
    if (Wait-WatchdogRolesReady 'C:\fixture' $configPath 18777 0) { throw 'Listener changed during dashboard probe.' }
    $fixture.replace = $false
    $fixture.owner = 42
    $fixture.exit = $true
    if (Wait-WatchdogRolesReady 'C:\fixture' $configPath 18777 0) { throw 'Host process changed during dashboard probe.' }
    $fixture.exit = $false
    $fixture.worker = $true
    foreach ($body in @('<html>OK</html>', '{}', "[$($valid.body)]", '{"overall":{"label":"Healthy"},"services":{}}',
        $valid.body.Replace('"stopping":false','"stopping":true'), $valid.body.Replace($status.timestamp,'2000-01-01T00:00:00Z'),
        $valid.body.Replace('"healthy":false','"healthy":"false"'))) {
        $fixture.response = @{reachable=$true;status=200;body=$body}
        if (Wait-WatchdogRolesReady 'C:\fixture' $configPath 18777 0) { throw 'Invalid, stale or stopping dashboard was accepted.' }
    }
    $fixture.response = @{reachable=$true;status=302;body=$valid.body}
    if (Wait-WatchdogRolesReady 'C:\fixture' $configPath 18777 0) { throw 'Dashboard redirect was accepted.' }
}

# A failed task query is not proof that the supervisor exited.
& {
    . (Join-Path $PSScriptRoot 'watchdog-install-transaction.ps1')
    function Get-ScheduledTask {
        [CmdletBinding()]param($TaskName,$TaskPath)
        Write-Error 'fixture scheduler unavailable'
    }
    $queryFailed = $false
    try { Wait-InstallSupervisorTaskStopped (Join-Path ([IO.Path]::GetTempPath()) 'watchdog-query-fixture') }
    catch { $queryFailed = $_.Exception.Message -like '*fixture scheduler unavailable*' }
    if (-not $queryFailed) { throw 'A failed supervisor query was accepted as exit proof.' }
    function Get-ScheduledTask { [CmdletBinding()]param($TaskName,$TaskPath) }
    Wait-InstallSupervisorTaskStopped (Join-Path ([IO.Path]::GetTempPath()) 'watchdog-query-fixture')
}

# A running legacy supervisor checks the stop generation only after its 15-second sleep.
& {
    . (Join-Path $PSScriptRoot 'watchdog-install-transaction.ps1')
    $fixtureInstall = Join-Path ([IO.Path]::GetTempPath()) 'watchdog-legacy-wait-fixture'
    $spec = Get-InstallSupervisorTaskSpec $fixtureInstall
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $observedStates = [Collections.Generic.List[string]]::new()
    function Get-ScheduledTask {
        [CmdletBinding()]param($TaskName,$TaskPath)
        [pscustomobject]@{TaskName=$spec.name;State=$(if ($timer.Elapsed.TotalSeconds -lt 15) {'Running'} else {'Ready'})}
    }
    function Assert-InstallSupervisorTask {
        param($Task,$Spec,[switch]$AllowLegacyAction)
        if (-not $AllowLegacyAction) { throw 'Legacy task identity was not checked.' }
        $observedStates.Add([string]$Task.State)
    }
    Wait-InstallSupervisorTaskStopped $fixtureInstall
    if ($observedStates[0] -ne 'Running' -or $observedStates[-1] -ne 'Ready') {
        throw 'The legacy task was not observed through graceful exit.'
    }
}

# Exercise backup creation on NTFS without invoking a service or registering a task.
& {
    Assert-Contains 'backs up against the planned configuration' '-PlannedConfigHash $plannedConfigHash'
    . (Join-Path $PSScriptRoot 'watchdog-install-transaction.ps1')
    $definition = $ast.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'New-UpdateBackup'}, $true)
    if (-not $definition) { throw 'Missing runtime backup preflight.' }
    . ([scriptblock]::Create($definition.Extent.Text))
    $root = Join-Path ([IO.Path]::GetTempPath()) ('watchdog-update-backup-' + [guid]::NewGuid().ToString('N'))
    $user = [Security.Principal.WindowsIdentity]::GetCurrent().User
    $writeJson = (Get-Command Write-WatchdogAtomicJson -CommandType Function).ScriptBlock
    function Write-WatchdogAtomicJson($Path,$Value,[switch]$PassThruHash) {
        & $writeJson $Path $Value -PassThruHash:$PassThruHash
        if ($damage) { [IO.File]::WriteAllText((Join-Path (Split-Path $Path -Parent) $damage),'changed') }
        if ($edit) {
            if ($edit -eq 'remove') { [IO.File]::Delete($payload) }
            else { [IO.File]::WriteAllText($edit,'independent change') }
        }
    }
    try {
        [void][IO.Directory]::CreateDirectory($root)
        $payload = Join-Path $root 'payload.txt'
        $settings = Join-Path $root 'devspace-watchdog.config.json'
        $incoming = [IO.Directory]::CreateDirectory((Join-Path $root 'source')).FullName
        $staged = Join-Path $incoming 'payload.txt'
        $addition = Join-Path $root 'addition.txt'
        [IO.File]::WriteAllText($settings,'{}')
        [IO.File]::WriteAllText($staged,'candidate')
        [IO.File]::WriteAllText((Join-Path $incoming 'addition.txt'),'new')
        $receipt = Join-Path $root 'watchdog-tray-install.json'
        [IO.File]::WriteAllText($payload,'installed')
        [IO.File]::WriteAllText($receipt,'{}')
        $change = @{name='payload.txt';targetExisted=$true;targetHash=(Get-WatchdogFileSha256 $payload);sourceHash=(Get-WatchdogFileSha256 $staged)}
        $new = @{name='addition.txt';targetExisted=$false;sourceHash=(Get-WatchdogFileSha256 (Join-Path $incoming 'addition.txt'))}
        $inputArgs = @{InstallDir=$root; SourceDir=$incoming; Changes=@($change,$new); MachineSlug='fixture'
            PlannedConfigHash=(Get-WatchdogFileSha256 $settings)
            PlannedRecordHash=(Get-WatchdogFileSha256 $receipt); SupervisorName='fixture'; SupervisorXml='<Task />'}
        $artifacts = @('payload.txt','watchdog-tray-install.json','previous-supervisor-task.xml','runtime-update-manifest.json')
        $edit = ''
        $damage = ''
        $verified = New-UpdateBackup @inputArgs
        & {
            $start = $source.IndexOf('# Fail outside the stop/rollback block.')
            $end = $source.IndexOf('$rolesStopped = $false',$start)
            $recheck = [scriptblock]::Create($source.Substring($start,$end-$start))
            $fn = $ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Assert-UpdateSupervisor'},$true)
            . ([scriptblock]::Create($fn.Extent.Text))
            $InstallDir = $root
            $recordPath = $receipt
            $plannedRecordHash = $inputArgs.PlannedRecordHash
            $record = @{schemaVersion=1}
            $supervisorSpec = Get-InstallSupervisorTaskSpec $root
            $previousSupervisorTaskXml = $inputArgs.SupervisorXml
            $taskXml = $previousSupervisorTaskXml
            $task = @{TaskName=$supervisorSpec.name; TaskPath='\'; State='Running'; Triggers=@()
                Actions=@(@{Execute=$supervisorSpec.executable; Arguments=$supervisorSpec.arguments})
                Principal=@{UserId=$supervisorSpec.user; LogonType='Interactive'; RunLevel='Limited'}
                Settings=@{Enabled=$true; AllowDemandStart=$true; MultipleInstances='IgnoreNew'; ExecutionTimeLimit='PT0S'}}
            function Get-ScheduledTask { [CmdletBinding()]param($TaskName,$TaskPath) $task }
            function Export-ScheduledTask { [CmdletBinding()]param($TaskName,$TaskPath) $taskXml }
            function Get-InstallUpdateAutostart {}
            $retained = Join-Path $root 'retained.txt'
            [IO.File]::WriteAllText($retained,'unchanged')
            $unchangedHashes = @{}
            $unchangedHashes[$retained] = Get-WatchdogFileSha256 $retained
            function Assert-RecheckRefused($reason) {
                try { & $recheck }
                catch { if ($_.Exception.Message -like $reason) { return }; throw }
                throw "Allowed downtime after backup despite $reason"
            }
            & $recheck
            $taskXml = '<Task changed="true" />'
            Assert-RecheckRefused '*task definition changed*'
            $taskXml = $previousSupervisorTaskXml
            $task.State = 'Disabled'
            Assert-RecheckRefused '*not in a usable state*'
            $task.State = 'Ready'
            & $recheck
            $record.schemaVersion = 2
            Assert-RecheckRefused '*recovery policy is missing*'
            $record.schemaVersion = 1
            $task.Actions[0].Arguments = 'changed'
            Assert-RecheckRefused '*identity/settings changed*'
            $task.Actions[0].Arguments = $supervisorSpec.arguments
            [IO.File]::WriteAllText($retained,'independent change')
            Assert-RecheckRefused '*installed file changed during backup*'
        }
        if (-not (Get-Acl -LiteralPath $verified.directory).AreAccessRulesProtected) { throw 'Runtime backup inherited parent access.' }
        foreach ($path in @($verified.directory) + @($artifacts | ForEach-Object { Join-Path $verified.directory $_ })) {
            $rules = (Get-Acl -LiteralPath $path).GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])
            if ($rules.Count -ne 1 -or $rules[0].IdentityReference -ne $user -or $rules[0].AccessControlType -ne 'Allow' -or
                $rules[0].FileSystemRights -ne 'FullControl') { throw "Unexpected runtime backup access: $path" }
        }
        foreach ($damage in $artifacts) {
            try { New-UpdateBackup @inputArgs; throw "Accepted damaged backup: $damage" }
            catch { if ($_.Exception.Message -notlike "*Backup verification failed: $damage*") { throw } }
        }
        $damage = ''
        $accepted = @()
        foreach ($edit in @($payload,'remove',$addition,$settings,$staged)) {
            try { [void](New-UpdateBackup @inputArgs); $accepted += $edit }
            catch { if ($_.Exception.Message -notlike '*changed during backup:*') { throw } }
            if ($edit -eq 'remove') {
                if ([IO.File]::Exists($payload)) { throw 'Recreated an independently removed target.' }
            } elseif ([IO.File]::ReadAllText($edit) -cne 'independent change') { throw "Lost edit to $edit" }
            [IO.File]::WriteAllText($payload,'installed')
            [IO.File]::WriteAllText($settings,'{}')
            [IO.File]::WriteAllText($staged,'candidate')
            [IO.File]::Delete($addition)
        }
        if ($accepted.Count) { throw "Backup allowed downtime with changed inputs: $accepted" }
        Write-Output 'PASS: backup rejected target edit, deletion, unexpected addition, settings drift and source drift before downtime.'
    } finally {
        if ([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($root)) -ne [IO.Path]::GetTempPath().TrimEnd('\') -or
            [IO.Path]::GetFileName($root) -notmatch '^watchdog-update-backup-[a-f0-9]{32}$') { throw 'Unexpected fixture path.' }
        if ([IO.Directory]::Exists($root)) { Remove-Item -LiteralPath $root -Recurse -Force }
    }
}

# Run the real transaction block with isolated files and lifecycle doubles.
$transaction = $ast.FindAll({param($node) $node -is [Management.Automation.Language.TryStatementAst] -and $node.Body.Extent.Text.Contains('$sourceBootstrap = Join-Path $SourceDir') -and -not $node.Body.Extent.Text.Contains('$lease = Enter-StackOperation $InstallDir')}, $true) | Select-Object -First 1
if (-not $transaction) { throw 'Runtime update transaction was not found.' }
$transactionBlock = [scriptblock]::Create($transaction.Extent.Text)
$backupLoop = $ast.Find({param($node) $node -is [Management.Automation.Language.ForEachStatementAst] -and $node.Body.Extent.Text.Contains('$backupFiles +=')}, $true)
$backupBlock = [scriptblock]::Create($backupLoop.Extent.Text)
$fixtureRoot = Join-Path ([IO.Path]::GetTempPath()) ('watchdog-update-rollback-' + [guid]::NewGuid().ToString('N'))
try {
    $SourceDir = Join-Path $fixtureRoot 'source'
    $InstallDir = Join-Path $fixtureRoot 'installed'
    [void][IO.Directory]::CreateDirectory($SourceDir)
    [void][IO.Directory]::CreateDirectory($InstallDir)
    $bootstrap = @'
param($Mode,$ConfigPath,$RuntimeDirectory)
$global:RuntimeRollbackFixture.events.Add($Mode)
switch ($Mode) {
    'Stop' {
        if ($global:RuntimeRollbackFixture.stopFails -and $global:RuntimeRollbackFixture.running) { throw 'fixture stop failed' }
        $global:RuntimeRollbackFixture.running = $false
    }
    'CheckStopped' {
        if ($global:RuntimeRollbackFixture.checkFails -and $global:RuntimeRollbackFixture.events.Contains('Run')) { throw 'fixture exit proof failed' }
        if ($global:RuntimeRollbackFixture.running) { throw 'fixture still running' }
    }
    'Run' {
        $global:RuntimeRollbackFixture.running = $true
        if ($global:RuntimeRollbackFixture.startFails -and $global:RuntimeRollbackFixture.events.FindAll({param($e) $e -eq 'Run'}).Count -eq 1) { throw 'fixture partially started' }
    }
    default { throw 'Unexpected lifecycle mode' }
}
'@
    foreach ($dir in @($SourceDir,$InstallDir)) { [IO.File]::WriteAllText((Join-Path $dir 'devspace-watchdog-bootstrap.ps1'),$bootstrap) }
    function Enter-StackOperation { param($Path) if ($global:RuntimeRollbackFixture.leaseFails) { throw 'fixture lease busy' }; 'fixture-lease' }
    function Exit-StackOperation { param($Lease) $global:RuntimeRollbackFixture.events.Add('unlock') }
    . (Join-Path $PSScriptRoot 'watchdog-install-transaction.ps1')
    function Wait-InstallSupervisorTaskStopped { param($Path) $global:RuntimeRollbackFixture.events.Add('supervisor-stopped') }
    function Convert-InstallSupervisorTaskAction {
        param($Path,$Change)
        if ($TrayOnly) { throw 'Unexpected task migration' }
        if ($scenario -like 'task-rollback-*') {
            if ($Change) { $Change.changed=$true; $Change.expectedXml=$candidateXml }
            $global:RuntimeRollbackFixture.taskXml=$candidateXml
            return @{changed=$true}
        }
        @{changed=$false}
    }
    $supervisorSpec = Get-InstallSupervisorTaskSpec $InstallDir
    function Get-ScheduledTask {
        param($TaskName,$TaskPath,$ErrorAction)
        @{TaskName=$supervisorSpec.name; TaskPath='\'; State='Ready'; Triggers=@()
            Actions=@(@{Execute=$supervisorSpec.executable; Arguments=$supervisorSpec.arguments})
            Principal=@{UserId=$supervisorSpec.user; LogonType='Interactive'; RunLevel='Limited'}
            Settings=@{Enabled=$true; AllowDemandStart=$true; MultipleInstances='IgnoreNew'; ExecutionTimeLimit='PT0S'}}
    }
    function Start-ScheduledTask { param($TaskName,$TaskPath,$ErrorAction) $global:RuntimeRollbackFixture.events.Add('start-supervisor') }
    function Export-ScheduledTask { param($TaskName,$TaskPath) $global:RuntimeRollbackFixture.taskXml }
    function Register-ScheduledTask {
        param($TaskName,$TaskPath,$Xml,[switch]$Force)
        if ($scenario -notlike 'task-rollback-*') { throw 'Unexpected task registration' }
        $global:RuntimeRollbackFixture.taskXml=$Xml
        $global:RuntimeRollbackFixture.events.Add('restore-task')
    }
    function Confirm-UpdatedServices {
        $global:RuntimeRollbackFixture.events.Add('switch')
        throw 'fixture switch failed'
    }
    function Assert-UpdatePreservedState {
        $global:RuntimeRollbackFixture.events.Add('verify-retained')
        if ($scenario -eq 'tray-persistent') { throw 'fixture task changed' }
        if ($scenario -eq 'tray-rollback' -and $global:RuntimeRollbackFixture.events.Contains('readiness') -and
            !$global:RuntimeRollbackFixture.events.Contains('restore')) { throw 'fixture route changed' }
    }
    function Get-UpdateRouterRecovery {
        if ($scenario -eq 'router-foreign') { throw 'different Router' }
        return $scenario -eq 'router-absent'
    }
    function Start-WatchdogManagedService($Service) {
        if ($Service -ne 'router') { throw 'Wrong service' }
        $global:RuntimeRollbackFixture.events.Add('old-router')
        return @{success=$true;pid=7123}
    }
    function Wait-UpdateServiceHealth([int]$ExpectedRouterPid = 0) {
        if ($scenario -eq 'router-absent' -and $global:RuntimeRollbackFixture.events.Contains('restore') -and
            $ExpectedRouterPid -ne 7123) { throw 'Did not verify the restored Router owner.' }
        $global:RuntimeRollbackFixture.events.Add('check-services')
        if ($scenario -eq 'failed-service' -and !$global:RuntimeRollbackFixture.events.Contains('restore')) {
            throw 'fixture post-start service failure'
        }
        if ($scenario -eq 'failed-restored-service') { throw 'fixture unhealthy after restore' }
    }
    function Wait-WatchdogRolesReady {
        param($StateDir,$ConfigPath,$DashboardPort,$TimeoutSeconds)
        if ($StateDir -cne $InstallDir -or $ConfigPath -cne (Join-Path $InstallDir 'fixture.json') -or
            $DashboardPort -ne 18777 -or $TimeoutSeconds -ne 17) { throw 'Unexpected update or recovery readiness target' }
        $global:RuntimeRollbackFixture.events.Add('readiness')
        if ($global:RuntimeRollbackFixture.events.Contains('restore')) { return $scenario -ne 'rollback-readiness-failure' }
        if ($scenario -eq 'task-rollback-conflict') { $global:RuntimeRollbackFixture.taskXml=$foreignXml }
        return $global:RuntimeRollbackFixture.ready
    }
    function Get-WatchdogControlSettings { param($Config) @{dashboardPort=18777} }
    $coreAst = [Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'watchdog-control-core.ps1'), [ref]$null, [ref]$null)
    $hashFunction = $coreAst.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Get-WatchdogFileSha256'}, $true)
    . ([scriptblock]::Create($hashFunction.Extent.Text))
    $writeBytes = (Get-Command Write-WatchdogAtomicBytes -CommandType Function).ScriptBlock
    function Write-WatchdogAtomicBytes([string]$Path, [byte[]]$Bytes) {
        & $writeBytes $Path $Bytes
        $global:RuntimeRollbackFixture.events.Add('write-record')
        if ($scenario -eq 'published-receipt-edited') { [IO.File]::WriteAllText($Path, 'user receipt') }
    }
    $copyDefinition = $ast.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Copy-UpdateFile'}, $true)
    . ([scriptblock]::Create($copyDefinition.Extent.Text))
    $copyFile = (Get-Command Copy-UpdateFile -CommandType Function).ScriptBlock
    function Copy-UpdateFile {
        param($Source,$Destination,$ExpectedHash,[switch]$CreateNew,$DestinationHash)
        if ($global:RuntimeRollbackFixture.running) { throw 'attempted overwrite while fixture role was running' }
        $isRestore = [IO.Path]::GetDirectoryName($Source) -eq $backupDir
        $global:RuntimeRollbackFixture.events.Add($(if ($isRestore) {'restore'} else {'copy-new'}))
        $lockCopy = ($scenario -in @('retry-edit','retry-unchanged') -and -not $isRestore) -or
            ($scenario -eq 'restore-retry-edit' -and $isRestore -and $Destination -like '*payload.ps1') -or
            ($scenario -eq 'record-retry-edit' -and $isRestore -and $Destination -like '*record.json')
        if ($lockCopy) {
            # Hold a real Windows read lock for the first attempt. Release it at the retry boundary.
            $reader = [IO.File]::OpenRead($Destination)
            function Start-Sleep {
                param($Milliseconds)
                $reader.Dispose()
                $global:RuntimeRollbackFixture.events.Add('retry')
                if ($scenario -ne 'retry-unchanged') { [IO.File]::WriteAllText($Destination, 'user edit during retry') }
            }
        }
        try { & $copyFile $Source $Destination $ExpectedHash -CreateNew:$CreateNew -DestinationHash $DestinationHash }
        finally { if ($lockCopy) { $reader.Dispose() } }
        if ($scenario -eq 'copied-payload-edited' -and !$isRestore) { [IO.File]::WriteAllText($Destination, 'user edit') }
        if ($global:RuntimeRollbackFixture.copyFails -and !$isRestore) { throw 'fixture copy failed after replacing its destination' }
    }
    $previousSupervisorTaskXml='<Task version="1.3" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task"><RegistrationInfo><Description>original</Description></RegistrationInfo><Actions><Exec><Command>original.exe</Command></Exec></Actions></Task>'
    $candidateXml=$previousSupervisorTaskXml.Replace('original.exe','candidate.exe')
    $foreignXml=$candidateXml.Replace('>original<','>user edit<')
    foreach ($scenario in @('tray-healthy','tray-rollback','tray-persistent','healthy','router-refused','router-absent','router-foreign','failed-service','failed-restored-service','retry-edit','restore-retry-edit','record-retry-edit','retry-unchanged','readiness-failure','partial-start-failure','copy-failure','stop-failure','check-failure','rollback-readiness-failure','corrupt-record-backup','corrupt-later-backup','changed-source','addition-rollback','addition-conflict','existing-file-conflict','receipt-conflict','task-rollback-conflict','task-rollback-owned','copied-payload-edited','published-receipt-edited')) {
        $global:RuntimeRollbackFixture = @{events=[Collections.Generic.List[string]]::new(); running=$false; ready=$scenario -in @('healthy','router-refused','router-absent','router-foreign','failed-service','failed-restored-service','retry-unchanged'); startFails=$scenario -eq 'partial-start-failure'; copyFails=$scenario -eq 'copy-failure'; stopFails=$scenario -eq 'stop-failure'; checkFails=$scenario -eq 'check-failure'}
        $configPath = Join-Path $InstallDir 'fixture.json'; $config=@{}; $record=@{}; $recordPath=Join-Path $InstallDir 'record.json'
        $TrayOnly = $scenario -like 'tray-*'
        if ($TrayOnly) {
            $global:RuntimeRollbackFixture.ready=$true
            $record.backendFileHashes=@{'mcp-router.cjs'='original'}
        }
        $StartupTimeoutSeconds=17
        $payloadFiles=@('payload.ps1')
        $installedMap=@{'payload.ps1'=@{sha256='old'}}
        $backupDir=Join-Path $fixtureRoot "backup-$scenario"
        [void][IO.Directory]::CreateDirectory($backupDir)
        [IO.File]::WriteAllText((Join-Path $InstallDir 'payload.ps1'),'old payload')
        foreach ($directory in @($InstallDir,$backupDir)) { [IO.File]::WriteAllText((Join-Path $directory 'record.json'),'old record') }
        [IO.File]::WriteAllText((Join-Path $SourceDir 'payload.ps1'),'new payload')
        $changes=@([pscustomobject]@{name='payload.ps1';targetExisted=$true;targetHash=(Get-WatchdogFileSha256 (Join-Path $InstallDir 'payload.ps1'));sourceHash=(Get-WatchdogFileSha256 (Join-Path $SourceDir 'payload.ps1'))})
        if ($scenario -eq 'changed-source') { [IO.File]::WriteAllText((Join-Path $SourceDir 'payload.ps1'),'changed after planning') }
        if ($scenario -in @('addition-rollback','addition-conflict')) {
            $extra=Join-Path $InstallDir 'added.ps1'
            $newFile=Join-Path $SourceDir 'added.ps1'
            [IO.File]::WriteAllText($newFile,'candidate addition')
            $changes += [pscustomobject]@{name='added.ps1';targetExisted=$false;sourceHash=(Get-WatchdogFileSha256 $newFile)}
            if ($scenario -eq 'addition-conflict') { [IO.File]::WriteAllText($extra,'user addition') }
        }
        $backupFiles=@()
        . $backupBlock
        if ($scenario -eq 'addition-rollback') {
            $addedEntry = @($backupFiles | Where-Object name -EQ 'added.ps1')
            if ($addedEntry.Count -ne 1 -or $addedEntry[0].existed -ne $false -or $addedEntry[0].sourceSha256 -ne (Get-WatchdogFileSha256 $newFile)) {
                throw 'Backup manifest omitted the candidate hash for a newly introduced file.'
            }
        }
        $recordBackup=Join-Path $backupDir 'record.json'; $recordBackupHash=Get-WatchdogFileSha256 $recordBackup
        $supervisorChange=@{expectedXml=$previousSupervisorTaskXml;changed=$false}
        if ($scenario -eq 'existing-file-conflict') { [IO.File]::WriteAllText((Join-Path $InstallDir 'payload.ps1'),'user edit') }
        if ($scenario -eq 'receipt-conflict') { [IO.File]::WriteAllText($recordPath,'user receipt') }
        if ($scenario -eq 'corrupt-record-backup') { [IO.File]::WriteAllText($recordBackup,'damaged receipt') }
        if ($scenario -eq 'corrupt-later-backup') {
            $later = Join-Path $backupDir 'second.ps1'
            [IO.File]::WriteAllText($later,'original')
            $backupFiles += @{name='second.ps1';existed=$true;path=$later;sha256=(Get-WatchdogFileSha256 $later)}
            [IO.File]::WriteAllText($later,'damaged')
        }
        $routerChanged=$scenario -like 'router-*'
        $lease='fixture-lease'; $rolesStopped=$false; $failureMessage=''
        try { . $transactionBlock } catch { $failureMessage=$_.Exception.Message }
        $events=$global:RuntimeRollbackFixture.events
        if ($TrayOnly) {
            $expectedChecks = if ($scenario -eq 'tray-rollback') { 4 } else { 2 }
            if ($events.Contains('switch') -or $events.Contains('old-router') -or $record.backendFileHashes.'mcp-router.cjs' -cne 'original' -or
                @($events | Where-Object { $_ -eq 'verify-retained' }).Count -ne $expectedChecks) {
                throw "Tray-only violated retention checks: $events $failureMessage"
            }
            if ($scenario -eq 'tray-rollback' -and $failureMessage -notlike '*payload was restored*fixture route changed*') {
                throw "Missing Tray-only recovery after route drift: $failureMessage"
            }
        }
        if ($scenario -eq 'tray-persistent') {
            if ($failureMessage -notlike '*Rollback also needs attention*fixture task changed*' -or
                $events.Contains('Run') -or $events.Contains('start-supervisor') -or
                [IO.File]::ReadAllText((Join-Path $InstallDir 'payload.ps1')) -cne 'old payload' -or
                [IO.File]::ReadAllText($recordPath) -cne 'old record') { throw "Unexpected relaunch after persistent drift: $events $failureMessage" }
        } elseif ($scenario -like '*retry-edit') {
            $edited = if ($scenario -eq 'record-retry-edit') { $recordPath } else { Join-Path $InstallDir 'payload.ps1' }
            if (-not $events.Contains('retry') -or $failureMessage -notlike '*Rollback also needs attention*' -or
                $failureMessage -notlike '*Destination changed before write*' -or
                [IO.File]::ReadAllText($edited) -cne 'user edit during retry') {
                throw "$scenario overwrote a concurrent edit or failed to report the conflict: $failureMessage"
            }
        } elseif ($scenario -in @('healthy','retry-unchanged','tray-healthy')) {
            if ($scenario -eq 'retry-unchanged' -and -not $events.Contains('retry')) { throw 'Expected a sharing violation and retry.' }
            if ($failureMessage -or $events.Contains('restore')) { throw "Healthy update failed: $failureMessage" }
            if ([IO.File]::ReadAllText((Join-Path $InstallDir 'payload.ps1')) -ne 'new payload') { throw 'Successful update did not copy its payload.' }
        } elseif ($scenario -eq 'router-foreign') {
            if ($events.Contains('restore') -or $events.Contains('old-router') -or $failureMessage -notlike '*different Router*') {
                throw 'Unknown Router must not be overwritten or stopped.'
            }
        } elseif ($scenario -in @('failed-service','failed-restored-service','router-refused','router-absent')) {
            if ($scenario -like 'router-*' -and ($failureMessage -notlike '*payload was restored*fixture switch failed*' -or
                $events.Contains('old-router') -ne ($scenario -eq 'router-absent'))) { throw "Wrong recovery after $scenario $failureMessage" }
            if ([IO.File]::ReadAllText((Join-Path $InstallDir 'payload.ps1')) -cne 'old payload' -or
                [IO.File]::ReadAllText($recordPath) -cne 'old record' -or
                @($events | Where-Object { $_ -eq 'check-services' }).Count -ne 2) {
                throw "Post-start failure must restore and recheck services: $scenario $failureMessage"
            }
            if ($scenario -eq 'failed-service' -and $failureMessage -notlike '*payload was restored*fixture post-start service failure*') { throw $failureMessage }
            if ($scenario -eq 'failed-restored-service' -and $failureMessage -notlike '*Rollback also needs attention*fixture unhealthy after restore*') { throw $failureMessage }
        } elseif ($scenario -eq 'task-rollback-conflict') {
            if ($failureMessage -notlike '*Rollback also needs attention*Supervisor task definition changed*' -or $events.Contains('restore-task') -or $events.Contains('restore') -or $global:RuntimeRollbackFixture.taskXml -cne $foreignXml) {
                throw "Task conflict was mishandled during rollback: $failureMessage"
            }
        } elseif ($scenario -eq 'copied-payload-edited') {
            if ($events.Contains('write-record') -or $events.Contains('Run') -or $failureMessage -notlike '*unrecognized installed file*' -or
                [IO.File]::ReadAllText((Join-Path $InstallDir 'payload.ps1')) -cne 'user edit' -or [IO.File]::ReadAllText($recordPath) -cne 'old record') {
                throw 'The updater accepted an independent payload edit after copying the candidate.'
            }
        } elseif ($scenario -eq 'published-receipt-edited') {
            if ($events.Contains('Run') -or $events.Contains('restore') -or $failureMessage -notlike '*unrecognized install record*' -or
                [IO.File]::ReadAllText($recordPath) -cne 'user receipt') {
                throw 'The updater claimed an independently edited receipt as its own.'
            }
        } elseif ($scenario -eq 'existing-file-conflict') {
            if ($failureMessage -notlike '*Rollback also needs attention*' -or [IO.File]::ReadAllText((Join-Path $InstallDir 'payload.ps1')) -cne 'user edit') {
                throw 'An existing file edited after backup was overwritten.'
            }
        } elseif ($scenario -eq 'receipt-conflict') {
            if ($failureMessage -notlike '*Rollback also needs attention*' -or [IO.File]::ReadAllText($recordPath) -cne 'user receipt') {
                throw 'An install receipt edited after backup was overwritten.'
            }
        } elseif ($scenario -eq 'addition-conflict') {
            if ($failureMessage -notlike '*Rollback also needs attention*' -or [IO.File]::ReadAllText($extra) -cne 'user addition') {
                throw 'A file created after planning was overwritten or removed.'
            }
        } elseif ($scenario -in @('corrupt-record-backup','corrupt-later-backup')) {
            if ($failureMessage -notlike '*backup hash mismatch*' -or $events.Contains('restore') -or
                [IO.File]::ReadAllText((Join-Path $InstallDir 'payload.ps1')) -ne 'new payload') {
                throw "Invalid rollback input changed a destination or went unreported: $scenario"
            }
        } elseif ($scenario -in @('stop-failure','check-failure')) {
            if ($failureMessage -notlike '*Rollback also needs attention*' -or $events.Contains('restore')) { throw 'Unconfirmed shutdown must preserve the files.' }
        } elseif ($scenario -eq 'rollback-readiness-failure') {
            if ($failureMessage -notlike '*Rollback also needs attention*' -or
                $failureMessage -notlike "*$backupDir*" -or $events[-1] -ne 'readiness' -or
                [IO.File]::ReadAllText($recordPath) -ne 'old record') {
                throw "Rollback reported recovery without confirming the restored installation was ready: $failureMessage"
            }
        } else {
            if ($scenario -eq 'task-rollback-owned' -and $global:RuntimeRollbackFixture.taskXml -cne $previousSupervisorTaskXml) { throw 'Rollback did not restore the original task.' }
            if ($scenario -eq 'addition-rollback' -and [IO.File]::Exists($extra)) { throw 'Rollback retained the verified candidate addition.' }
            if ($scenario -eq 'changed-source' -and $failureMessage -notlike '*Staged file hash mismatch*') { throw 'Changed source was accepted.' }
            if ($failureMessage -notlike '*payload was restored*' -or -not $events.Contains('restore')) { throw "$scenario did not safely restore: $failureMessage" }
            $firstRestore=if ($events.Contains('restore-task')) { $events.IndexOf('restore-task') } else { $events.IndexOf('restore') }
            if ($events[$firstRestore-1] -ne 'CheckStopped') { throw "$scenario restored without stopped-role proof." }
            if ([IO.File]::ReadAllText((Join-Path $InstallDir 'payload.ps1')) -ne 'old payload' -or [IO.File]::ReadAllText($recordPath) -ne 'old record') { throw "$scenario did not restore the actual files." }
        }
    }
} finally {
    Remove-Variable RuntimeRollbackFixture -Scope Global -ErrorAction SilentlyContinue
    if ([IO.Path]::GetFullPath($fixtureRoot) -ne $fixtureRoot -or -not $fixtureRoot.StartsWith([IO.Path]::GetTempPath(),[StringComparison]::OrdinalIgnoreCase)) { throw 'Fixture cleanup escaped its temporary directory.' }
    Remove-Item -LiteralPath $fixtureRoot -Recurse -Force
}
# Exercise the real shared lease with a second PowerShell process and disposable paths.
$gateRoot = Join-Path ([IO.Path]::GetTempPath()) ('watchdog-update-lease-' + [guid]::NewGuid().ToString('N'))
$previousToken = $env:DEVSPACE_STACK_OPERATION_TOKEN
$previousJob = $env:DEVSPACE_STACK_JOB_ID
$heldLease = $null
try {
    . (Join-Path $PSScriptRoot 'stack-operation.ps1')
    $env:DEVSPACE_STACK_OPERATION_TOKEN = $null
    $env:DEVSPACE_STACK_JOB_ID = $null
    $gateInstall = Join-Path $gateRoot "installed-'fixture"
    [void][IO.Directory]::CreateDirectory($gateInstall)
    & {
        # Only exercise the confirmation boundary. No installer, live key, or runtime changes.
        . (Join-Path $PSScriptRoot 'watchdog-control-core.ps1')
        $start = $source.IndexOf('$confirmUpdate = $Apply')
        $end = $source.IndexOf('if ($SignTrayPlan) { return }', $start)
        $confirm = [scriptblock]::Create($source.Substring($start, $end - $start))
        $InstallDir = $gateInstall
        $Apply = $ApproveArchive = $true
        $preflight = @{services=@{router=@{pid=42; processStartTicks=123}}}
        $changes = @('fixture.txt')
        $receipt = Join-Path $InstallDir 'receipt.txt'
        $readUpdatePlan = {
            $checks++
            if ((Test-StackOperationBusy $InstallDir) -ne ($checks -eq 2)) { throw 'Incorrect verification lease.' }
            $plannedRecordHash = Get-WatchdogFileSha256 $receipt
            [void](Get-TrayPlanProof $key ('A'*64) $plannedRecordHash ('B'*64) $proof)
        }
        function Confirm-TrayOwnerAction($Phrase) {
            if ($checks -ne 1 -or (Test-StackOperationBusy $InstallDir)) { throw 'Unexpected confirmation timing.' }
            $events.Add($Phrase)
            if ($case -eq 'cancel') { throw 'Cancelled.' }
            if ($case -eq 'receipt') { [IO.File]::WriteAllText($receipt, 'edited') }
            if ($case -eq 'router') { $preflight.services.router.processStartTicks++ }
        }
        $fn = $ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-TrayPlanProof'}, $true)
        . ([scriptblock]::Create($fn.Extent.Text))
        $key = [Security.Cryptography.CngKey]::Create([Security.Cryptography.CngAlgorithm]::ECDsaP256)
        try {
            foreach ($case in 'invalid','cancel','receipt','router','unchanged') {
                $lease = $failure = $null
                $checks = 0
                $events = [Collections.Generic.List[string]]::new()
                [IO.File]::WriteAllText($receipt, 'original')
                $proof = Get-TrayPlanProof $key ('A'*64) (Get-WatchdogFileSha256 $receipt) ('B'*64)
                if ($case -eq 'invalid') { [IO.File]::WriteAllText($receipt, 'mismatch') }
                try { . $confirm 6>$null }
                catch { $failure = $_.Exception.Message }
                finally { if ($lease) { Exit-StackOperation $lease } }
                $expected = switch ($case) {
                    'cancel' { 'Cancelled.' }
                    'router' { 'Tray installation changed during confirmation.*' }
                    'unchanged' { '' }
                    default { 'Personal Tray approval does not match*' }
                }
                if ([string]$failure -notlike $expected -or $events.Count -ne [int]($case -ne 'invalid') -or
                    $checks -ne (1 + [int]($case -notin 'invalid','cancel'))) { throw "Confirmation case $case failed: $failure" }
            }
        } finally { $key.Dispose() }
        Write-Host 'PASS: verify before confirmation, wait outside lease, reject cancellation and changed receipt or Router.'
    }
    $securityPredicate = $ast.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Test-UpdateKasperskyEndpointSecurity'}, $true)
    . ([scriptblock]::Create($securityPredicate.Extent.Text))
    $restricted = Test-UpdateKasperskyEndpointSecurity
    function Invoke-GateFixture {
        $psi = New-Object Diagnostics.ProcessStartInfo
        $psi.FileName = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $psi.WorkingDirectory = $gateRoot
        $psi.Arguments = if ($restricted) {
            "-NoProfile -File `"$PSCommandPath`" -LeaseOnly"
        } else {
            "-NoProfile -File `"$path`" -InstallDir `"$gateInstall`" -SourceDir `"$PSScriptRoot`" -Apply"
        }
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.WindowStyle = 'Hidden'
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $child = [Diagnostics.Process]::Start($psi)
        try {
            $stdout = $child.StandardOutput.ReadToEndAsync()
            $stderr = $child.StandardError.ReadToEndAsync()
            $child.WaitForExit()
            return @{code=$child.ExitCode; text=($stdout.Result + $stderr.Result)}
        } finally { $child.Dispose() }
    }
    $heldLease = Enter-StackOperation $gateInstall
    $env:DEVSPACE_STACK_OPERATION_TOKEN = $null
    $result = Invoke-GateFixture
    if ($result.code -eq 0 -or $result.text -notlike '*Another stack installation*') { throw "Live shared lease was bypassed: $($result.text)" }
    Exit-StackOperation $heldLease
    $heldLease = $null
    $directory = Join-Path $gateInstall 'stack-management'
    if ($restricted) {
        Write-Host 'SKIP: batch updates restricted. Testing the shared lease only, without updater Apply or its legacy Node lock check.'
    } else {
        $legacyLock = Join-Path $directory 'node-runtime-update.lock'
        [IO.File]::WriteAllText($legacyLock, 'old updater fixture')
        $result = Invoke-GateFixture
        if ($result.code -eq 0 -or $result.text -notlike '*older Node runtime update*') { throw "Older updater lock was bypassed: $($result.text)" }
        if ([IO.File]::ReadAllText($legacyLock) -ne 'old updater fixture') { throw 'Older updater lock was modified.' }
        [IO.File]::Delete($legacyLock)
    }
    [void][IO.Directory]::CreateDirectory((Join-Path $directory 'jobs'))
    $job = 'a' * 24
    [IO.File]::WriteAllText((Join-Path $directory 'active.json'), (@{id=$job} | ConvertTo-Json))
    [IO.File]::WriteAllText((Join-Path $directory "jobs\$job.json"), (@{id=$job;phase='rollback_failed'} | ConvertTo-Json))
    $result = Invoke-GateFixture
    if ($result.code -eq 0 -or $result.text -notlike '*job is still running or requires recovery*') { throw "Durable recovery reservation was bypassed: $($result.text)" }
    [IO.File]::Delete((Join-Path $directory 'active.json'))
    $result = Invoke-GateFixture
    $expectedFailure = if ($restricted) { 'fixture failure after acquiring lease' } else { 'requires an existing verified Watchdog Tray installation' }
    if ($result.code -eq 0 -or $result.text -notlike "*$expectedFailure*") { throw "Expected isolated preflight failure: $($result.text)" }
    if (Test-StackOperationBusy $gateInstall) { throw 'Failed preflight leaked the shared lease.' }
    if ([IO.File]::ReadAllText((Get-StackOperationPath $gateInstall))) { throw 'Failed preflight did not clear its lease record.' }
    if ([IO.Directory]::Exists((Join-Path $gateInstall 'configuration-backups'))) { throw 'Preflight failure created a backup.' }
    Write-Host 'PASS: live cross-process lease, durable failed-job reservation, and lease release after failure.'
} finally {
    Exit-StackOperation $heldLease
    $env:DEVSPACE_STACK_OPERATION_TOKEN = $previousToken
    $env:DEVSPACE_STACK_JOB_ID = $previousJob
    if ([IO.Path]::GetFullPath($gateRoot) -ne $gateRoot -or [IO.Path]::GetDirectoryName($gateRoot) -ne ([IO.Path]::GetTempPath().TrimEnd('\'))) { throw 'Lease fixture cleanup escaped its temporary directory.' }
    if ([IO.Directory]::Exists($gateRoot)) { Remove-Item -LiteralPath $gateRoot -Recurse -Force }
}
Write-Host 'installed runtime updater checks passed: existing-install-only, shared lease, bounded supervisor action migration, lifecycle proof, backup and router-only restart.'
