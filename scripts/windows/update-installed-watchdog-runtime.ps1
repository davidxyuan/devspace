[CmdletBinding()]
param(
    [string]$InstallDir = "$env:USERPROFILE\.devspace",
    [string]$SourceDir,
    [string]$ExpectedMachineSlug = "",
    [int]$StartupTimeoutSeconds = 30,
    [switch]$AllowHermesBusyTransport,
    [switch]$TrayOnly,
    [switch]$RequireSignedCatalog,
    [switch]$Apply,
    [string]$ReviewedTrayPlanSHA256,
    [switch]$PrepareTrayCatalog,
    [string]$SignTrayCatalogWith,
    [string]$UnsignedCatalogSHA256,
    [string]$ApproveTrayCatalogSHA256,
    [switch]$SignTrayPlan,
    [string]$TrayPlanSignature,
    [string]$ReviewedArchive,
    [string]$ReviewedArchiveSHA256,
    [string]$GitHubBuildCommit,
    [switch]$VerifyBuildOnly,
    [switch]$ApproveArchive
)

$ErrorActionPreference = 'Stop'
$signing = $PSBoundParameters.ContainsKey('SignTrayCatalogWith') -or $PSBoundParameters.ContainsKey('UnsignedCatalogSHA256')
$approving = $PSBoundParameters.ContainsKey('ApproveTrayCatalogSHA256')
$verifyPlan = $PSBoundParameters.ContainsKey('TrayPlanSignature')
$archiveReview = $PSBoundParameters.ContainsKey('ReviewedArchive') -or $PSBoundParameters.ContainsKey('ReviewedArchiveSHA256')
$tray35Zip = '94863733a232b7fefdd26cc924ba394713b0efe53a904a6c0353327ae155f542'
if ($ReviewedArchiveSHA256 -ieq $tray35Zip -and ($SignTrayPlan -or $verifyPlan) -and !$GitHubBuildCommit) {
    throw 'Signing or accepting this Tray 35 ZIP requires GitHub build and Windows checks.'
}
if ($VerifyBuildOnly -or $PSBoundParameters.ContainsKey('GitHubBuildCommit')) {
    if ($GitHubBuildCommit -cnotmatch '\A[0-9a-f]{40}\z' -or !$ReviewedArchive -or
        $ReviewedArchiveSHA256 -notmatch '\A[a-f0-9]{64}\z' -or
        ($VerifyBuildOnly -and (!$SourceDir -or $PSBoundParameters.Count -ne 5))) {
        throw 'GitHub build verification needs a reviewed ZIP, SHA-256 and full commit. VerifyBuildOnly accepts only those inputs and SourceDir.'
    }
}
if (!$VerifyBuildOnly -and ($archiveReview -or $ApproveArchive) -and ([bool]$Apply -ne [bool]$ApproveArchive -or
    ($Apply -and (!$verifyPlan -or $SignTrayPlan)) -or !($SignTrayPlan -or $verifyPlan) -or !$ReviewedArchive -or
    $ReviewedArchiveSHA256 -notmatch '\A[a-fA-F0-9]{64}\z')) {
    throw 'Personal archive review requires the ZIP and digest. Applying requires ApproveArchive and a prior signature.'
}
if ($SignTrayPlan -or $verifyPlan) {
    if (!$TrayOnly -or !$ExpectedMachineSlug -or !$ReviewedTrayPlanSHA256 -or $AllowHermesBusyTransport -or
        ($SignTrayPlan -and ($Apply -or $verifyPlan)) -or
        ($verifyPlan -and $TrayPlanSignature -cnotmatch '\A[A-Za-z0-9+/]{86}==\z')) {
        throw 'Personal plan approval needs a reviewed Tray-only plan and target. Sign only in preview, or supply one signature for verification.'
    }
}
if ($PrepareTrayCatalog -or $signing) {
    $allowed = if ($PrepareTrayCatalog) { @('SourceDir','PrepareTrayCatalog') } else { @('SourceDir','SignTrayCatalogWith','UnsignedCatalogSHA256') }
    if (!$SourceDir -or $PSBoundParameters.Count -ne $allowed.Count -or @($PSBoundParameters.Keys | Where-Object { $_ -notin $allowed }).Count) {
        throw 'Catalog preparation and signing are separate actions. Supply only the source directory and one action.'
    }
    if ($signing -and ($SignTrayCatalogWith -notmatch '\A[a-f0-9]{40}\z' -or $UnsignedCatalogSHA256 -notmatch '\A[a-f0-9]{64}\z')) {
        throw 'Signing requires the personal code signing certificate thumbprint and unsigned catalog SHA-256.'
    }
}
if ($approving) {
    if (!$Apply -or !$TrayOnly -or !$ExpectedMachineSlug -or !$ReviewedTrayPlanSHA256 -or $AllowHermesBusyTransport -or
        $ApproveTrayCatalogSHA256 -notmatch '\A[a-f0-9]{64}\z') {
        throw 'Owner approval requires a signed catalog digest, reviewed Tray plan, expected machine, TrayOnly and Apply.'
    }
    $RequireSignedCatalog = $true
}
if ($PSBoundParameters.ContainsKey('ReviewedTrayPlanSHA256') -and
    (-not $TrayOnly -or $ReviewedTrayPlanSHA256 -notmatch '\A[0-9a-fA-F]{64}\z')) {
    throw 'ReviewedTrayPlanSHA256 requires a full SHA-256 and TrayOnly.'
}
if ($PSBoundParameters.ContainsKey('ExpectedMachineSlug') -and [string]::IsNullOrWhiteSpace($ExpectedMachineSlug)) {
    throw 'ExpectedMachineSlug requires a nonblank value.'
}
if (-not $PSBoundParameters.ContainsKey('SourceDir')) { $SourceDir = $PSScriptRoot }
$InstallDir = [IO.Path]::GetFullPath($InstallDir)
$SourceDir = [IO.Path]::GetFullPath($SourceDir)
if ($StartupTimeoutSeconds -lt 10 -or $StartupTimeoutSeconds -gt 60) { throw 'StartupTimeoutSeconds must be from 10 through 60.' }

$payloadFiles = @(
    'watchdog-control-core.ps1',
    'stack-operation.ps1',
    'stack-host-management.ps1',
    'watchdog-install-transaction.ps1',
    'devspace-watchdog-tray.ps1',
    'devspace-watchdog-tray-ui.ps1',
    'devspace-watchdog-bootstrap.ps1',
    'devspace-control-center.html',
    'run-devspace-watchdog-tray-hidden.vbs',
    'uninstall-devspace-watchdog-tray.ps1',
    'restore-old-watchdog.ps1'
)
$backendFiles = @('devspace-watchdog.ps1','devspace-watchdog-legacy.ps1','mcp-router.cjs')
$allFiles = @($payloadFiles + $backendFiles)
$catalogNames = $allFiles + @('update-installed-watchdog-runtime.ps1','update-installed-watchdog-runtime.cjs')
$configPath = Join-Path $InstallDir 'devspace-watchdog.config.json'
$recordPath = Join-Path $InstallDir 'watchdog-tray-install.json'

