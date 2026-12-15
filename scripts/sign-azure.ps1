#Requires -Version 5.1
<#
.SYNOPSIS
  Sign files with Azure Trusted Signing (Artifact Signing) and verify them.

.DESCRIPTION
  Signing goes through REST signers, not through signtool's dlib. The
  signtool <-> Azure.CodeSigning.Dlib.dll bridge fails on the hosted Windows
  runner with a per-file "SignTool Error: Access is denied.", while the same
  identity, account and profile are accepted over the service's own REST
  :sign operation (0003: "probe rest sign: HTTP 202 accepted" measured against
  three separate bridge failures). PE files go through SafeSign, MSIX/AppX
  through psign-tool portable (SafeSign's MSIX parser rejects makeappx's
  package layout -- 0003, Run 6). Both submit the digest to the data-plane
  CertificateProfileOperations_Sign API and embed the returned PKCS#7.
  signtool then checks every result with verify /pa -- Microsoft's own
  verifier as the independent second opinion -- and the MSIX install later
  compares the publisher against packaging/identity.json.

  Signing is idempotent: if signtool verify /pa already passes on every file
  (for example a retried CI signing job against artefacts that were signed
  before an unrelated step failed), it logs that and returns without touching
  the files. That check needs signtool but not the service, so a retry still
  works on a machine without signing configuration.

  Authentication is the standard AZURE_* service-principal chain. The script
  mints a short-lived token for the https://codesigning.azure.net audience and
  hands that to SafeSign, so the client secret never appears on a command
  line. All six AZURE_* variables are required -- all or none: a
  half-configured account would sign with whatever identity the runner
  happened to have, which is worse than refusing.

  Provisioning checklist, before this can succeed (summarised at the
  windows-sign job in .gitlab-ci.yml):
    1. An Azure subscription with Trusted Signing (Artifact Signing) enabled.
    2. A Code Signing Account, and a certificate profile inside it. The
       profile's organisation identity validation takes days to weeks, and
       nothing signs until it completes.
    3. An Entra app registration with a client secret, granted the "Artifact
       Signing Certificate Profile Signer" role on the account.
    4. These masked, Protected CI/CD variables: AZURE_TENANT_ID,
       AZURE_CLIENT_ID, AZURE_CLIENT_SECRET, AZURE_CODESIGN_ENDPOINT (the
       account's own region URI, for example
       https://weu.codesigning.azure.net), AZURE_CODESIGN_ACCOUNT,
       AZURE_CODESIGN_PROFILE.
    5. Nothing further: SafeSign's Native AOT binary needs no .NET runtime.

  Known gap (0003): both signers are third-party software inside the signing
  chain. SafeSign v1.4.0 is pinned and Authenticode-checked with
  signtool verify /pa before it runs; psign-tool v0.11.0 is pinned by the
  release's sha256. The residual gap is trusting those maintainers' code.

.PARAMETER Files
  Files to sign, then verify.

.PARAMETER Description
  The description recorded in the signature.

.EXAMPLE
  .\scripts\sign-azure.ps1 -Files dist\voice-windows-x64.msix -Description "myware-voice 0.2.0"
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string[]]$Files,
    [Parameter(Mandatory = $true)][string]$Description
)

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

. (Join-Path $PSScriptRoot "windows-sdk.ps1")

$resolved = @($Files | ForEach-Object {
        if (-not (Test-Path -LiteralPath $_ -PathType Leaf)) { throw "Nothing to sign at $_" }
        (Resolve-Path -LiteralPath $_).Path
    })

