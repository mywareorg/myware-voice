#Requires -Version 5.1
<#
.SYNOPSIS
  Remove the local MSIX test certificate and the trust given to it.

.DESCRIPTION
  The counterpart of make-test-cert.ps1. Removal is matched by THUMBPRINT only,
  taken from the dist\myware-voice-test.pfx (or .cer) that script wrote: the
  test certificate shares its subject with the real signing identity, so a
  subject-matched delete could take a production certificate out of the stores
  one day. When neither file is left, nothing is touched -- the stores are
  never scanned by name.

  Needs an elevated PowerShell for the LocalMachine stores. An already
  installed MSIX keeps running after this; only installing one again needs the
  certificate back.

.PARAMETER Password
  Password for the .pfx. Must match make-test-cert.ps1's -Password.

.PARAMETER KeepFiles
  Remove the trust but keep dist\myware-voice-test.pfx and .cer.

.EXAMPLE
  .\scripts\remove-test-cert.ps1
#>
[CmdletBinding()]
param(
    [string]$Password = "myware-voice-test",
    [switch]$KeepFiles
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

if (-not (Test-Administrator)) {
    throw "the LocalMachine trust stores need an elevated PowerShell; rerun as administrator"
}

$thumbprint = $null
if (Test-Path -LiteralPath $pfx) {
    $secure = ConvertTo-SecureString -String $Password -AsPlainText -Force
    $certificate = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new($pfx, $secure)
    $thumbprint = $certificate.Thumbprint
} elseif (Test-Path -LiteralPath $cer) {
    $certificate = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new($cer)
    $thumbprint = $certificate.Thumbprint
}

if (-not $thumbprint) {
    Write-Warn "no dist\myware-voice-test.pfx or .cer to identify the test certificate by thumbprint"
    Write-Warn "nothing was removed; to find a leftover by hand compare the Subject against"
    Write-Warn "packaging\identity.json: Get-ChildItem Cert:\LocalMachine\TrustedPeople"
    return
}

foreach ($store in @("Cert:\LocalMachine\Root", "Cert:\LocalMachine\TrustedPeople", "Cert:\CurrentUser\My")) {
    Get-ChildItem -Path $store | Where-Object { $_.Thumbprint -eq $thumbprint } | ForEach-Object {
        Remove-Item -LiteralPath $_.PSPath
        Write-Step "removed $thumbprint from $store"
    }
}

if (-not $KeepFiles) {
    Remove-Item -LiteralPath $pfx -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $cer -ErrorAction SilentlyContinue
    Write-Step "deleted the .pfx and .cer under dist\"
}

Write-Host ""
Write-Host ("  thumbprint " + $thumbprint + " is no longer trusted") -ForegroundColor Green