function Confirm-TrayOwnerAction([string]$Phrase) {
    if (![Environment]::UserInteractive -or [Console]::IsInputRedirected) {
        throw 'Personal signing and approval require an interactive console.'
    }
    if ((Read-Host "Type $Phrase to confirm") -cne $Phrase) { throw 'Owner action cancelled.' }
}
function Get-TrayPlanProof([Security.Cryptography.CngKey]$Key, [string]$PlanHash, [string]$ReceiptHash, [string]$ConfigHash, [string]$Signature, [string]$CatalogHash, [string]$ArchiveHash, [string]$BuildCommit) {
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $fields = @('DevSpace.Tray.PlanApproval.v1', [Environment]::MachineName, $sid, $PlanHash.ToUpperInvariant(), $ReceiptHash, $ConfigHash)
    if ($CatalogHash) {
        if ($CatalogHash -notmatch '\A[0-9a-fA-F]{64}\z') { throw 'Invalid verified release digest.' }
        $fields += @('VerifiedCatalogSHA256', $CatalogHash.ToUpperInvariant())
    }
    if ($ArchiveHash) {
        if ($ArchiveHash -notmatch '\A[0-9a-fA-F]{64}\z') { throw 'Invalid archive digest.' }
        $fields += @('ArchiveReviewSHA256', $ArchiveHash.ToUpperInvariant())
    }
    if ($BuildCommit) {
        if (!$ArchiveHash -or $BuildCommit -cnotmatch '\A[0-9a-f]{40}\z') { throw 'Invalid GitHub build approval.' }
        # Never reuse a build-only signature for a release with the second verification.
        $fields += @('DevSpace.GitHub.OneClick.release/tray-35-build4.v1', $BuildCommit,
            'WindowsChecks.v1', '9bab87283d01aae9a34f45eeae6259103f67cfce', '51300815920/attempts/1')
    }
    $message = [Text.Encoding]::UTF8.GetBytes(($fields -join [char]0))
    $signer = [Security.Cryptography.ECDsaCng]::new($Key)
    try {
        $signer.HashAlgorithm = [Security.Cryptography.CngAlgorithm]::Sha256
        if (!$Signature) { $Signature = [Convert]::ToBase64String($signer.SignData($message)) }
        if (!$signer.VerifyData($message, [Convert]::FromBase64String($Signature))) {
            throw 'Personal Tray approval does not match this account, computer or plan.'
        }
        return $Signature
    } finally { $signer.Dispose() }
}
function Invoke-TrayPlanApproval([string]$PlanHash, [string]$ReceiptHash, [string]$ConfigHash, [string]$Signature, [string]$CatalogHash, [string]$ArchiveHash, [string]$BuildCommit) {
    $computer = [Environment]::MachineName
    $keyName = 'DevSpace.Tray.PlanApproval.v1'
    if ($CatalogHash) { Write-Host "Verified release catalog SHA-256 $CatalogHash" }
    elseif (!$ArchiveHash) { Write-Host 'Plan only. A signed release requires a separate approval for its exact catalog.' }
    if ($ArchiveHash) { Write-Host "Personal review of ZIP SHA-256 $ArchiveHash and plan $PlanHash. No release permission is granted." }
    if (!$Signature) {
        Write-Host "Sign your approval of Tray plan $PlanHash on $computer for this account only."
        Write-Host 'First use creates a personal non-exportable signing key. No certificate trust or release permission is granted.'
        Confirm-TrayOwnerAction "SIGN PLAN $computer"
    }
    $key = $null
    try {
        if ([Security.Cryptography.CngKey]::Exists($keyName)) {
            $key = [Security.Cryptography.CngKey]::Open($keyName)
        } elseif ($Signature) {
            throw 'This account has no Tray plan signing key.'
        } else {
            $options = [Security.Cryptography.CngKeyCreationParameters]::new()
            $options.KeyUsage = [Security.Cryptography.CngKeyUsages]::Signing
            $options.ExportPolicy = [Security.Cryptography.CngExportPolicies]::None
            $options.UIPolicy = [Security.Cryptography.CngUIPolicy]::new([Security.Cryptography.CngUIProtectionLevels]::ProtectKey)
            $key = [Security.Cryptography.CngKey]::Create([Security.Cryptography.CngAlgorithm]::ECDsaP256, $keyName, $options)
        }
        if ($key.IsMachineKey -or $key.Algorithm.Algorithm -cne 'ECDSA_P256' -or
            $key.ExportPolicy -ne 0 -or !$key.UIPolicy.ProtectionLevel) { throw 'Unexpected personal Tray key properties.' }
        $proof = Get-TrayPlanProof $key $PlanHash $ReceiptHash $ConfigHash $Signature -CatalogHash $CatalogHash -ArchiveHash $ArchiveHash -BuildCommit $BuildCommit
        if (!$Signature -and $ArchiveHash) { Write-Host "ArchiveReviewSignature $proof" }
        elseif (!$Signature) { Write-Host "TrayPlanSignature $proof" }
        Write-Host 'Personal plan signature verified. Release authorization is separate.'
    } finally {
        if ($key) { $key.Dispose() }
    }
}
function Invoke-TrayCatalogAction {
    Import-Module (Join-Path $PSHOME 'Modules\Microsoft.PowerShell.Security\Microsoft.PowerShell.Security.psd1') -ErrorAction Stop
    Import-Module (Join-Path $PSHOME 'Modules\Microsoft.PowerShell.Utility\Microsoft.PowerShell.Utility.psd1') -ErrorAction Stop
    if ([Management.Automation.WildcardPattern]::ContainsWildcardCharacters($SourceDir)) { throw 'Use a literal signing directory.' }
    $catalog = Join-Path $SourceDir 'devspace-watchdog-runtime.unsigned.cat'
    $published = Join-Path $SourceDir 'devspace-watchdog-runtime.cat'
    if (Test-Path -LiteralPath $published) { throw 'A release catalog already exists here.' }
    $paths = @($catalogNames | ForEach-Object { Join-Path $SourceDir $_ })
    foreach ($itemPath in @($SourceDir) + $paths) {
        if ([IO.File]::GetAttributes($itemPath) -band [IO.FileAttributes]::ReparsePoint) { throw 'Linked signing input.' }
    }
    if ($PrepareTrayCatalog) {
        if (Test-Path -LiteralPath $catalog) { throw 'Use a new directory for each unsigned catalog.' }
        $newPath = Join-Path $SourceDir ([guid]::NewGuid().ToString('N') + '.cat')
        [void](Microsoft.PowerShell.Security\New-FileCatalog -Path $paths -CatalogFilePath $newPath -CatalogVersion 2.0 -ErrorAction Stop)
        [IO.File]::Move($newPath, $catalog)
    }
    if ([IO.File]::GetAttributes($catalog) -band [IO.FileAttributes]::ReparsePoint) { throw 'Linked signing catalog.' }
    $info = Microsoft.PowerShell.Security\Test-FileCatalog -Path $paths -CatalogFilePath $catalog -Detailed -ErrorAction Stop
    if ($info.Status -ne 'Valid' -or $info.HashAlgorithm -ne 'SHA256' -or $info.CatalogItems.Count -ne $paths.Count -or
        $info.Signature.Status -ne 'NotSigned') { throw 'Expected an exact, unsigned SHA-256 catalog.' }
    foreach ($name in $catalogNames) {
        if ($info.CatalogItems[$name] -ne (Get-FileHash -LiteralPath (Join-Path $SourceDir $name) -Algorithm SHA256).Hash) {
            throw "Unexpected signing input: $name"
        }
    }
    $digest = (Get-FileHash -LiteralPath $catalog -Algorithm SHA256).Hash
    if ($PrepareTrayCatalog) { return $digest }
    if ($digest -ne $UnsignedCatalogSHA256) { throw 'Unsigned catalog differs from the reviewed digest.' }
    $now = [DateTime]::Now
    $keys = @(Get-ChildItem -LiteralPath Cert:\CurrentUser\My -CodeSigningCert | Where-Object {
        $_.Thumbprint -eq $SignTrayCatalogWith -and $_.HasPrivateKey -and $_.NotBefore -le $now -and $_.NotAfter -gt $now
    })
    if ($keys.Count -ne 1) { throw 'No matching current personal code signing certificate with a private key.' }
    Write-Host "Sign the 16-file Tray catalog in $SourceDir with $($keys[0].Subject) ($SignTrayCatalogWith)."
    Write-Host "Unsigned catalog SHA-256 $digest"
    Confirm-TrayOwnerAction 'SIGN'
    # Sign a fresh copy of the reviewed bytes, never a file in the package.
    $bytes = [IO.File]::ReadAllBytes($catalog)
    $hash = [Security.Cryptography.SHA256]::Create()
    try {
        if ([BitConverter]::ToString($hash.ComputeHash($bytes)).Replace('-', '') -ne $digest) { throw 'Catalog changed before signing.' }
    } finally { $hash.Dispose() }
    $temp = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N') + '.cat')
    $stream = [IO.File]::Open($temp, 'CreateNew', 'Write', 'None')
    try {
        try { $stream.Write($bytes, 0, $bytes.Length) } finally { $stream.Dispose() }
        $signature = Microsoft.PowerShell.Security\Set-AuthenticodeSignature -LiteralPath $temp -Certificate $keys[0] -HashAlgorithm SHA256 -ErrorAction Stop
        $checked = Microsoft.PowerShell.Security\Test-FileCatalog -Path $paths -CatalogFilePath $temp -Detailed -ErrorAction Stop
        if ($signature.Status -ne 'Valid' -or $checked.Status -ne 'Valid' -or $checked.Signature.Status -ne 'Valid' -or
            $checked.Signature.SignerCertificate.Thumbprint -ne $SignTrayCatalogWith) { throw 'Windows did not validate the signed catalog and selected signer.' }
        if ((Get-FileHash -LiteralPath $catalog).Hash -ne $digest) { throw 'Signing target changed.' }
        $signed = (Get-FileHash -LiteralPath $temp).Hash
        [IO.File]::Copy($temp, $published, $false)
        if ((Get-FileHash -LiteralPath $published).Hash -ne $signed) { throw 'Signed copy changed.' }
        Write-Host "Signed catalog SHA-256 $signed. No deployment was authorized or started."
    } finally { [IO.File]::Delete($temp) }
}
if ($PrepareTrayCatalog -or $signing) { Invoke-TrayCatalogAction; return }
if ([IO.File]::Exists((Join-Path $PSScriptRoot 'devspace-watchdog-runtime.unsigned.cat'))) {
    if (!$TrayOnly) { throw 'Staged release requires TrayOnly.' }
    $RequireSignedCatalog = $true
}

