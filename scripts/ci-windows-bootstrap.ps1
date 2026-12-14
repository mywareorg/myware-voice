#Requires -Version 5.1
<#
.SYNOPSIS
  Make the hosted Windows CI image able to build this repo, and log what it found.

.DESCRIPTION
  GitLab's hosted Windows runner (Beta) hands each job a fresh VM with an
  unpublished toolset — the fleet's preinstalled-software list 404s (see
  docs/decisions/0002-windows-release.md) — and the beta documentation's answer
  is that a job installs what it needs. So this script prints an inventory,
  installs Rust when cargo is absent, installs the VS Build Tools C++ workload
  when MSVC is absent, and fails with one clear sentence if the machine still
  cannot build. build-windows.ps1 keeps owning the build; this only makes the
  machine able to run it.

  None of this persists and none of it needs to: the VM is thrown away after the
  job, which is also why every run pays the install cost again.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

function Say([string]$what) { Write-Host "[bootstrap] $what" }

function ToolState([string]$name) {
    if (Get-Command $name -ErrorAction SilentlyContinue) { "found" } else { "missing" }
}

function Find-VisualStudio {
    $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
    if (-not (Test-Path -LiteralPath $vswhere)) { return $null }
    $path = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath |
        Select-Object -First 1
    if ([string]::IsNullOrWhiteSpace($path)) { return $null }
    return $path
}

Say "inventory: cargo=$(ToolState cargo) rustc=$(ToolState rustc) link=$(ToolState link.exe) signtool=$(ToolState signtool) makeappx=$(ToolState makeappx)"

if (-not (Get-Command cargo -ErrorAction SilentlyContinue)) {
    Say "installing Rust (rustup, stable, minimal profile)"
    $init = Join-Path $env:TEMP 'rustup-init.exe'
    Invoke-WebRequest -UseBasicParsing -Uri 'https://win.rustup.rs/x86_64' -OutFile $init
    & $init -y --profile minimal --default-toolchain stable | Out-Host
    if ($LASTEXITCODE -ne 0) { throw "rustup-init failed with exit code $LASTEXITCODE" }
}
$env:Path = "$env:USERPROFILE\.cargo\bin;$env:Path"
Say "cargo: $(cargo --version)"

if (-not (Find-VisualStudio)) {
    Say "MSVC not found; installing the VS Build Tools C++ workload (multi-GB, slow on 2 vCPU)"
    $boot = Join-Path $env:TEMP 'vs_buildtools.exe'
    Invoke-WebRequest -UseBasicParsing -Uri 'https://aka.ms/vs/17/release/vs_buildtools.exe' -OutFile $boot
    # 3010 is "success, reboot required" — the compiler works without the reboot.
    & $boot --quiet --wait --norestart --add Microsoft.VisualStudio.Workload.VCTools --includeRecommended | Out-Host
    if ($LASTEXITCODE -notin 0, 3010) { throw "VS Build Tools installer exited with $LASTEXITCODE" }
}

$vs = Find-VisualStudio
if (-not $vs) {
    throw "MSVC is still missing after the Build Tools install; this VM cannot build the Windows target. See docs/decisions/0002-windows-release.md."
}
Say "MSVC: $vs"
