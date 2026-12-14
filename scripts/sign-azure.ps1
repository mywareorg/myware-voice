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
       and the v* tag pattern — protected variables inject only on protected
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
# braces; {0}/{1}/{2} stay the items.
$metadataTemplate = '{{"Endpoint":"{0}","CodeSigningAccountName":"{1}","CertificateProfileName":"{2}"}}'
$metadata = $metadataTemplate -f $endpoint, $account, $profile
Set-Content -LiteralPath $MetadataPath -Value $metadata -Encoding ASCII -NoNewline

# The timestamp server is Microsoft's, not a third party: Trusted Signing
# signatures are only accepted alongside it. /fd SHA256 and /td SHA256 are the
# file and timestamp digests; Trusted Signing does not issue SHA-1 signatures.
Write-Step "signing with Azure Trusted Signing ($profile)"
$signArgs = @("sign", "/v", "/debug", "/fd", "SHA256",
    "/tr", "http://timestamp.acs.microsoft.com", "/td", "SHA256",
    "/dlib", $DlibPath, "/dmdf", $MetadataPath, "/d", $Description) + $resolved
& $signtool @signArgs | Out-Host
if ($LASTEXITCODE -ne 0) { throw "signtool sign failed with $LASTEXITCODE" }

# /pa checks against machine policy, which is what Add-AppxPackage uses.
Write-Step "verifying the signature"
$verifyArgs = @("verify", "/pa", "/v") + $resolved
& $signtool @verifyArgs | Out-Host
if ($LASTEXITCODE -ne 0) { throw "signtool verify failed with $LASTEXITCODE" }

# Only cleared on success: on failure the file is the useful thing to inspect.
Remove-Item -LiteralPath $MetadataPath -Force -ErrorAction SilentlyContinue