function Test-UpdateKasperskyEndpointSecurity {
    if (Get-Process -Name 'avp' -ErrorAction SilentlyContinue) { return $true }
    foreach ($root in @(${env:ProgramFiles(x86)}, $env:ProgramFiles)) {
        if ($root -and [IO.Directory]::Exists((Join-Path $root 'Kaspersky Lab'))) { return $true }
    }
    return $false
}

function Assert-UpdateCatalog([string]$Directory, [string[]]$Names, $Handles) {
    # A Node parent can pass a module search path for a different PowerShell edition.
    foreach ($module in 'Microsoft.PowerShell.Security','Microsoft.PowerShell.Utility') {
        Import-Module (Join-Path $PSHOME "Modules\$module\$module.psd1") -ErrorAction Stop
    }
    $catalog = Join-Path $Directory 'devspace-watchdog-runtime.cat'
    $paths = @($Names | ForEach-Object { Join-Path $Directory $_ })
    # Windows opens the payload exclusively during catalog verification. Pin the catalog first.
    if ([IO.File]::GetAttributes($catalog) -band [IO.FileAttributes]::ReparsePoint) { throw 'Linked runtime catalog.' }
    $Handles.Add([IO.File]::OpenRead($catalog))
    $info = Microsoft.PowerShell.Security\Test-FileCatalog -CatalogFilePath $catalog -Path $paths -Detailed -ErrorAction Stop
    if ($info.Status -ne 'Valid' -or $info.HashAlgorithm -ne 'SHA256' -or $info.CatalogItems.Count -ne $Names.Count) {
        throw 'Runtime catalog does not match the release.'
    }
    foreach ($name in $Names) {
        # Compare again through the handle kept open until the transaction finishes.
        $path = Join-Path $Directory $name
        if ([IO.File]::GetAttributes($path) -band [IO.FileAttributes]::ReparsePoint) { throw 'Linked release file.' }
        $stream = [IO.File]::OpenRead($path)
        $Handles.Add($stream)
        $hash = (Get-FileHash -InputStream $stream -Algorithm SHA256 -ErrorAction Stop).Hash
        if (!$hash -or $info.CatalogItems[$name] -ne $hash) { throw "Runtime catalog hash mismatch: $name" }
    }
    $cert = $info.Signature.SignerCertificate
    if (!$cert -or $info.Signature.Status -ne 'Valid') { throw 'Runtime catalog signature is missing or invalid.' }
    $publisher = Get-Item -LiteralPath "Cert:\LocalMachine\TrustedPublisher\$($cert.Thumbprint)" -ErrorAction Stop
    if (!$publisher -or $publisher.GetRawCertDataString() -cne $cert.GetRawCertDataString()) { throw 'Runtime signer is not a machine-trusted publisher.' }

    # Trust in a publisher does not approve every release. Only read the machine policy.
    $approved = [Microsoft.Win32.Registry]::GetValue('HKEY_LOCAL_MACHINE\SOFTWARE\Policies\DevSpace\Watchdog', 'ApprovedRuntimeCatalogSHA256', $null)
    $digest = (Get-FileHash -LiteralPath $catalog -Algorithm SHA256 -ErrorAction Stop).Hash
    if ($approved -isnot [string] -or $approved -notmatch '\A[a-fA-F0-9]{64}\z' -or $digest -ne $approved) {
        throw 'No matching machine approval for this signed release.'
    }
    return $digest
}

function Assert-TrayArchive([string]$Path, [string]$ExpectedHash, [string]$Directory, [string[]]$Names, $Handles) {
    Import-Module (Join-Path $PSHOME 'Modules\Microsoft.PowerShell.Utility\Microsoft.PowerShell.Utility.psd1') -ErrorAction Stop
    Add-Type -AssemblyName System.IO.Compression
    if ([IO.File]::GetAttributes($Path) -band [IO.FileAttributes]::ReparsePoint) { throw 'Linked review archive.' }
    $stream = [IO.File]::OpenRead($Path)
    $Handles.Add($stream)
    if ($stream.Length -gt 64MB -or
        (Microsoft.PowerShell.Utility\Get-FileHash -InputStream $stream -Algorithm SHA256 -ErrorAction Stop).Hash -ine $ExpectedHash) {
        throw 'ZIP changed after review.'
    }
    # The bootstrap can run even when it is absent from the list of changed files.
    $stream.Position = 0
    $zip = [IO.Compression.ZipArchive]::new($stream, [IO.Compression.ZipArchiveMode]::Read, $true)
    try {
        $files = @{}
        foreach ($entry in $zip.Entries) {
            if ($files.ContainsKey($entry.FullName)) { throw 'Duplicate ZIP entry.' }
            $files[$entry.FullName] = $entry
        }
        foreach ($name in $Names) {
            $key = "package/scripts/windows/$name"
            $item = $files[$key]
            $file = Join-Path $Directory $name
            if (!$item -or $item.FullName -cne $key -or $item.Length -gt 64MB -or
                ([IO.File]::GetAttributes($file) -band [IO.FileAttributes]::ReparsePoint)) { throw "Invalid archive input: $name" }
            $inputFile = [IO.File]::OpenRead($file)
            $Handles.Add($inputFile)
            $packed = $item.Open()
            try { $hash = (Microsoft.PowerShell.Utility\Get-FileHash -InputStream $packed -Algorithm SHA256 -ErrorAction Stop).Hash }
            finally { $packed.Dispose() }
            if ($item.Length -ne $inputFile.Length -or !$hash -or
                $hash -cne (Microsoft.PowerShell.Utility\Get-FileHash -InputStream $inputFile -Algorithm SHA256 -ErrorAction Stop).Hash) {
                throw "Runtime differs from reviewed ZIP: $name"
            }
        }
    } finally { $zip.Dispose() }
}

function Test-TrayWindowsChecks($Claim, [string]$Commit) {
    return ($Claim.commit -is [string] -and $Claim.commit -ceq $Commit -and
        $Claim.buildRun -is [string] -and $Claim.buildRun -ceq '51291563017' -and
        $Claim.windowsJob -is [string] -and $Claim.windowsJob -ceq '158443841153' -and
        $Claim.rollbackArtifact -is [string] -and $Claim.rollbackArtifact -ceq '17644328560' -and
        $Claim.scope -is [string] -and $Claim.scope -ceq 'windows-ci-only')
}

