#Requires -Version 5.1
<#
.SYNOPSIS
  One command: build, self-sign and pack myware-voice as an MSIX.

.DESCRIPTION
  The whole pipeline, in the order the pieces depend on each other:

    1. build-windows.ps1 stages the executables, the sherpa runtime and the VC
       runtime into dist\myware-voice-<version>-win-x64 (or restores that stage
       from the windows-build CI artefacts, with -SkipBuild)
    2. make-msix.ps1 lays out the package, indexes the assets, packs it and
       verifies the contents
    3. when the six Azure Trusted Signing variables listed in sign-azure.ps1 are
       in the environment (a protected tag pipeline has them; a workstation
       usually does not), sign-azure.ps1 signs the packed package and the
       sidecar is rewritten. Otherwise the package stays unsigned, or is signed
       with a -PfxPath the caller already has.

  There is no self-signed-certificate fallback: creating a key container is
  denied under the hosted runner's service account (NTE_PERM), so an unsigned
  package is the honest merge-request smoke. It will not install with
  Add-AppxPackage, and the script says so loudly.

.PARAMETER Install
  Install the package and start the app when packing finishes.

.PARAMETER SkipBuild
  Reuse the existing dist folder instead of rebuilding.

.PARAMETER RequireSignature
  Fail instead of producing an unsigned package. A tag pipeline sets this by
  implication: a tag is the release.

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
    [switch]$RequireSignature,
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
# set would sign with whatever identity the machine happened to have.
$azureVars = @(
    "AZURE_TENANT_ID", "AZURE_CLIENT_ID", "AZURE_CLIENT_SECRET",
    "AZURE_CODESIGN_ENDPOINT", "AZURE_CODESIGN_ACCOUNT", "AZURE_CODESIGN_PROFILE"
)
$azureMissing = @($azureVars | Where-Object {
        [string]::IsNullOrEmpty([Environment]::GetEnvironmentVariable($_, "Process"))
    })
$azureSigning = (-not $NoCertificate) -and $azureMissing.Count -eq 0
# A tag is the release (docs/decisions/0002-windows-release.md): it may not ship
# an unsigned package. Merge requests and local runs may, as a packaging smoke.
$signatureRequired = $RequireSignature -or ((-not $NoCertificate) -and [bool]$env:CI_COMMIT_TAG)

if ($NoCertificate) {
    Write-Step "packing without a certificate"
    & (Join-Path $PSScriptRoot "make-msix.ps1") -Stage $stage -Name $name -Version $version -OutDir $OutDir -NoCertificate
} elseif ($azureSigning) {
    Write-Step "packing unsigned, for Azure Trusted Signing"
    # Pack first, sign after: make-msix.ps1's signer only knows local .pfx files.
    & (Join-Path $PSScriptRoot "make-msix.ps1") -Stage $stage -Name $name -Version $version -OutDir $OutDir -NoCertificate
    & (Join-Path $PSScriptRoot "sign-azure.ps1") -Files $msix -Description "myware-voice $version"
    # make-msix.ps1 hashed the package before a signature existed, so its sidecar
    # describes bytes nobody will ship. Left alone, every consumer of that hash
    # gets a mismatch.
    $hash = (Get-FileHash -LiteralPath $msix -Algorithm SHA256).Hash.ToLowerInvariant()
    "$hash  $(Split-Path $msix -Leaf)" | Set-Content -Path "$msix.sha256" -Encoding ASCII

    # A package that is not signed installs nowhere. sign-azure.ps1 can return
    # without having signed, so assert it here, on the release machine.
    $signed = Get-AuthenticodeSignature -FilePath $msix
    if (-not $signed.SignerCertificate) {
        throw "sign-azure.ps1 returned but $msix is not signed"
    }
} elseif (Test-Path -LiteralPath $PfxPath) {
    Write-Step "packing and signing with $PfxPath"
    & (Join-Path $PSScriptRoot "make-msix.ps1") -Stage $stage -Name $name -Version $version -OutDir $OutDir `
        -PfxPath $PfxPath -Password $Password
} else {
    if ($signatureRequired) {
        throw "signing is required but Azure Trusted Signing is not configured (missing: $($azureMissing -join ', ')) and no certificate exists at $PfxPath"
    }
    Write-Warn "UNSIGNED MSIX: no Azure Trusted Signing variables and no certificate at $PfxPath; this package is a packaging smoke and will not install"
    & (Join-Path $PSScriptRoot "make-msix.ps1") -Stage $stage -Name $name -Version $version -OutDir $OutDir -NoCertificate
}

if ($Install) {
    Write-Step "installing $msix"
    # The pack step must have produced this. Its own failures are loud, but a
    # caller that merges the error streams can carry on past one (2026-12-18),
    # and the Add-AppxPackage "path does not exist" that follows hides the real
    # error printed above it.
    if (-not (Test-Path -LiteralPath $msix)) {
        throw "no package at $msix; the pack step above did not produce one. Fix that error first."
    }
    # A fix rebuilt under the same version is the normal case here (a 0.2.x
    # re-tested before the release bump) and plain Add-AppxPackage refuses it.
    # ForceUpdateFromAnyVersion accepts a same-version redeploy;
    # ForceApplicationShutdown replaces a running daemon and settings window.
    Add-AppxPackage -Path $msix -ForceUpdateFromAnyVersion -ForceApplicationShutdown
    # Start the app through its identity (shell:AppsFolder), not the .exe under
    # WindowsApps: a direct start runs unpackaged and misses the packaged store.
    # The settings window starts the daemon, and the daemon downloads the model
    # itself (0003), so there is nothing here for the user to run by hand.
    $identity = Get-Content -Path (Join-Path $root "packaging\identity.json") -Raw | ConvertFrom-Json
    $package = Get-AppxPackage -Name $identity.packageName
    if ($package) {
        Start-Process "shell:AppsFolder\$($package.PackageFamilyName)!$($identity.applicationId)"
        Write-Host "Installed and started. The first run downloads the 640 MB model." -ForegroundColor Green
    } else {
        Write-Host "Installed. Start MyWare Voice from the Start menu;" -ForegroundColor Green
        Write-Host "the first run downloads the 640 MB model." -ForegroundColor Green
    }
    Write-Host "Diagnostics or manual retry: myware-voice doctor, myware-voice model download"
}

Write-Host ""
Write-Host ("  Package: " + $msix) -ForegroundColor Green
Write-Host ("  Install: Add-AppxPackage -Path `"" + $msix + "`"")
