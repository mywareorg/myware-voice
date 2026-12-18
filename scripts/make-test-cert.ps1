#Requires -Version 5.1
<#
.SYNOPSIS
  Create and trust a self-signed test certificate for local MSIX installs.

.DESCRIPTION
  Add-AppxPackage accepts a sideloaded package only from a signer the machine
  trusts, and refuses a package whose manifest publisher does not match the
  signing certificate's subject exactly (0x8007000b). So the subject is READ
  from packaging\identity.json -- the one source make-msix.ps1 also renders the
  manifest from -- rather than typed here, and the certificate is asserted
  against it before anything is trusted.

  Writes dist\myware-voice-test.pfx, the path and password package-msix.ps1
  signs with by default, and trusts the certificate from the LocalMachine Root
  and TrustedPeople stores. That needs an elevated PowerShell; the sideload
  trust check reads the LocalMachine stores.

  Developer tooling only. package-msix.ps1 deliberately has no test-cert
  fallback of its own (decision 0002): an unsigned package is the honest
  merge-request smoke, and a tag must be Azure-signed. remove-test-cert.ps1
  takes this trust back out again.

.PARAMETER Password
  Password for the .pfx. Must match package-msix.ps1's -Password.

.PARAMETER Force
  Replace an existing test certificate. The old one is removed first, by
  thumbprint, through remove-test-cert.ps1.

.EXAMPLE
  .\scripts\make-test-cert.ps1

.EXAMPLE
  .\scripts\make-test-cert.ps1 -Force
#>
[CmdletBinding()]
param(
    [string]$Password = "myware-voice-test",
    [switch]$Force
)

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

. (Join-Path $PSScriptRoot "windows-sdk.ps1")
$root = Split-Path -Parent $PSScriptRoot
$pfx = Join-Path $root "dist\myware-voice-test.pfx"
$cer = Join-Path $root "dist\myware-voice-test.cer"

function Test-Administrator {
    $principal = New-Object Security.Principal.WindowsPrincipal(
        [Security.Principal.WindowsIdentity]::GetCurrent())
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

$identity = Get-Content -LiteralPath (Join-Path $root "packaging\identity.json") -Raw | ConvertFrom-Json
$subject = [string]$identity.publisher
if (-not $subject) { throw "packaging\identity.json has no publisher" }

if (-not (Test-Administrator)) {
    throw "the LocalMachine trust stores need an elevated PowerShell; rerun as administrator"
}

$secure = ConvertTo-SecureString -String $Password -AsPlainText -Force

if ((Test-Path -LiteralPath $pfx) -and $Force) {
    Write-Step "removing the existing test certificate"
    & (Join-Path $PSScriptRoot "remove-test-cert.ps1") -Password $Password
}

if (Test-Path -LiteralPath $pfx) {
    Write-Step "a test certificate already exists at $pfx"
    $certificate = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new($pfx, $secure)
} else {
    Write-Step "creating a self-signed code-signing certificate"
    $certificate = New-SelfSignedCertificate -Type CodeSigningCert -Subject $subject `
        -CertStoreLocation Cert:\CurrentUser\My -NotAfter (Get-Date).AddYears(2)
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $pfx) | Out-Null
    Export-PfxCertificate -Cert $certificate -FilePath $pfx -Password $secure | Out-Null
}

if ($certificate.Subject -ne $subject) {
    throw ("the certificate subject does not match packaging\identity.json exactly, and Add-AppxPackage would refuse the install (0x8007000b)`n  certificate: {0}`n  publisher:   {1}" -f $certificate.Subject, $subject)
}

Export-Certificate -Cert $certificate -FilePath $cer | Out-Null
foreach ($store in @("Cert:\LocalMachine\Root", "Cert:\LocalMachine\TrustedPeople")) {
    Import-Certificate -FilePath $cer -CertStoreLocation $store | Out-Null
    Write-Step "trusted in $store"
}

Write-Host ""
Write-Host ("  subject    " + $certificate.Subject) -ForegroundColor Green
Write-Host ("  thumbprint " + $certificate.Thumbprint) -ForegroundColor Green
Write-Host ("  pfx        " + $pfx) -ForegroundColor Green
Write-Host ""
Write-Host "Next: .\scripts\package-msix.ps1 -Install   (signs with this .pfx by default)"
Write-Host "Then: .\scripts\remove-test-cert.ps1        (takes the trust back out)"