function Assert-GitHubTrayBuild([string]$Path, [string]$Digest, [string]$Commit, $Handles) {
    if ($Commit -cne '792c332b5a1412afa6bc9c207d01be99e8e7210c' -or $Digest -ine $tray35Zip) {
        throw 'Expected the exact Tray 35 Windows release candidate.'
    }
    # The caller holds the ZIP open for reading through consent and the transaction.
    # Never resolve an executable, trust root or verifier policy from the package.
    $gh = Join-Path $env:ProgramFiles 'GitHub CLI\gh.exe'
    if (![IO.File]::Exists($gh)) { $gh = Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Links\gh.exe' }
    if (![IO.File]::Exists($gh)) { throw 'GitHub CLI is required to verify this build.' }
    if ($env:GH_HOST -and $env:GH_HOST -ine 'github.com') { throw 'Expected github.com for Tray provenance.' }
    $item = Get-Item -LiteralPath $gh -ErrorAction Stop
    if ($item.LinkType -eq 'SymbolicLink') { $gh = @($item.Target)[0] }
    if ($gh -notmatch '\A[A-Z]:\\' -or ([IO.File]::GetAttributes($gh) -band [IO.FileAttributes]::ReparsePoint)) {
        throw 'Expected a local GitHub CLI executable.'
    }
    $Handles.Add([IO.File]::OpenRead($gh))
    Import-Module (Join-Path $PSHOME 'Modules\Microsoft.PowerShell.Security\Microsoft.PowerShell.Security.psd1') -ErrorAction Stop
    $publisher = Microsoft.PowerShell.Security\Get-AuthenticodeSignature -LiteralPath $gh
    if ($publisher.Status -ne 'Valid' -or
        $publisher.SignerCertificate.GetNameInfo([Security.Cryptography.X509Certificates.X509NameType]::SimpleName, $false) -cne 'GitHub, Inc.' -or
        [Diagnostics.FileVersionInfo]::GetVersionInfo($gh).OriginalFilename -ine 'gh.exe') {
        throw 'Expected the GitHub-signed GitHub CLI.'
    }
    $repo = 'davidxyuan/devspace'
    # Each proof must have its own pinned workflow, repository, revision and run.
    $policies = @(
        @{ref='refs/heads/release/tray-35-build4'; revision=$Commit; workflow='oneclick-fresh-windows.yml'
          run='51291563017'; type='https://slsa.dev/provenance/v1'; checkWindows=$false},
        @{ref='refs/heads/release/tray-35-verify1'; revision='9bab87283d01aae9a34f45eeae6259103f67cfce'; workflow='tray-35-verify.yml'
          run='51300815920'; type="https://github.com/$repo/attestations/tray-windows-checks/v1"; checkWindows=$true}
    )
    foreach ($policy in $policies) {
        $identity = "https://github.com/$repo/.github/workflows/$($policy.workflow)@$($policy.ref)"
        $options = @('attestation','verify',[IO.Path]::GetFullPath($Path),'--repo',$repo,
            '--cert-identity',$identity,'--source-ref',$policy.ref,'--source-digest',$policy.revision,
            '--signer-digest',$policy.revision,'--deny-self-hosted-runners','--predicate-type',$policy.type,'--format','json')
        $json = & $gh @options
        if ($LASTEXITCODE -ne 0 -or !$json) { throw "GitHub proof unavailable or rejected for $($policy.workflow)." }
        $accepted = $false
        foreach ($attestation in (($json -join [Environment]::NewLine) | ConvertFrom-Json -ErrorAction Stop)) {
            $result = $attestation.verificationResult
            $cert = $result.signature.certificate
            $statement = $result.statement
            if ($cert.sourceRepositoryIdentifier -ceq '1274438222' -and $cert.sourceRepositoryOwnerIdentifier -ceq '124700534' -and
                $cert.buildConfigURI -ceq $identity -and $cert.buildTrigger -ceq 'push' -and
                $cert.runInvocationURI -ceq "https://github.com/$repo/actions/runs/$($policy.run)/attempts/1" -and
                $cert.sourceRepositoryDigest -ceq $policy.revision -and $cert.buildSignerDigest -ceq $policy.revision -and
                $cert.runnerEnvironment -ceq 'github-hosted' -and $result.verifiedTimestamps -and
                $statement.predicateType -ceq $policy.type -and $statement.subject.Count -eq 1 -and
                $statement.subject[0].digest.sha256 -ieq $Digest -and
                (!$policy.checkWindows -or (Test-TrayWindowsChecks $statement.predicate $Commit))) {
                $accepted = $true
                break
            }
        }
        if (!$accepted) { throw "Verified evidence did not match $($policy.workflow)." }
    }
    return $Commit
}

$lease = $null
$releaseHandles = [Collections.Generic.List[IO.FileStream]]::new()
try {
$verifiedBuildCommit = $null
if ($VerifyBuildOnly) {
    Assert-TrayArchive $ReviewedArchive $ReviewedArchiveSHA256 $SourceDir $catalogNames $releaseHandles
    Assert-GitHubTrayBuild $ReviewedArchive $ReviewedArchiveSHA256 $GitHubBuildCommit $releaseHandles
    return
}
$applyRestriction = if (Test-UpdateKasperskyEndpointSecurity) {
    'DevSpace updater rule triggered by Kaspersky installation indicators. Batch updates are disabled without an approved signed runtime catalog. No file verdict was queried. Company signing policy was not assessed.'
}
$verifiedCatalogHash = $null
if ($ApproveArchive -and ([IO.File]::Exists((Join-Path $SourceDir 'devspace-watchdog-runtime.cat')) -or
    [IO.File]::Exists((Join-Path $SourceDir 'devspace-watchdog-runtime.unsigned.cat')) -or
    $null -ne [Microsoft.Win32.Registry]::GetValue('HKEY_LOCAL_MACHINE\SOFTWARE\Policies\DevSpace\Watchdog', 'ApprovedRuntimeCatalogSHA256', $null))) {
    $RequireSignedCatalog = $true
}
if ($RequireSignedCatalog -or [IO.File]::Exists((Join-Path $PSScriptRoot 'devspace-watchdog-runtime.cat'))) {
    try {
        if ($SourceDir -cne $PSScriptRoot) { throw 'The signed updater and runtime must share one directory.' }
        $verifiedCatalogHash = Assert-UpdateCatalog $PSScriptRoot $catalogNames $releaseHandles
        if ($verifiedCatalogHash -isnot [string] -or $verifiedCatalogHash -cnotmatch '\A[A-F0-9]{64}\z') { throw 'Missing verified release digest.' }
        if ($Apply -and $TrayOnly -and !$approving) { throw 'Signed Tray deployment requires explicit owner approval.' }
        if ($approving -and $verifiedCatalogHash -ne $ApproveTrayCatalogSHA256) {
            throw 'The signed catalog is not the one selected by the owner.'
        }
        $applyRestriction = $null
    } catch {
        throw "Batch updates are disabled. Runtime release verification failed: $($_.Exception.Message)"
    }
}
if ($Apply) {
    if ($applyRestriction) { throw $applyRestriction }
}
if ($archiveReview) {
    Assert-TrayArchive $ReviewedArchive $ReviewedArchiveSHA256 $SourceDir $catalogNames $releaseHandles
    if ($GitHubBuildCommit) {
        $verifiedBuildCommit = Assert-GitHubTrayBuild $ReviewedArchive $ReviewedArchiveSHA256 $GitHubBuildCommit $releaseHandles
        Write-Host "Verified GitHub build $verifiedBuildCommit and Windows checks 51300815920. Device authorization is separate."
    }
    Write-Host "Archive: $ReviewedArchive"
}
foreach ($name in @('watchdog-control-core.ps1','watchdog-install-transaction.ps1','stack-operation.ps1','devspace-watchdog-bootstrap.ps1')) {
    $required = Join-Path $SourceDir $name
    if (-not [IO.File]::Exists($required)) { throw "Update source is incomplete: $required" }
}
. (Join-Path $PSScriptRoot 'watchdog-control-core.ps1')
. (Join-Path $PSScriptRoot 'watchdog-install-transaction.ps1')
. (Join-Path $PSScriptRoot 'stack-operation.ps1')

function Assert-UpdatePowerShellSyntax([string]$Path) {
    $tokens = $null; $errors = $null
    [void][Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
    if ($errors.Count) { throw "PowerShell syntax validation failed for $Path`: $($errors[0].Message)" }
}
function Test-UpdateContentEqual([string]$Left, [string]$Right) {
    if ((Get-WatchdogFileSha256 $Left) -eq (Get-WatchdogFileSha256 $Right)) { return $true }
    try {
        $leftText = [IO.File]::ReadAllText($Left, [Text.Encoding]::UTF8).Replace("`r`n", "`n")
        $rightText = [IO.File]::ReadAllText($Right, [Text.Encoding]::UTF8).Replace("`r`n", "`n")
        return $leftText -ceq $rightText
    } catch { return $false }
}
function Test-UpdateBackendBaseline([string]$Name, [string]$Target, [string]$Actual, $Record, $Config) {
    $hashes = $Record.backendFileHashes
    if ($null -ne $hashes -and $null -ne $hashes.PSObject.Properties[$Name]) {
        return $Actual -and $Actual -ieq [string]$hashes.$Name
    }
    if (-not $Actual) { return $Name -eq 'devspace-watchdog-legacy.ps1' }
    $root = [string]$Config.managementPackageRoot
    if (-not $root -or -not [IO.Path]::IsPathRooted($root)) { return $false }
    $manifest = Join-Path $root 'oneclick-payload.json'
    if (-not [IO.File]::Exists($manifest)) { return $false }
    $relative = "scripts/windows/$Name"
    $entries = @((Read-WatchdogJson $manifest).files | Where-Object { $_.path -ceq $relative })
    if ($entries.Count -ne 1 -or [string]$entries[0].sha256 -notmatch '^[0-9a-f]{64}$') { return $false }
    $expected = [string]$entries[0].sha256
    if ($Actual -ieq $expected) { return $true }
    $original = Join-Path $root $relative
    return [IO.File]::Exists($original) -and (Get-WatchdogFileSha256 $original) -ieq $expected -and (Test-UpdateContentEqual $Target $original)
}
function Copy-UpdateFile([string]$Source, [string]$Destination, [string]$ExpectedHash, [switch]$CreateNew, [string]$DestinationHash) {
    if (-not $CreateNew -and $DestinationHash -notmatch '^[0-9a-f]{64}$') { throw "Missing destination hash: $Destination" }
    $bytes = [IO.File]::ReadAllBytes($Source)
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        if ([BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-','') -ne $ExpectedHash) { throw "Staged file hash mismatch: $Source" }
        $mode = if ($CreateNew) { [IO.FileMode]::CreateNew } else { [IO.FileMode]::Open }
        $stream = $null
        $lastError = ''
        for ($attempt = 0; $attempt -lt 25; $attempt++) {
            try {
                $stream = [IO.File]::Open($Destination, $mode, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
                break
            } catch [IO.FileNotFoundException] {
                throw
            } catch [IO.IOException] {
                if ($CreateNew -and [IO.File]::Exists($Destination)) { throw }
                $lastError = $_.Exception.Message
            }
            catch [UnauthorizedAccessException] { $lastError = $_.Exception.Message }
            Start-Sleep -Milliseconds 200
        }
        if (-not $stream) { throw "Could not replace $Destination after retrying transient locks: $lastError" }
        try {
            # Retry only opening the file. Check and write through the same exclusive handle.
            if (-not $CreateNew) {
                $actual = [BitConverter]::ToString($sha.ComputeHash($stream)).Replace('-','')
                if ($actual -ne $DestinationHash) { throw "Destination changed before write: $Destination" }
                if ($actual -eq $ExpectedHash) { return }
                $stream.Position = 0
            }
            $stream.Write($bytes, 0, $bytes.Length)
            $stream.SetLength($bytes.Length)
            $stream.Flush($true)
        } finally { $stream.Dispose() }
        if ((Get-WatchdogFileSha256 $Destination) -ne $ExpectedHash) { throw "Installed file hash mismatch after copy: $Destination" }
    } finally { $sha.Dispose() }
}
function Assert-UpdateSupervisor($Spec, $Record, [string]$ExpectedXml) {
    $task = Get-ScheduledTask -TaskName $Spec.name -TaskPath '\' -ErrorAction Stop
    Assert-InstallSupervisorTask $task $Spec -AllowLegacyAction
    if ($TrayOnly -and -not (Test-InstallSupervisorTaskAction $task $Spec)) {
        throw 'Tray-only cannot migrate the supervisor launcher.'
    }
    if (($TrayOnly -or $Record.schemaVersion -eq 2) -and -not (Test-InstallSupervisorRecoveryPolicy $task)) {
        throw 'Required supervisor recovery policy is missing.'
    }
    if ([string]$task.State -notin @('Running','Ready')) { throw "Supervisor task is not in a usable state: $($task.State)" }
    if ($PSBoundParameters.ContainsKey('ExpectedXml') -and -not [object]::Equals((Get-InstallSupervisorTaskXml $Spec.name),$ExpectedXml)) {
        throw 'Supervisor task definition changed during backup.'
    }
}

function New-UpdateBackup([string]$InstallDir, [string]$SourceDir, [object[]]$Changes, [string]$MachineSlug,
    [string]$PlannedRecordHash, [string]$PlannedConfigHash, [string]$SupervisorName, [string]$SupervisorXml, $LoginSnapshot) {
    if ([string]::IsNullOrWhiteSpace($SupervisorXml)) { throw 'Cannot back up an empty supervisor task definition.' }
    $backupDir = New-InstallBackupDirectory $InstallDir 'runtime-update'
    $recordPath = Join-Path $InstallDir 'watchdog-tray-install.json'
    $backupFiles = @()
    foreach ($change in $Changes) {
        $target = Join-Path $InstallDir $change.name
        $backup = Join-Path $backupDir $change.name
        if ($change.targetExisted) {
            [IO.File]::Copy($target, $backup, $false)
            $hash = Get-WatchdogFileSha256 $backup
            if ($hash -ne $change.targetHash) { throw "Backup hash mismatch for $($change.name)" }
            $backupFiles += [pscustomobject]@{name=$change.name;path=$backup;sha256=$hash;existed=$true;sourceSha256=$change.sourceHash}
        } else {
            $backupFiles += [pscustomobject]@{name=$change.name;path='';sha256='';existed=$false;sourceSha256=$change.sourceHash}
        }
    }
    $recordBackup = Join-Path $backupDir 'watchdog-tray-install.json'
    [IO.File]::Copy($recordPath, $recordBackup, $false)
    $recordBackupHash = Get-WatchdogFileSha256 $recordBackup
    if ($recordBackupHash -ne $PlannedRecordHash) { throw 'Install record changed before backup.' }
    $taskBackup = Join-Path $backupDir 'previous-supervisor-task.xml'
    [IO.File]::WriteAllText($taskBackup, $SupervisorXml, [Text.Encoding]::Unicode)
    $taskHash = Get-WatchdogFileSha256 $taskBackup
    $manifestPath = Join-Path $backupDir 'runtime-update-manifest.json'
    $manifestHash = Write-WatchdogAtomicJson $manifestPath ([pscustomobject]@{
        schemaVersion=1; createdAt=[DateTimeOffset]::UtcNow.ToString('o'); machineSlug=$MachineSlug
        sourceDir=$SourceDir; installDir=$InstallDir; files=$backupFiles; installRecordSha256=$recordBackupHash
        supervisorTaskName=$SupervisorName; supervisorTaskXmlSha256=$taskHash
        preservedLogin=$LoginSnapshot
    }) -PassThruHash

    # Read the entire set back after publishing the manifest, before asking any role to stop.
    $expected = @{'runtime-update-manifest.json'=$manifestHash; 'previous-supervisor-task.xml'=$taskHash; 'watchdog-tray-install.json'=$PlannedRecordHash}
    foreach ($item in $backupFiles) { if ($item.existed) { $expected[$item.name] = $item.sha256 } }
    foreach ($name in $expected.Keys) {
        $path = Join-Path $backupDir $name
        if (-not (Test-InstallTransactionFile $path) -or (Get-WatchdogFileSha256 $path) -ne $expected[$name]) {
            throw "Backup verification failed: $name in $backupDir"
        }
    }
    if (-not [string]::Equals([IO.File]::ReadAllText($taskBackup), $SupervisorXml, [StringComparison]::Ordinal)) {
        throw 'Supervisor task backup differs from the exported definition.'
    }
    # A valid backup can already be stale. Abort before Stop, where a conflict would block rollback.
    foreach ($change in $Changes) {
        $source = Join-Path $SourceDir $change.name
        $target = Join-Path $InstallDir $change.name
        if (-not (Test-InstallTransactionFile $source) -or (Get-WatchdogFileSha256 $source) -ne $change.sourceHash) {
            throw "Update source changed during backup: $source"
        }
        if ((Test-InstallTransactionFile $target) -ne $change.targetExisted -or
            ($change.targetExisted -and (Get-WatchdogFileSha256 $target) -ne $change.targetHash)) {
            throw "Installed file changed during backup: $target"
        }
    }
    $settings = Join-Path $InstallDir 'devspace-watchdog.config.json'
    if (-not (Test-InstallTransactionFile $settings) -or (Get-WatchdogFileSha256 $settings) -ne $PlannedConfigHash) {
        throw "Configuration changed during backup: $settings"
    }
    return [pscustomobject]@{directory=$backupDir;files=$backupFiles;recordPath=$recordBackup;recordHash=$recordBackupHash}
}

function Test-UpdateServiceAcceptable([string]$Name, $Service) {
    if (-not $Service -or $Service.enabled -isnot [bool]) { return $false }
    if (-not $Service.enabled) { return $true }
    if ($Service.identityConflict -or $Service.healthy -isnot [bool]) { return $false }
    if ($Service.healthy) { return $true }
    if ($Name -eq 'hermes' -and $AllowHermesBusyTransport -and
        $true.Equals($Service.processFound) -and $true.Equals($Service.listenerFound) -and $true.Equals($Service.busyIndeterminate)) { return $true }
    return $false
}
function Assert-UpdateServiceHealth($Snapshot) {
    if (-not $Snapshot -or -not $Snapshot.services) { throw 'Watchdog health snapshot is unavailable.' }
    foreach ($name in @('devspace','hermes','router','ngrok')) {
        $service = Get-WatchdogProperty $Snapshot.services $name $null
        if (-not (Test-UpdateServiceAcceptable $name $service)) { throw "$name did not report an acceptable service state." }
    }
}
function Wait-UpdateServiceHealth([int]$ExpectedRouterPid = 0) {
    $deadline = [DateTimeOffset]::UtcNow.AddSeconds($StartupTimeoutSeconds)
    do {
        try {
            $snapshot = Get-WatchdogHealthSnapshot $configPath
            Assert-UpdateServiceHealth $snapshot
            if ($ExpectedRouterPid -and ($snapshot.services.router.pid -ne $ExpectedRouterPid -or
                $snapshot.services.router.connections.shutdownId -cnotmatch '^[a-f0-9]{32}$')) {
                throw 'Replacement Router did not take ownership of its listener.'
            }
            # Give an explicitly permitted busy Hermes transport time to become fully healthy.
            $hermes = Get-WatchdogProperty $snapshot.services 'hermes' $null
            if (-not $hermes.enabled -or $hermes.healthy -or [DateTimeOffset]::UtcNow -ge $deadline) { return }
        } catch {
            if ([DateTimeOffset]::UtcNow -ge $deadline) { throw }
        }
        Start-Sleep -Milliseconds 500
    } while ($true)
}
function Confirm-UpdatedServices([bool]$RouterChanged, [string]$BackupDirectory, $RouterPlan) {
    try {
        $expectedOwner = 0
        if ($RouterChanged) {
            if (-not $RouterPlan.identity -or $RouterPlan.configPath -cne $configPath) { throw 'Missing Router restart plan.' }
            $liveConfig = Read-WatchdogJson $configPath
            $restart = Restart-WatchdogManagedService 'router' $configPath $liveConfig -RouterPlan $RouterPlan
            if (-not $restart.success) { throw "Router restart failed: $($restart.error)" }
            $expectedOwner = [int]$restart.pid
            if ($expectedOwner -le 0) { throw 'Missing replacement Router identity.' }
        }
        Wait-UpdateServiceHealth -ExpectedRouterPid $expectedOwner
    } catch {
        throw "Runtime files were updated, but service verification failed: $($_.Exception.Message) Backup: $BackupDirectory"
    }
}
function Assert-UpdateRouterOwner($Owner) {
    $identity = Get-WatchdogTransportIdentity $Owner
    $inventory = @(Get-CimInstance Win32_Process -ErrorAction Stop)
    $layer = Get-WatchdogProcessLayer 'router' $config $inventory
    $process = @($inventory | Where-Object ProcessId -eq $Owner.pid)
    if (-not $Owner.enabled -or -not $identity -or $identity -cne (Get-WatchdogTransportIdentity $layer) -or
        $layer.identityConflict -or -not $layer.listenerFound -or $layer.managedPids.Count -ne 1 -or
        $process.Count -ne 1 -or $config.routerPath -ne (Join-Path $InstallDir 'mcp-router.cjs') -or
        -not (Test-WatchdogCommandToken $process[0].CommandLine $config.routerPath) -or
        -not (Test-WatchdogCommandToken $process[0].CommandLine $configPath)) {
        throw 'Retained Router process or listener cannot be verified.'
    }
}
function Assert-UpdateRetainedRouter($Owner) {
    Assert-UpdateRouterOwner $Owner
    $port = [int]$config.routerPort
    $probe = Invoke-WatchdogJsonProbe "http://127.0.0.1:$port/__router/status" {
        param($json)
        $json.ok -is [bool] -and $json.ok -and $json.machine -ceq $config.machineSlug -and
            $json.routes -is [System.Management.Automation.PSCustomObject]
    }
    $routes = @($config.mcpRoutes)
    if (-not $probe.semanticHealthy -or -not $routes.Count -or
        @($routes.name | Sort-Object -Unique).Count -ne $routes.Count -or
        @($probe.json.routes.PSObject.Properties).Count -ne $routes.Count) { throw 'Retained Router route list unavailable.' }
    foreach ($route in $routes) {
        $target = Get-WatchdogProperty $route 'targetHost' '127.0.0.1'
        $entry = $probe.json.routes.PSObject.Properties[$route.name]
        if (-not $route.prefix -or -not $entry -or $entry.Name -cne $route.name -or
            $entry.Value -cne "$($route.prefix)/* -> http://$($target):$($route.targetPort)/*") {
            throw 'Retained Router route differs from configuration.'
        }
    }
    Assert-UpdateRouterOwner $Owner
}
function Get-UpdateRouterRecovery($Config, $Plan) {
    if (-not $Plan.configHash -or (Get-WatchdogFileSha256 $Plan.configPath) -cne $Plan.configHash) {
        throw 'Router configuration changed. Review the backup before recovery.'
    }
    $directory = Get-WatchdogRouterControlDirectory $Config.stateDir
    $instance = $Plan.identity.Split('/')[-1]
    if (Get-ChildItem -LiteralPath $directory -Filter "stop-$instance-*.accepted" -Force -ErrorAction Stop) {
        throw 'Router shutdown was accepted but exit is unconfirmed. Inspect the original process before recovery.'
    }
    $inventory = @(Get-CimInstance Win32_Process -ErrorAction Stop)
    $layer = Get-WatchdogProcessLayer 'router' $Config $inventory
    if ($layer.identityConflict) { throw 'Unrecognized Router listener. Keep both versions for review.' }
    if (-not $layer.processFound) {
        $listeners = [Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners()
        if ($Config.routerPort -in $listeners.Port) { throw 'Router port still in use.' }
        return $true
    }
    # Restoring files while a different Router is running would mix versions.
    $identity = "$(Get-WatchdogTransportIdentity $layer)/$($Config.routerPort)/"
    if ($layer.managedPids.Count -ne 1 -or -not $layer.listenerFound -or
        -not $Plan.identity.StartsWith($identity, [StringComparison]::Ordinal)) {
        throw 'Different Router running. Keep both versions for review.'
    }
    return $false
}
function Get-UpdateStableHealth([int]$Attempts = 8, [int]$DelayMilliseconds = 750) {
    $consecutiveHealthy = 0
    $lastSnapshot = $null
    for ($attempt = 1; $attempt -le $Attempts; $attempt++) {
        try { $lastSnapshot = Get-WatchdogHealthSnapshot $configPath } catch { $lastSnapshot = $null }
        if ($lastSnapshot -and $lastSnapshot.services) {
            $identityConflict = @('devspace','hermes','router','ngrok' | Where-Object {
                $service = Get-WatchdogProperty $lastSnapshot.services $_ $null
                $service -and $service.enabled -and $service.identityConflict
            })
            if ($identityConflict.Count) { throw "Identity conflict detected for $($identityConflict -join ', '); refusing runtime payload update." }
            $unhealthy = @('devspace','hermes','router','ngrok' | Where-Object {
                $service = Get-WatchdogProperty $lastSnapshot.services $_ $null
                -not (Test-UpdateServiceAcceptable $_ $service)
            })
            if (-not $unhealthy.Count) {
                $consecutiveHealthy++
                if ($consecutiveHealthy -ge 2) { return $lastSnapshot }
            } else { $consecutiveHealthy = 0 }
        } else { $consecutiveHealthy = 0 }
        if ($attempt -lt $Attempts) { Start-Sleep -Milliseconds $DelayMilliseconds }
    }
    Assert-UpdateServiceHealth $lastSnapshot
    throw 'Watchdog services did not remain healthy for two consecutive preflight checks.'
}

# Read in the transaction's scope so backup and recovery use the locked snapshot.
$readUpdatePlan = {
if (-not [IO.File]::Exists($configPath) -or -not [IO.File]::Exists($recordPath)) { throw 'This updater requires an existing verified Watchdog Tray installation.' }
foreach ($name in $allFiles) {
    $source = Join-Path $SourceDir $name
    if (-not [IO.File]::Exists($source)) { throw "Update source is missing: $source" }
    if ([IO.Path]::GetExtension($source) -eq '.ps1') { Assert-UpdatePowerShellSyntax $source }
}
$plannedConfigHash = Get-WatchdogFileSha256 $configPath
$config = Read-WatchdogJson $configPath
if ([IO.Path]::GetFullPath([string]$config.stateDir) -ne $InstallDir) { throw 'Watchdog stateDir does not match InstallDir.' }
if ($ExpectedMachineSlug -and [string]$config.machineSlug -cne $ExpectedMachineSlug) { throw "Machine slug mismatch: expected $ExpectedMachineSlug, found $($config.machineSlug)." }
$plannedRecordHash = Get-WatchdogFileSha256 $recordPath
$record = Read-WatchdogJson $recordPath
if ([IO.Path]::GetFullPath([string]$record.installDir) -ne $InstallDir) { throw 'Tray install record belongs to another installation directory.' }
$supervisorSpec = Get-InstallSupervisorTaskSpec $InstallDir
$previousSupervisorTaskXml = Export-ScheduledTask -TaskName $supervisorSpec.name -TaskPath '\' -ErrorAction Stop
Assert-UpdateSupervisor $supervisorSpec $record
$supervisorChange = @{ expectedXml=$previousSupervisorTaskXml; changed=$false }

$installedMap = @{}
foreach ($item in @($record.installedFiles)) { $installedMap[[string]$item.name] = $item }
foreach ($name in $payloadFiles) {
    if (-not $installedMap.ContainsKey($name)) { throw "Tray install record does not track $name; use the full installer instead." }
    $target = Join-Path $InstallDir $name
    if (-not [IO.File]::Exists($target)) { throw "Installed payload is missing: $target" }
}
foreach ($name in $backendFiles) {
    $target = Join-Path $InstallDir $name
    if (-not [IO.File]::Exists($target) -and $name -ne 'devspace-watchdog-legacy.ps1') { throw "Installed backend file is missing: $name" }
}
$preflight = Get-UpdateStableHealth

$changes = @()
$backendHashes = @{}
$unchangedHashes = @{}
foreach ($name in $allFiles) {
    $source = Join-Path $SourceDir $name
    $target = Join-Path $InstallDir $name
    $sourceHash = Get-WatchdogFileSha256 $source
    $targetExists = [IO.File]::Exists($target)
    $targetHash = if ($targetExists) { Get-WatchdogFileSha256 $target } else { '' }
    if ($name -in $payloadFiles -and $targetHash -ne [string]$installedMap[$name].sha256) { throw "Installed payload changed since the install record: $name" }
    $recordedBackend = $name -in $backendFiles -and $null -ne $record.backendFileHashes -and
        $null -ne $record.backendFileHashes.PSObject.Properties[$name]
    if (($TrayOnly -and $recordedBackend) -or -not $targetExists -or -not (Test-UpdateContentEqual $source $target)) {
        if ($name -in $backendFiles -and -not (Test-UpdateBackendBaseline $name $target $targetHash $record $config)) {
            throw "Cannot verify installed backend against its previous version: $name. Preserve the current file and review its changes."
        }
        if ($TrayOnly -and $name -in $backendFiles) {
            if (-not $targetExists) { throw "Cannot retain missing backend: $name" }
            $unchangedHashes[$target] = $targetHash
            continue
        }
        if ($TrayOnly -and $name -eq 'run-devspace-watchdog-tray-hidden.vbs') { throw 'Tray-only cannot replace the login launcher.' }
        $changes += [pscustomobject]@{name=$name;sourceHash=$sourceHash;targetHash=$targetHash;targetExisted=$targetExists}
        if ($name -in $backendFiles) { $backendHashes[$name] = $sourceHash }
    } else {
        $unchangedHashes[$target] = $targetHash
        if ($name -in $backendFiles) { $backendHashes[$name] = $targetHash }
    }
}
function Assert-ReviewedTrayPlan([string]$Expected, [string]$MachineSlug, [string]$Directory, [object[]]$Changes) {
    $fields = @('TrayOnly/v1', $MachineSlug, $Directory)
    foreach ($change in $Changes) { $fields += @($change.name, $change.targetHash, $change.sourceHash) }
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes(($fields -join [char]0))
        $actualPlan = [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '')
    } finally { $sha.Dispose() }
    if ($actualPlan -ne $Expected) { throw 'Tray changes differ from the reviewed plan.' }
}
# Additional owner check only. The release checks above still run before any apply.
if ($ReviewedTrayPlanSHA256) {
    Assert-ReviewedTrayPlan $ReviewedTrayPlanSHA256 $config.machineSlug $InstallDir $changes
    Write-Host 'Tray changes match the reviewed plan. Release authorization is separate.'
}
Write-Host "Machine: $($config.machineSlug)"
Write-Host "InstallDir: $InstallDir"
if ($TrayOnly) {
    Assert-UpdateRetainedRouter $preflight.services.router
    Write-Host 'Tray only. Keep the Router, backend files and startup settings. Current Router identity and routes verified.'
}
Write-Host "Changed runtime files: $($changes.Count)"
foreach ($change in $changes) { Write-Host " - $($change.name)" }
$runPath = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$plannedLogin = $null
try { $plannedLogin = Get-InstallUpdateAutostart $record $InstallDir $runPath -SourceDir $SourceDir }
catch {
    if ($Apply -or $SignTrayPlan -or $verifyPlan) { throw }
    $applyRestriction = ("$applyRestriction Tray autostart could not be verified against the install record. Review recovery before updating.").Trim()
}
$loginSnapshot = $null
if ($null -ne $plannedLogin -and -not [object]::Equals($plannedLogin,$record.runValue)) {
    if ('run-devspace-watchdog-tray-hidden.vbs' -in @($changes.name)) { throw 'Cannot replace the preserved Tray launcher.' }
    $loginSnapshot = [pscustomobject]@{ name=$record.runName; kind='String'; current=$plannedLogin; recorded=$record.runValue; action='preserve' }
    Write-Host 'Historical Tray login entry and file match. Login startup was not tested. Preserve the entry for runtime updates only. Uninstall and legacy restore still require review.'
}
if ($SignTrayPlan -or $verifyPlan) {
    if (!$changes.Count) { throw 'No Tray changes to approve.' }
    if ($SignTrayPlan) {
        Write-Host "Source: $SourceDir"
        foreach ($change in $changes) { Write-Host "$($change.name) $($change.targetHash) -> $($change.sourceHash)" }
        if ($applyRestriction) { Write-Host "Signing will not clear this restriction. $applyRestriction" }
    }
    Write-Host "Account $([Security.Principal.WindowsIdentity]::GetCurrent().Name). Receipt $plannedRecordHash. Configuration $plannedConfigHash."
    Invoke-TrayPlanApproval $ReviewedTrayPlanSHA256 $plannedRecordHash $plannedConfigHash $TrayPlanSignature -CatalogHash $verifiedCatalogHash -ArchiveHash $ReviewedArchiveSHA256 -BuildCommit $verifiedBuildCommit
}
}

# Wait for the owner without holding the operation lease. Never apply the unlocked snapshot.
$confirmUpdate = $Apply -and ($approving -or $ApproveArchive)
if ($confirmUpdate) {
    . $readUpdatePlan
    if (!$changes.Count) { throw 'No Tray changes to approve.' }
    $approvedRecord = $plannedRecordHash
    $approvedConfig = $plannedConfigHash
    $approvedLogin = $plannedLogin
    $approvedTask = $previousSupervisorTaskXml
    $approvedRouter = Get-WatchdogTransportIdentity $preflight.services.router
    $computer = [Environment]::MachineName
    Write-Host "Tray only on $computer ($ExpectedMachineSlug) in $InstallDir"
    if ($approving) { Write-Host "Signed catalog $ApproveTrayCatalogSHA256" }
    if ($ApproveArchive) { Write-Host "ZIP SHA-256 $ReviewedArchiveSHA256" }
    Write-Host "Reviewed plan $ReviewedTrayPlanSHA256"
    Confirm-TrayOwnerAction "APPROVE $computer"
}
if ($Apply) {
    if ([IO.File]::Exists((Join-Path $InstallDir 'stack-management\node-runtime-update.lock'))) {
        throw 'An older Node runtime update is running or needs recovery; inspect its lock and backup before continuing.'
    }
    $lease = Enter-StackOperation $InstallDir
}
if ($confirmUpdate) {
    . $readUpdatePlan 6>$null
    if ($approvedRecord -cne $plannedRecordHash -or $approvedConfig -cne $plannedConfigHash -or
        ![object]::Equals($approvedLogin,$plannedLogin) -or $approvedTask -cne $previousSupervisorTaskXml -or
        $approvedRouter -cne (Get-WatchdogTransportIdentity $preflight.services.router)) {
        throw 'Tray installation changed during confirmation. Review the current installation again.'
    }
} else {
    . $readUpdatePlan
}
if ($SignTrayPlan) { return }
if (-not $changes.Count) {
    if ($TrayOnly) { Write-Host 'Tray files already match. Backend updates excluded.' }
    else { Write-Host 'Installed Watchdog runtime already matches this source.' }
    if ($applyRestriction) { Write-Host "Preview only. $applyRestriction" }
    return
}
if (-not $Apply) {
    if ('mcp-router.cjs' -in $changes.name -and $preflight.services.router.enabled -and
        $preflight.services.router.connections.shutdownId -cnotmatch '^[a-f0-9]{32}$') {
        $applyRestriction = ("$applyRestriction The running Router lacks confirmed graceful shutdown. Keep it running.").Trim()
    }
    if ($applyRestriction) { Write-Host "Preview only. $applyRestriction" }
    elseif ($TrayOnly) { Write-Host 'Preview only. Use -TrayOnly with -Apply for the same scope.' }
    else { Write-Host 'Preview only. Re-run with -Apply to update this verified installation.' }
    return
}
$routerChanged = ($changes.name -contains 'mcp-router.cjs') -and (Test-WatchdogServiceEnabled 'router' $config)
$routerPlan = $null
if ($routerChanged) {
    if ([IO.Path]::GetFullPath($config.routerPath) -ne (Join-Path $InstallDir 'mcp-router.cjs')) {
        throw 'Configured Router is outside this runtime. Update deferred.'
    }
    $routerPlan = [pscustomobject]@{
        configPath=$configPath; configHash=$plannedConfigHash
        identity=Get-WatchdogIdleRouterIdentity $config $configPath @(Get-CimInstance Win32_Process -ErrorAction Stop)
    }
    [void](Get-WatchdogRouterControlDirectory $config.stateDir)
}
if (-not $plannedConfigHash -or (Get-WatchdogFileSha256 $configPath) -cne $plannedConfigHash) { throw 'Configuration changed before backup.' }
$backupSet = New-UpdateBackup -InstallDir $InstallDir -SourceDir $SourceDir -Changes $changes -MachineSlug $config.machineSlug -PlannedConfigHash $plannedConfigHash `
    -PlannedRecordHash $plannedRecordHash -SupervisorName $supervisorSpec.name -SupervisorXml $previousSupervisorTaskXml -LoginSnapshot $loginSnapshot
$backupDir = $backupSet.directory
$backupFiles = $backupSet.files
$recordBackup = $backupSet.recordPath
$recordBackupHash = $backupSet.recordHash

# Fail outside the stop/rollback block. A rollback would itself stop the roles.
if ((Get-WatchdogFileSha256 $recordPath) -cne $plannedRecordHash) { throw 'Install record changed after backup.' }
function Assert-UpdatePreservedState {
    [void](Get-InstallUpdateAutostart $record $InstallDir $runPath -Expected $plannedLogin -SourceDir $SourceDir)
    foreach ($target in $unchangedHashes.Keys) {
        if (-not (Test-InstallTransactionFile $target) -or (Get-WatchdogFileSha256 $target) -ne $unchangedHashes[$target]) {
            throw "Installed file changed during backup: $target"
        }
    }
    Assert-UpdateSupervisor $supervisorSpec $record -ExpectedXml $previousSupervisorTaskXml
    if ($TrayOnly) {
        if ((Get-WatchdogFileSha256 $configPath) -cne $plannedConfigHash) { throw 'Tray-only configuration changed.' }
        Assert-UpdateRetainedRouter $preflight.services.router
    }
}
Assert-UpdatePreservedState

$rolesStopped = $false
try {
    $switchAttempted = $false
    $addedFiles = @{}
    $updatedRecordHash = $null
    $sourceBootstrap = Join-Path $SourceDir 'devspace-watchdog-bootstrap.ps1'
    & $sourceBootstrap -Mode Stop -ConfigPath $configPath -RuntimeDirectory $InstallDir
    Wait-InstallSupervisorTaskStopped $InstallDir
    & $sourceBootstrap -Mode CheckStopped -ConfigPath $configPath -RuntimeDirectory $InstallDir
    $rolesStopped = $true

    foreach ($change in $changes) {
        if ($change.targetExisted -and (Get-WatchdogFileSha256 (Join-Path $InstallDir $change.name)) -ne $change.targetHash) {
            throw "Installed file changed after backup: $($change.name)"
        }
        Copy-UpdateFile (Join-Path $SourceDir $change.name) (Join-Path $InstallDir $change.name) $change.sourceHash -CreateNew:(-not $change.targetExisted) -DestinationHash $change.targetHash
        if (-not $change.targetExisted) { $addedFiles[$change.name] = $change.sourceHash }
    }
    foreach ($change in $changes) {
        if ((Get-WatchdogFileSha256 (Join-Path $InstallDir $change.name)) -ne $change.sourceHash) {
            throw "Installed file changed before writing the install record: $($change.name)"
        }
        if ($change.name -in $payloadFiles) { $installedMap[$change.name].sha256 = $change.sourceHash }
    }
    if (-not $TrayOnly) { $record | Add-Member -NotePropertyName backendFileHashes -NotePropertyValue $backendHashes -Force }
    if ((Get-WatchdogFileSha256 $recordPath) -ne $recordBackupHash) { throw 'Install record changed after backup.' }
    $updatedRecordHash = Write-WatchdogAtomicJson $recordPath $record -PassThruHash
    if ((Get-WatchdogFileSha256 $recordPath) -ne $updatedRecordHash) { throw 'Install record changed immediately after writing.' }
    if ($TrayOnly) { Assert-UpdatePreservedState }
    else { [void](Convert-InstallSupervisorTaskAction $InstallDir $supervisorChange) }

    # Run may partially start a role before throwing; rollback must quiesce it again.
    $rolesStopped = $false
    & (Join-Path $InstallDir 'devspace-watchdog-bootstrap.ps1') -Mode Run -ConfigPath $configPath
    Start-InstallSupervisorTask $supervisorSpec
    if (-not (Wait-WatchdogRolesReady $InstallDir $configPath ([int](Get-WatchdogControlSettings $config).dashboardPort) $StartupTimeoutSeconds)) { throw 'Updated Host/Tray/Supervisor did not become ready in time.' }
    # Check the services while the previous Router is still available for rollback.
    Wait-UpdateServiceHealth
    if ($TrayOnly) { Assert-UpdatePreservedState }
    if ($routerChanged) {
        $switchAttempted = $true
        Confirm-UpdatedServices -RouterChanged $true -BackupDirectory $backupDir -RouterPlan $routerPlan
    }
} catch {
    if (-not $lease) { throw }
    $failure = $_.Exception.Message
    try {
        if ($switchAttempted) { [void](Get-UpdateRouterRecovery $config $routerPlan) }
        if (-not $rolesStopped) {
            & (Join-Path $SourceDir 'devspace-watchdog-bootstrap.ps1') -Mode Stop -ConfigPath $configPath -RuntimeDirectory $InstallDir
            Wait-InstallSupervisorTaskStopped $InstallDir
        }
        & (Join-Path $SourceDir 'devspace-watchdog-bootstrap.ps1') -Mode CheckStopped -ConfigPath $configPath -RuntimeDirectory $InstallDir
        if ((Get-WatchdogFileSha256 $recordBackup) -ne $recordBackupHash) { throw 'Install-record rollback backup hash mismatch.' }
        $currentRecordHash = Get-WatchdogFileSha256 $recordPath
        if ($currentRecordHash -notin @($recordBackupHash,$updatedRecordHash)) { throw 'Rollback found an unrecognized install record.' }
        $restoreHashes = @{}
        foreach ($item in $backupFiles) {
            if ($item.existed -and (Get-WatchdogFileSha256 $item.path) -ne $item.sha256) {
                throw "Rollback backup hash mismatch: $($item.name)"
            }
            $target = Join-Path $InstallDir $item.name
            if ($item.existed) {
                $restoreHashes[$item.name] = Get-WatchdogFileSha256 $target
                if ($restoreHashes[$item.name] -notin @($item.sha256,$item.sourceSha256)) {
                    throw "Rollback found an unrecognized installed file: $target"
                }
            }
            if (-not $item.existed -and [IO.File]::Exists($target) -and
                ((-not $addedFiles.ContainsKey($item.name)) -or (Get-WatchdogFileSha256 $target) -ne $addedFiles[$item.name])) {
                throw "Rollback found an unrecognized added file: $target"
            }
        }
        if ($supervisorChange.changed) {
            Restore-InstallSupervisorTaskXml $supervisorSpec.name $previousSupervisorTaskXml $supervisorChange
        }
        if ($switchAttempted) { [void](Get-UpdateRouterRecovery $config $routerPlan) }
        foreach ($item in $backupFiles) {
            $target = Join-Path $InstallDir $item.name
            if ([bool]$item.existed) {
                Copy-UpdateFile $item.path $target $item.sha256 -DestinationHash $restoreHashes[$item.name]
            } elseif ([IO.File]::Exists($target)) {
                if ((Get-WatchdogFileSha256 $target) -ne $addedFiles[$item.name]) { throw "Added file changed during rollback: $target" }
                [IO.File]::Delete($target)
            }
        }
        Copy-UpdateFile $recordBackup $recordPath $recordBackupHash -DestinationHash $currentRecordHash
        if ($TrayOnly) { Assert-UpdatePreservedState }
        $restoredOwner = 0
        if ($switchAttempted -and (Get-UpdateRouterRecovery $config $routerPlan)) {
            $recovered = Start-WatchdogManagedService 'router' $configPath $config
            $restoredOwner = [int]$recovered.pid
            if (-not $recovered.success -or $restoredOwner -le 0) { throw "Original Router could not start: $($recovered.error)" }
        }
        & (Join-Path $InstallDir 'devspace-watchdog-bootstrap.ps1') -Mode Run -ConfigPath $configPath
        Start-InstallSupervisorTask $supervisorSpec -Restored
        if (-not (Wait-WatchdogRolesReady $InstallDir $configPath ([int](Get-WatchdogControlSettings $config).dashboardPort) $StartupTimeoutSeconds)) {
            throw 'Restored Host, Tray, Supervisor or dashboard did not become ready.'
        }
        Wait-UpdateServiceHealth -ExpectedRouterPid $restoredOwner
        if ($TrayOnly) { Assert-UpdatePreservedState }
    } catch { throw "Runtime update failed: $failure. Rollback also needs attention: $($_.Exception.Message). Backup: $backupDir" }
    throw "Runtime update failed and payload was restored: $failure. Backup: $backupDir"
}

if ($TrayOnly) { Write-Host "Tray-only update complete. Backend files retained. Login startup was not tested. Backup: $backupDir" -ForegroundColor Green }
else { Write-Host "Watchdog runtime update complete. Login startup was not tested. Backup: $backupDir" -ForegroundColor Green }
} finally {
    try { if ($lease) { Exit-StackOperation $lease } }
    finally { foreach ($handle in $releaseHandles) { $handle.Dispose() } }
}
