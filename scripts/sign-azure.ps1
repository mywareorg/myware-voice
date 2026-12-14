#Requires -Version 5.1
<#
.SYNOPSIS
  Sign files with Azure Trusted Signing (Artifact Signing) through signtool's dlib.

.DESCRIPTION
  signtool does not talk to Azure itself: it loads a provider DLL (/dlib) that
  does. This script locates that DLL, writes the metadata file it consumes, and
  drives the documented sign + verify pair, so package-msix.ps1 has one call site
  whether the certificate is a local .pfx or a signing account.

  Signing is idempotent: if signtool verify /pa already passes on every file
  (for example a retried CI signing job against artefacts that were signed
  before an unrelated step failed), it logs that and returns without touching
  the files. That check needs signtool but not the dlib, so a retry still works
  on a machine without the Client Tools.

  The dlib walks the standard Azure credential chain, which reads
  AZURE_TENANT_ID, AZURE_CLIENT_ID and AZURE_CLIENT_SECRET from the environment;
  no interactive login is possible on a CI runner, so the service principal is
  the only workable identity. The three AZURE_CODESIGN_* variables name the
  region endpoint, the account and the certificate profile. None of the three is
  a secret, but each differs per region and per project, so they belong in CI
  variables rather than in this file.

  Provisioning checklist, before this can succeed (summarised again at the
  windows-msix job in .gitlab-ci.yml):
    1. An Azure subscription with Trusted Signing (Artifact Signing) enabled.
    2. A Code Signing Account, and a certificate profile inside it. The
       profile's organisation identity validation takes days to weeks, and
       nothing signs until it completes.
    3. An Entra app registration with a client secret, granted the "Artifact
       Signing Certificate Profile Signer" role on the account.
    4. These masked CI/CD variables (mark all six Protected, and protect main
       and the v* tag pattern -- protected variables inject only on protected
       refs, so only main and tags sign): AZURE_TENANT_ID, AZURE_CLIENT_ID,
       AZURE_CLIENT_SECRET, AZURE_CODESIGN_ENDPOINT (for example
       https://eus.codesigning.azure.net/), AZURE_CODESIGN_ACCOUNT,
       AZURE_CODESIGN_PROFILE. AZURE_CODESIGN_DLIB is optional.
    5. The Artifact Signing Client Tools on the runner. A CI job installs them
       per run with scripts/ci-windows-bootstrap.ps1 -Signing; on a workstation:
       winget install -e --id Microsoft.Azure.ArtifactSigningClientTools
       (or the MSI from
       https://learn.microsoft.com/azure/artifact-signing/how-to-signing-integrations),
       which lands Azure.CodeSigning.Dlib.dll under
       %LOCALAPPDATA%\Microsoft\MicrosoftArtifactSigningClientTools.

.PARAMETER Files
  Files to sign, then verify.

.PARAMETER Description
  The /d description recorded in the signature.

.PARAMETER DlibPath
  x64 Azure.CodeSigning.Dlib.dll. Defaults to AZURE_CODESIGN_DLIB when that is
  set, then to where the Client Tools MSI installs it. signtool and the dlib must
  both be x64 or the load fails.

.PARAMETER MetadataPath
  Where to write metadata.json. Defaults to the first file's directory.

.EXAMPLE
  .\scripts\sign-azure.ps1 -Files dist\voice-windows-x64.msix -Description "myware-voice 0.2.0"
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string[]]$Files,
    [Parameter(Mandatory = $true)][string]$Description,
    [string]$DlibPath,
    [string]$MetadataPath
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
# and prove the file opens for write here, so that cause cannot hide behind the
# dlib's opaque errors later. FileShare.Read keeps a concurrent scanner (an
# antivirus on-demand read) from becoming a false alarm.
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
        throw "cannot open $file for write before signing ($($_.Exception.Message)); signtool would only fail on it later"
    }
}

$signtool = Resolve-SdkTool "signtool.exe"
if (-not $signtool) { throw "signtool.exe not found. Install the Windows 10/11 SDK." }

# Idempotence: a retried sign job must not re-sign what already verifies. This
# runs before the dlib lookup on purpose, so a stage signed by an earlier
# attempt can be re-packaged on a VM without the Client Tools.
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

