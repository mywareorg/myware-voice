#Requires -Version 5.1
<#
.SYNOPSIS
  One command: build, self-sign and pack myware-voice as an MSIX.

.DESCRIPTION
  The whole pipeline, in the order the pieces depend on each other:

    1. build-windows.ps1 stages the executables, the sherpa runtime and the VC
       runtime into dist\myware-voice-<version>-win-x64
    2. make-test-cert.ps1 creates (or reuses) a self-signed code-signing
       certificate whose subject matches packaging\identity.json
    3. make-msix.ps1 lays out the package, indexes the assets, packs it, verifies
       the contents and signs it with that certificate

  The result installs with `Add-AppxPackage` on this machine, because the
  certificate is trusted for this user. It will not install anywhere else unless
  that machine trusts the same certificate: a sideloaded package is a
  self-signed one, not a Store one.

  When the six Azure Trusted Signing variables listed in sign-azure.ps1 are in
  the environment (the CI runner has them; a workstation usually does not),
  step 3 packs unsigned and sign-azure.ps1 signs instead, and no self-signed
  certificate is created. Anything short of all six falls back to what is
  described above.

.PARAMETER Install
  Install the package and start the app when packing finishes.

.PARAMETER SkipBuild
  Reuse the existing dist folder instead of rebuilding.

.EXAMPLE
  .\scripts\package-msix.ps1

.EXAMPLE
  .\scripts\package-msix.ps1 -Install -SkipBuild

.EXAMPLE
  .\scripts\package-msix.ps1 -NoCertificate   # unsigned, for inspecting contents
#>
[CmdletBinding()]
param(
    [switch]$Install,
    [switch]$SkipBuild,
    [switch]$NoCertificate,
    [string]$Password = "myware-voice-test",
    [string]$PfxPath = "dist\myware-voice-test.pfx"
)

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

. (Join-Path $PSScriptRoot "windows-sdk.ps1")
$root = Split-Path -Parent $PSScriptRoot
function Resolve-FromRoot { param([string]$Path) if ([System.IO.Path]::IsPathRooted($Path)) { $Path } else { Join-Path $root $Path } }
$PfxPath = Resolve-FromRoot $PfxPath
$OutDir = Join-Path $root "dist"

$manifest = Get-Content -Path (Join-Path $root "Cargo.toml") -Raw
if ($manifest -notmatch '(?m)^version = "([^"]+)"') {
    throw "Could not read the version from Cargo.toml"
}
$version = $Matches[1]
$stage = Join-Path $OutDir "myware-voice-$version-win-x64"
$name = "myware-voice-$version-win-x64"

if (-not $SkipBuild) {
    Write-Step "building the Windows stage"
    # A PowerShell script reports failure by throwing; `exit` inside it ends this
    # process with its code. $LASTEXITCODE only speaks for native commands.
    & (Join-Path $PSScriptRoot "build-windows.ps1")
}
if (-not (Test-Path -LiteralPath $stage)) {
    throw "No stage at $stage. Run without -SkipBuild, or build it first."
}

$msix = Join-Path $OutDir "voice-windows-x64.msix"

# Azure Trusted Signing (Artifact Signing) is opt-in through CI variables: a
# runner either has a service principal and a signing account or it does not, and
# the same script has to serve both. All six must be present, because a partial
# set would sign with whatever identity the machine happened to have. A missing
# variable is not an error: the self-signed path below is today's behaviour and
# stays that way, with one line saying so.
$azureVars = @(
    "AZURE_TENANT_ID", "AZURE_CLIENT_ID", "AZURE_CLIENT_SECRET",
    "AZURE_CODESIGN_ENDPOINT", "AZURE_CODESIGN_ACCOUNT", "AZURE_CODESIGN_PROFILE"
)
$azureMissing = @($azureVars | Where-Object {
        [string]::IsNullOrEmpty([Environment]::GetEnvironmentVariable($_, "Process"))
    })
$azureSigning = (-not $NoCertificate) -and $azureMissing.Count -eq 0

if ($NoCertificate) {
    Write-Step "packing without a certificate"
    & (Join-Path $PSScriptRoot "make-msix.ps1") -Stage $stage -Name $name -Version $version -OutDir $OutDir -NoCertificate
} elseif ($azureSigning) {
    Write-Step "packing unsigned, for Azure Trusted Signing"
    # Pack first, sign after: make-msix.ps1's signer only knows local .pfx files,
    # and leaving that script untouched is what keeps the fallback path unchanged.
    & (Join-Path $PSScriptRoot "make-msix.ps1") -Stage $stage -Name $name -Version $version -OutDir $OutDir -NoCertificate
    & (Join-Path $PSScriptRoot "sign-azure.ps1") -Files $msix -Description "myware-voice $version"
    # make-msix.ps1 hashed the package before a signature existed, so its sidecar
    # describes bytes nobody will ship. Left alone, every consumer of that hash
    # gets a mismatch.
    $hash = (Get-FileHash -LiteralPath $msix -Algorithm SHA256).Hash.ToLowerInvariant()
    "$hash  $(Split-Path $msix -Leaf)" | Set-Content -Path "$msix.sha256" -Encoding ASCII
} else {
    Write-Host "Azure Trusted Signing not configured: the artefact carries the self-signed signature." -ForegroundColor Yellow

    if (-not (Test-Path -LiteralPath $PfxPath)) {
        Write-Step "creating the self-signed certificate"
        & (Join-Path $PSScriptRoot "make-test-cert.ps1") -PfxPath $PfxPath -Password $Password
    }

    Write-Step "packing and signing"
    & (Join-Path $PSScriptRoot "make-msix.ps1") -Stage $stage -Name $name -Version $version -OutDir $OutDir `
        -PfxPath $PfxPath -Password $Password
}

if ($Install) {
    Write-Step "installing $msix"
    Add-AppxPackage -Path $msix
    Write-Host "Installed. Start it from the Start menu, then run:" -ForegroundColor Green
    Write-Host "  myware-voice model download"
}

Write-Host ""
Write-Host ("  Package: " + $msix) -ForegroundColor Green
Write-Host ("  Install: Add-AppxPackage -Path `"" + $msix + "`"")