# Signing rewrites each target in place, so a read-only attribute or a
# Zone.Identifier (Mark of the Web) denies the write before the service is ever
# contacted -- the classic signtool "Access is denied.". Normalise the attributes
# and prove the file opens for write here, so that cause cannot hide behind
# opaque errors later. FileShare.Read keeps a concurrent scanner (an antivirus
# on-demand read) from becoming a false alarm.
foreach ($file in $resolved) {
    $attr = [int][System.IO.File]::GetAttributes($file)
    $clean = $attr -band (-bnot ([int][System.IO.FileAttributes]::ReadOnly -bor
                [int][System.IO.FileAttributes]::Hidden -bor
                [int][System.IO.FileAttributes]::System))
    if ($clean -ne $attr) {
        [System.IO.File]::SetAttributes($file, [System.IO.FileAttributes]$clean)
        Write-Warn "cleared attributes on $file"
    }
    Unblock-File -LiteralPath $file -ErrorAction SilentlyContinue
    try {
        $handle = [System.IO.File]::Open($file, [System.IO.FileMode]::Open,
            [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::Read)
        $handle.Close()
    } catch {
        throw "cannot open $file for write before signing ($($_.Exception.Message)); the signer would only fail on it later"
    }
}

$signtool = Resolve-SdkTool "signtool.exe"
if (-not $signtool) { throw "signtool.exe not found. Install the Windows 10/11 SDK." }

# Idempotence: a retried sign job must not re-sign what already verifies. This
# runs before any network call on purpose, so a stage signed by an earlier
# attempt can be re-packaged on a VM without signing configuration.
$unsigned = @()
foreach ($file in $resolved) {
    # An unsigned file is the expected case here (windows-build stages -NoSign),
    # and signtool answers it with "No signature found." on stderr and a non-zero
    # exit. Windows PowerShell 5.1 wraps redirected native stderr (`2>$null`) into
    # ErrorRecords, and with $ErrorActionPreference = 'Stop' the first one is
    # terminating: that aborted rc3's windows-sign job before the sign step ran.
    # Localize 'Continue' around the call so the exit code is the only signal this
    # loop reads.
    $eap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    & $signtool verify /pa $file 2>$null | Out-Null
    $ErrorActionPreference = $eap
    if ($LASTEXITCODE -ne 0) { $unsigned += $file }
}
if ($unsigned.Count -eq 0) {
    Write-Step "every target already verifies (/pa); skipping re-signing"
    return
}

# All six or none: a half-configured account would sign with whatever identity
# the runner happened to have, which is worse than refusing.
$required = @(
    "AZURE_TENANT_ID", "AZURE_CLIENT_ID", "AZURE_CLIENT_SECRET",
    "AZURE_CODESIGN_ENDPOINT", "AZURE_CODESIGN_ACCOUNT", "AZURE_CODESIGN_PROFILE"
)
$missing = @($required | Where-Object {
        [string]::IsNullOrEmpty([Environment]::GetEnvironmentVariable($_, "Process"))
    })
if ($missing.Count -gt 0) {
    throw "Azure Trusted Signing is not configured; missing: $($missing -join ', ')"
}
$endpoint = [Environment]::GetEnvironmentVariable("AZURE_CODESIGN_ENDPOINT", "Process")
$account = [Environment]::GetEnvironmentVariable("AZURE_CODESIGN_ACCOUNT", "Process")
$profile = [Environment]::GetEnvironmentVariable("AZURE_CODESIGN_PROFILE", "Process")

# These values ride in provider options and the REST route. Refuse anything
# outside the service's name grammar: a pasted trailing comma once broke a job
# id exactly this way.
$values = @{
    "AZURE_CODESIGN_ENDPOINT" = $endpoint
    "AZURE_CODESIGN_ACCOUNT"  = $account
    "AZURE_CODESIGN_PROFILE"  = $profile
}
foreach ($name in $values.Keys) {
    if ($values[$name] -notmatch '^[A-Za-z0-9._:/-]+$') {
        throw "$name has characters that cannot go into the signing request ($($values[$name]))"
    }
}

# --- sign-chain probes -------------------------------------------------------
#
# Cheap evidence for whatever fails next: the runner's crypto rights, the
# credential, and reachability of the two service hosts. None of them aborts
# the run except that the token is needed to sign at all.
Write-Step "sign-chain probes"

# Store and key-container rights: this runner refuses user-store key creation
# with NTE_PERM while the machine store is writable (0003). Worth having on
# record beside any future crypto failure.
foreach ($store in @('Cert:\CurrentUser\My', 'Cert:\LocalMachine\My')) {
    if (-not (Get-Command New-SelfSignedCertificate -ErrorAction SilentlyContinue)) {
        Write-Warn "probe store $store : New-SelfSignedCertificate unavailable; store rights unprobed"
        continue
    }
    try {
        $probeCert = New-SelfSignedCertificate -Subject 'CN=myware-voice sign-chain probe' `
            -CertStoreLocation $store -ErrorAction Stop
        Remove-Item -LiteralPath (Join-Path $store $probeCert.Thumbprint) -Force
        Write-Host "probe store $store : writable"
    } catch {
        Write-Warn "probe store $store : $($_.Exception.Message)"
    }
}

# Mint the codesigning token the signer consumes. A 200 here with a signer
# failure later means the identity is fine and the service is refusing the
# SIGN; a failure here means the AZURE_* identity variables are wrong or
# expired. The AAD resource is the GLOBAL host: per-region hosts are not AAD
# resources and answer AADSTS500011 (measured). Error text is reduced to its
# code: AAD descriptions echo values that CI masks anyway.
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
$tokenUri = "https://login.microsoftonline.com/$env:AZURE_TENANT_ID/oauth2/v2.0/token"
$tokenBody = @{
    grant_type    = 'client_credentials'
    client_id     = $env:AZURE_CLIENT_ID
    client_secret = $env:AZURE_CLIENT_SECRET
}
$endpointRoot = $endpoint -replace '/+$', ''
$signingToken = $null
foreach ($probe in @(
        @{ Name = 'identity'; Scope = 'https://management.azure.com/.default' },
        @{ Name = 'codesigning'; Scope = 'https://codesigning.azure.net/.default' })) {
    try {
        $response = Invoke-RestMethod -Method Post -Uri $tokenUri `
            -ContentType 'application/x-www-form-urlencoded' `
            -Body ($tokenBody + @{ scope = $probe.Scope }) -TimeoutSec 30
        Write-Host "probe token $($probe.Name): 200"
        if ($probe.Name -eq 'codesigning') { $signingToken = $response.access_token }
    } catch {
        $details = ''
        if ($_.ErrorDetails) { $details = "$($_.ErrorDetails.Message)" }
        $code = ''
        if ($details -match '"error"\s*:\s*"([^"]+)"') { $code = $Matches[1] }
        if ($details -match 'AADSTS(\d+)') { $code = "$code AADSTS$($Matches[1])" }
        $status = 'no response'
        if ($_.Exception -is [System.Net.WebException] -and $_.Exception.Response) {
            $status = [int]$_.Exception.Response.StatusCode
        }
        Write-Warn "probe token $($probe.Name): $status $code"
    }
}

# Endpoint and timestamp reachability. Both hosts 403 a bare unauthenticated
# GET (Azure Application Gateway front door; measured identically from a
# second network), so only a transport failure is a finding here.
$curl = Get-Command curl.exe -ErrorAction SilentlyContinue
if ($curl) {
    foreach ($probe in @(
            @{ Name = 'endpoint'; Url = "$endpointRoot/" },
            @{ Name = 'timestamp'; Url = 'http://timestamp.acs.microsoft.com' })) {
        $eap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        $code = & $curl.Source -s -o NUL --max-time 15 -w '%{http_code}' $probe.Url
        $ErrorActionPreference = $eap
        if ($LASTEXITCODE -eq 0) {
            Write-Host "probe net $($probe.Name): reachable (HTTP $code; 403 is the expected unauthenticated answer)"
        } else {
            Write-Warn "probe net $($probe.Name): curl exit $LASTEXITCODE (unreachable from this VM)"
        }
    }
} else {
    Write-Warn 'probe net: curl.exe not found; reachability unprobed'
}

# --- the signers ---------------------------------------------------------------
#
# Engine split: PE goes through SafeSign v1.4.0 (MIT,
# github.com/glennawatson/SafeSign), proven here (3/3 signed and
# signtool-verified); MSIX/AppX goes through psign-tool 0.11.0
# (github.com/Devolutions/psign) -- SafeSign 1.4.0's MSIX parser rejects
# makeappx's package layout ("Invalid ZIP local file header for
# 'AppxBlockMap.xml'", 0003 Run 6, unreported upstream) and psign's portable
# signer is built for exactly this case: flat MSIX over the same REST :sign
# with makeappx-parity zip handling. Both speak the data-plane
# CertificateProfileOperations_Sign API directly -- the signtool/dlib bridge
# they replace is recorded broken on this fleet in 0003.
#
# Pins and trust anchors: SafeSign's Native AOT release binary (archive
# 17,437,062 bytes) is Authenticode signed and signtool-verified before it
# runs; psign-tool is pinned by the sha256 in the release's checksums.txt.
# Known gap: third-party code in the signing chain either way.
$appxPattern = '\.(msix|appx|msixbundle|appxbundle)$'
$appxFiles = @($resolved | Where-Object { $_ -match $appxPattern })
$peFiles = @($resolved | Where-Object { $_ -notmatch $appxPattern })

if (-not $signingToken) {
    throw 'no codesigning token (see the probe token lines above); refusing to sign unauthenticated'
}

if ($peFiles.Count -gt 0) {
    $toolDir = Join-Path $env:TEMP 'safesign-1.4.0'
    $safeExe = Join-Path $toolDir 'safesign.exe'
    if (-not (Test-Path -LiteralPath $safeExe)) {
        $zip = Join-Path $env:TEMP 'safesign-1.4.0-win-x64.zip'
        Invoke-WebRequest -UseBasicParsing `
            -Uri 'https://github.com/glennawatson/SafeSign/releases/download/v1.4.0/safesign-1.4.0-win-x64.zip' `
            -OutFile $zip
        if ((Get-Item -LiteralPath $zip).Length -ne 17437062) {
            throw 'safesign-1.4.0-win-x64.zip is not the expected size (17437062 bytes); refusing to expand it'
        }
        Expand-Archive -LiteralPath $zip -DestinationPath $toolDir -Force
        Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
    }
    if (-not (Test-Path -LiteralPath $safeExe)) {
        $nested = @(Get-ChildItem -LiteralPath $toolDir -Recurse -Filter 'safesign*.exe' -ErrorAction SilentlyContinue |
            Select-Object -First 1 -ExpandProperty FullName)
        if ($nested.Count -gt 0) { $safeExe = $nested[0] }
    }
    if (-not (Test-Path -LiteralPath $safeExe)) {
        throw 'safesign.exe not found after expanding safesign-1.4.0-win-x64.zip from the SafeSign v1.4.0 release'
    }
    Write-Host "safesign: $safeExe (pinned 1.4.0)"
    $eap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    & $signtool verify /pa $safeExe 2>$null | Out-Null
    $ErrorActionPreference = $eap
    if ($LASTEXITCODE -ne 0) {
        throw 'the downloaded safesign.exe does not verify (/pa); refusing to run it'
    }

    # The client secret stays off the command line: the token probe above minted
    # a short-lived codesigning token and it rides as one provider option.
    Write-Step "signing PE files with Azure Trusted Signing via SafeSign REST ($profile)"
    $safeArgs = @('sign') + $peFiles + @(
        '--provider', 'azure-artifact-signing',
        '-o', "endpoint=$endpointRoot",
        '-o', "account-name=$account",
        '-o', "profile-name=$profile",
        '-o', "access-token=$signingToken",
        '--hash', 'SHA256',
        '--timestamp-url', 'http://timestamp.acs.microsoft.com',
        '--timestamp-hash', 'SHA256',
        '-d', $Description)
    & $safeExe @safeArgs | Out-Host
    if ($LASTEXITCODE -ne 0) {
        throw "safesign sign failed with $LASTEXITCODE. Its output above carries the :sign operation status; service-side causes are listed at learn.microsoft.com/azure/artifact-signing/faq"
    }
}

if ($appxFiles.Count -gt 0) {
    $toolDir = Join-Path $env:TEMP 'psign-tool-0.11.0'
    $psignExe = Join-Path $toolDir 'psign-tool.exe'
    if (-not (Test-Path -LiteralPath $psignExe)) {
        $zip = Join-Path $env:TEMP 'psign-tool-windows-x64.zip'
        Invoke-WebRequest -UseBasicParsing `
            -Uri 'https://github.com/Devolutions/psign/releases/download/v0.11.0/psign-tool-windows-x64.zip' `
            -OutFile $zip
        $hash = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($hash -ne 'bf124cd6db1103e069598931fbe6bd8bbb82ddad8839f04abe01aec079b24c3e') {
            throw "psign-tool-windows-x64.zip sha256 is $hash, expected bf124cd6db1103e069598931fbe6bd8bbb82ddad8839f04abe01aec079b24c3e; refusing to expand it"
        }
        Expand-Archive -LiteralPath $zip -DestinationPath $toolDir -Force
        Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
    }
    if (-not (Test-Path -LiteralPath $psignExe)) {
        $nested = @(Get-ChildItem -LiteralPath $toolDir -Recurse -Filter 'psign-tool*.exe' -ErrorAction SilentlyContinue |
            Select-Object -First 1 -ExpandProperty FullName)
        if ($nested.Count -gt 0) { $psignExe = $nested[0] }
    }
    if (-not (Test-Path -LiteralPath $psignExe)) {
        throw 'psign-tool.exe not found after expanding psign-tool-windows-x64.zip from the psign v0.11.0 release'
    }
    Write-Host "psign-tool: $psignExe (pinned 0.11.0, sha256-verified)"

    # psign's flag names come from Devolutions/psign src/cli.rs (clap derive):
    # --timestamp-digest is the RFC3161 digest (/td) and is REQUIRED alongside
    # --timestamp-url. The portable route REJECTS --d/--description for this
    # provider (reject_string_option in src/portable_sign.rs; the PE
    # signatures carry the description instead), so it is deliberately absent
    # here, and the correlation id is a first-class artifact-signing option --
    # what a support ticket needs to find the attempt in the service log.
    # Flag-name and flag-set lessons from 0003, Runs 7-8.
    $correlation = ''
    if ($env:CI_JOB_ID) { $correlation = "gitlab-$($env:CI_PIPELINE_ID)-$($env:CI_JOB_ID)" }
    Write-Step "signing MSIX with Azure Trusted Signing via psign-tool REST ($profile)"
    foreach ($file in $appxFiles) {
        $psignArgs = @('--mode', 'portable', 'sign',
            '--artifact-signing-endpoint', $endpointRoot,
            '--artifact-signing-account-name', $account,
            '--artifact-signing-profile-name', $profile,
            '--artifact-signing-access-token', $signingToken,
            '--timestamp-url', 'http://timestamp.acs.microsoft.com/',
            '--timestamp-digest', 'sha256',
            '--digest', 'sha256')
        if ($correlation) { $psignArgs += @('--artifact-signing-correlation-id', $correlation) }
        $psignArgs += $file
        & $psignExe @psignArgs | Out-Host
        if ($LASTEXITCODE -ne 0) {
            throw "psign-tool sign failed with $LASTEXITCODE on $file. Its output above carries the :sign operation status; service-side causes are listed at learn.microsoft.com/azure/artifact-signing/faq"
        }
    }
}

# /pa checks against machine policy, which is what Add-AppxPackage uses.
Write-Step "verifying the signature"
$verifyArgs = @("verify", "/pa", "/v") + $resolved
& $signtool @verifyArgs | Out-Host
if ($LASTEXITCODE -ne 0) { throw "signtool verify failed with $LASTEXITCODE" }