if (-not $DlibPath) {
    $DlibPath = [Environment]::GetEnvironmentVariable("AZURE_CODESIGN_DLIB", "Process")
}
if (-not $DlibPath) {
    # The Artifact Signing Client Tools install the dlib per user, under
    # LOCALAPPDATA; the older Trusted Signing package left one shared copy in
    # Public Documents. Probe both, so either install satisfies the runner.
    $dlibCandidates = @(
        (Join-Path $env:LOCALAPPDATA "Microsoft\MicrosoftArtifactSigningClientTools\Azure.CodeSigning.Dlib.dll"),
        "C:\Users\Public\Documents\MicrosoftTrustedSigningClientTools\Azure.CodeSigning.Dlib.dll"
    )
    $DlibPath = @($dlibCandidates | Where-Object { Test-Path -LiteralPath $_ }) |
        Select-Object -First 1
}
if (-not $DlibPath -or -not (Test-Path -LiteralPath $DlibPath)) {
    throw "Azure.CodeSigning.Dlib.dll not found at $DlibPath. Install it with: winget install -e --id Microsoft.Azure.ArtifactSigningClientTools (it lands under the installing user's LOCALAPPDATA), or set AZURE_CODESIGN_DLIB"
}

# --- sign-chain probes -------------------------------------------------------
#
# "SignTool Error: Access is denied." is opaque: signtool renders whatever
# HRESULT the dlib returns, and the same text stands for a denied write to the
# target (ruled out above), a certificate-store or key-container denial under a
# locked-down CI account (this runner already refused New-SelfSignedCertificate
# with NTE_PERM -- 0003), and a service-side 403, which Learn's FAQ maps to a
# wrong endpoint region, account or profile name, or a missing "Artifact
# Signing Certificate Profile Signer" role. Each probe below is one line of
# evidence separating those branches; none of them aborts the run.
Write-Step "sign-chain probes"

# The dlib must match signtool's architecture or the load dies before any
# network call. Both bitnesses exist in the Client Tools and Learn names a
# mismatch as a failure cause.
$arch = 'unreadable'
try {
    $stream = [System.IO.File]::OpenRead($DlibPath)
    try {
        $head = New-Object byte[] 64
        [void]$stream.Read($head, 0, 64)
        $stream.Position = [BitConverter]::ToInt32($head, 0x3C) + 4
        $machine = New-Object byte[] 2
        [void]$stream.Read($machine, 0, 2)
        switch ([BitConverter]::ToUInt16($machine, 0)) {
            0x8664 { $arch = 'x64' }
            0x14c { $arch = 'x86' }
            0xAA64 { $arch = 'arm64' }
            default { $arch = "unknown machine type" }
        }
    } finally {
        $stream.Close()
    }
} catch {
    $arch = "unreadable ($($_.Exception.Message))"
}
Write-Host "probe dlib: $arch at $DlibPath"

# Learn says the dlib needs .NET 8; the Microsoft.ArtifactSigning.Client NuGet
# page says .NET 10 (0003, known gap). Print what is actually installed.
if (Get-Command dotnet -ErrorAction SilentlyContinue) {
    $eap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $runtimes = & dotnet --list-runtimes 2>$null
    $ErrorActionPreference = $eap
    Write-Host "probe dotnet: $(@($runtimes | Where-Object { $_ -match 'Microsoft\.NETCore\.App' }) -join '; ')"
} else {
    Write-Warn 'probe dotnet: dotnet not found; .NET runtimes unprobed'
}

# Store and key-container rights: a sign path that touches the machine store
# dies with this same "Access is denied." on an account that cannot write it,
# and the error text separates that from the NTE_PERM key-container denial.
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

# The service principal credential itself. A 200 here with a signer failure
# later means the identity is fine and the service is refusing the SIGN (the
# 403 checklist); a failure here means the AZURE_* identity variables are wrong
# or expired. The error text is reduced to its code: AAD error descriptions
# echo values that CI masks anyway. The Artifact Signing AAD resource is the
# GLOBAL host: the per-region hosts are not AAD resources and answer
# AADSTS500011 (measured; psign, Hanselman and Q&A 5877886 all use
# https://codesigning.azure.net/.default).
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

# The service-side A/B test: submit one throwaway digest to the data-plane
# :sign LRO (CertificateProfileOperations_Sign, api-version
# 2023-06-15-preview) with the same identity, account and profile the dlib
# uses. A completed Succeeded operation means the SERVICE signs for this
# configuration and the failing layer is the signtool/dlib bridge; a 403 at
# digest submission is the documented service-side class
# (learn.microsoft.com/answers/questions/6042077) whose remedy is a Microsoft
# support ticket carrying the CorrelationId from the metadata file. Costs one
# signature of quota per run; never fatal.
if ($signingToken) {
    $probeDigest = [Convert]::ToBase64String(
        [System.Security.Cryptography.SHA256]::Create().ComputeHash(
            [System.Text.Encoding]::UTF8.GetBytes('myware-voice sign-chain probe')))
    $signUri = "$endpointRoot/codesigningaccounts/$account/certificateprofiles/${profile}:sign?api-version=2023-06-15-preview"
    $signHeaders = @{ Authorization = "Bearer $signingToken" }
    try {
        $accepted = Invoke-WebRequest -UseBasicParsing -Method Post -Uri $signUri `
            -Headers $signHeaders -ContentType 'application/json' `
            -Body ('{"signatureAlgorithm":"RS256","digest":"' + $probeDigest + '"}') -TimeoutSec 60
        $operation = $null
        foreach ($header in @('Azure-Async-Operation', 'Location')) {
            if ($accepted.Headers[$header]) {
                $operation = "$($accepted.Headers[$header])"
                break
            }
        }
        Write-Host "probe rest sign: HTTP $($accepted.StatusCode) accepted (operation: $operation)"
        if ($operation) {
            $final = 'still running after 30s'
            for ($attempt = 0; $attempt -lt 10; $attempt++) {
                Start-Sleep -Seconds 3
                try {
                    $poll = Invoke-WebRequest -UseBasicParsing -Method Get -Uri $operation `
                        -Headers $signHeaders -TimeoutSec 30
                    $state = $poll.Content | ConvertFrom-Json
                    if ($state.status -notin 'InProgress', 'Running', 'Accepted', 'Created') {
                        $final = "$($state.status)"
                        break
                    }
                } catch {
                    $final = "poll failed ($($_.Exception.Message))"
                    break
                }
            }
            Write-Host "probe rest sign: final status: $final"
            if ($final -eq 'Succeeded') {
                Write-Host 'probe rest sign: the SERVICE signs for this identity, account and profile -- the signtool/dlib bridge is the failing layer'
            }
        }
    } catch {
        $details = ''
        if ($_.ErrorDetails) { $details = "$($_.ErrorDetails.Message)" }
        $status = 'no response'
        if ($_.Exception -is [System.Net.WebException] -and $_.Exception.Response) {
            $status = [int]$_.Exception.Response.StatusCode
        }
        if ($details.Length -gt 300) { $details = $details.Substring(0, 300) }
        Write-Warn "probe rest sign: HTTP $status at digest submission $details"
    }
} else {
    Write-Warn 'probe rest sign: no codesigning token; the service-side A/B test was skipped'
}

# Endpoint and timestamp reachability. Both hosts 403 a bare unauthenticated
# GET (Azure Application Gateway front door; measured identically from a
# second network, so Learn's "curl http://timestamp.acs.microsoft.com -> 200"
# health check is stale). Only a transport failure is a finding here.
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

# The dlib reads /dmdf as a path, not through a shell that could quote it, and
# it reads the file as ASCII. Refuse a path that would fail there rather than
# let signtool report something less obvious. The values are checked against a
# conservative charset for the same reason: it keeps the JSON ASCII and free of
# escapes.
$values = @{
    "AZURE_CODESIGN_ENDPOINT" = $endpoint
    "AZURE_CODESIGN_ACCOUNT"  = $account
    "AZURE_CODESIGN_PROFILE"  = $profile
}
foreach ($name in $values.Keys) {
    if ($values[$name] -notmatch '^[A-Za-z0-9._:/-]+$') {
        throw "$name has characters that cannot go into the signing metadata ($($values[$name]))"
    }
}

if (-not $MetadataPath) {
    $MetadataPath = Join-Path (Split-Path -Parent $resolved[0]) "azure-signing-metadata.json"
}
$MetadataPath = [System.IO.Path]::GetFullPath($MetadataPath)
if ($MetadataPath -match '\s') {
    throw "The signing metadata path contains whitespace: $MetadataPath. Build under a path without spaces; the dlib cannot take a quoted /dmdf path."
}
# The dlib reads this as the JSON it is, but -f treats it as a composite format
# string, where a literal brace must be doubled: a single outer brace makes the
# format item invalid and throws "Error formatting a string: Input string was not
# in a correct format" before signtool is ever called. `{{`/`}}` produce the
# braces; {0}/{1}/{2}/{3} stay the items.
#
# ExcludeCredentials pins the credential chain to the environment service
# principal. On an Azure VM a failing EnvironmentCredential silently falls
# through DefaultAzureCredential to the machine's managed identity, which has
# no signing role and fails as a service 403; Learn's FAQ prescribes exactly
# this exclusion list for that chain. CorrelationId is Learn's supported opaque
# field: it is what a Microsoft support ticket needs to find these attempts in
# the service log, here the CI pipeline and job id (omitted on a local run).
$excludeCredentials = @(
    'ManagedIdentityCredential', 'WorkloadIdentityCredential', 'SharedTokenCacheCredential',
    'VisualStudioCredential', 'VisualStudioCodeCredential', 'AzureCliCredential',
    'AzurePowerShellCredential', 'AzureDeveloperCliCredential', 'InteractiveBrowserCredential'
)
$metadataExtra = ',"ExcludeCredentials":[' + `
        (($excludeCredentials | ForEach-Object { '"{0}"' -f $_ }) -join ',') + ']'
if ($env:CI_JOB_ID) {
    $correlation = "gitlab-$($env:CI_PIPELINE_ID)-$($env:CI_JOB_ID)"
    if ($correlation -notmatch '^[A-Za-z0-9._:/-]+$') {
        throw "the correlation id has characters that cannot go into the signing metadata ($correlation)"
    }
    $metadataExtra += (',"CorrelationId":"{0}"' -f $correlation)
}
$metadataTemplate = '{{"Endpoint":"{0}","CodeSigningAccountName":"{1}","CertificateProfileName":"{2}"{3}}}'
$metadata = $metadataTemplate -f $endpoint, $account, $profile, $metadataExtra
Set-Content -LiteralPath $MetadataPath -Value $metadata -Encoding ASCII -NoNewline

# The timestamp server is Microsoft's, not a third party: Trusted Signing
# signatures are only accepted alongside it. /fd SHA256 and /td SHA256 are the
# file and timestamp digests; Trusted Signing does not issue SHA-1 signatures.
Write-Step "signing with Azure Trusted Signing ($profile)"
$signArgs = @("sign", "/v", "/debug", "/fd", "SHA256",
    "/tr", "http://timestamp.acs.microsoft.com", "/td", "SHA256",
    "/dlib", $DlibPath, "/dmdf", $MetadataPath, "/d", $Description) + $resolved
# The dlib's dependent DLLs resolve through the standard search order --
# signtool's own directory, System32, the current directory, PATH -- never the
# dlib's own folder. Give the loader both hints (PATH and CWD): psign's
# porting notes ("deploy the FULL bin\<arch> folder ... the process loading the
# dlib must find those DLLs") and field reports of a misleading error from a
# missing companion DLL describe exactly this trap. Every path above is
# absolute, so moving the working directory is safe.
$dlibDir = Split-Path -Parent $DlibPath
$env:Path = "$dlibDir;$env:Path"
Push-Location $dlibDir
try {
    & $signtool @signArgs | Out-Host
} finally {
    Pop-Location
}
if ($LASTEXITCODE -ne 0) {
    # "Access is denied." from this command is opaque (the dlib returns one
    # HRESULT and signtool renders its text). With the probes above clean it is
    # a service 403: the endpoint must be the account's OWN region URI, the
    # account and profile names must match the portal, and the service
    # principal needs "Artifact Signing Certificate Profile Signer" on the
    # account resource. FAQ: learn.microsoft.com/azure/artifact-signing/faq
    throw "signtool sign failed with $LASTEXITCODE. Branch on the sign-chain probe lines above; azure-signing-metadata.json is kept on failure and its CorrelationId is what Microsoft support needs."
}

# /pa checks against machine policy, which is what Add-AppxPackage uses.
Write-Step "verifying the signature"
$verifyArgs = @("verify", "/pa", "/v") + $resolved
& $signtool @verifyArgs | Out-Host
if ($LASTEXITCODE -ne 0) { throw "signtool verify failed with $LASTEXITCODE" }

# Only cleared on success: on failure the file is the useful thing to inspect.
Remove-Item -LiteralPath $MetadataPath -Force -ErrorAction SilentlyContinue
