# One command instead of three, and it works from either install shape.
#
# The three things worth knowing when dictation misbehaves are: is the daemon
# alive, what does the CLI think, and what did the daemon write down. They used
# to be collected by hand every time, with the paths changing depending on
# whether the app arrived as an MSIX or as the portable zip -- a package under
# WindowsApps is ACL-locked against direct execution, so a naive
# & "...\myware-voice.exe" status returns Access denied and teaches nobody
# anything.
#
#   .\scripts\diagnose.ps1
#
# Pure ASCII throughout: Windows PowerShell 5.1 reads a no-BOM UTF-8 script as
# ANSI and a typographic dash or quote mojibakes into a smart quote that closes
# the string. Check with: grep -lP '[^\x00-\x7F]' scripts/*.ps1
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Continue'

function Write-Section([string]$title) {
    Write-Host ''
    Write-Host ("== " + $title) -ForegroundColor Cyan
}

# --- 1. is the daemon even running? -----------------------------------------
# This one fact explains most dead chords and missing tray icons: both belong
# to the daemon, and the MSIX startup task only fires at logon, so an install
# made mid-session leaves nothing running.
Write-Section 'daemon process'
$proc = Get-Process -Name 'myware-voice-daemon' -ErrorAction SilentlyContinue
if ($proc) {
    Write-Host ("  running  pid " + $proc.Id + "  started " + $proc.StartTime)
} else {
    Write-Host '  NOT RUNNING'
    Write-Host '  A dead chord and a missing tray icon both follow from this:'
    Write-Host '  the daemon owns the notification-area icon and calls RegisterHotKey.'
    Write-Host '  Fix: launch the app tile (it starts the daemon), or log off and on'
    Write-Host '  so the MSIX windows.startupTask fires.'
}

# --- 2. where are the executables? -------------------------------------------
# Three plausible locations. The MSIX one cannot be executed directly, which is
# why step 3 goes through Invoke-CommandInDesktopPackage rather than &.
Write-Section 'install'
$installDir = $null
$fromPackage = $false
$pkg = Get-AppxPackage -Name '*myware*' -ErrorAction SilentlyContinue | Select-Object -First 1
if ($pkg) {
    $installDir = $pkg.InstallLocation
    $fromPackage = $true
    Write-Host ("  MSIX      " + $pkg.Name + "  " + $pkg.Version)
    Write-Host ("  location  " + $installDir)
} else {
    $here = Split-Path -Parent $PSScriptRoot
    if (Test-Path (Join-Path $here 'myware-voice.exe')) {
        $installDir = $here
        Write-Host ("  portable  " + $here)
    }
}
if (-not $installDir) {
    Write-Host '  no MyWare Voice install found (no Appx package, no exe beside this script)'
}

# --- 3. what does the CLI think? --------------------------------------------
Write-Section 'myware-voice status'
if (-not $installDir) {
    Write-Host '  skipped: no install located'
} elseif ($fromPackage) {
    # WindowsApps refuses direct execution. The supported route is to run the
    # command inside the package context; if that module is missing we say so
    # rather than printing an Access denied nobody can act on.
    if (Get-Command Invoke-CommandInDesktopPackage -ErrorAction SilentlyContinue) {
        $apps = (Get-AppxPackageManifest $pkg).Package.Applications.Application
        $appId = ($apps | Where-Object { $_.Executable -like '*settings*' } | Select-Object -First 1).Id
        foreach ($arg in @('status', 'doctor')) {
            Write-Host ("  $ " + "myware-voice " + $arg)
            Invoke-CommandInDesktopPackage -PackageFamilyName $pkg.PackageFamilyName `
                -AppId $appId -Command 'myware-voice.exe' -Args $arg
        }
    } else {
        Write-Host '  Invoke-CommandInDesktopPackage is not available, so the CLI cannot be'
        Write-Host '  reached from here. A package under WindowsApps is ACL-locked against'
        Write-Host '  direct execution. Either run these from a terminal in the portable zip,'
        Write-Host '  or fix the missing ExecutionAlias in AppxManifest.xml.template.'
    }
} else {
    & (Join-Path $installDir 'myware-voice.exe') status
    & (Join-Path $installDir 'myware-voice.exe') doctor
}

# --- 4. what did the daemon write down? --------------------------------------
# The only record of a startup failure in a release build, which has no console.
Write-Section 'daemon log (tail 40)'
$logs = @(
    (Join-Path $env:LOCALAPPDATA 'myware-voice\log'),
    (Join-Path $env:LOCALAPPDATA 'Packages\' + $(if ($pkg) { $pkg.PackageFamilyName } else { '' }) + '\LocalCache\Local\myware-voice\log')
) | Where-Object { $_ -and (Test-Path $_) }

if (-not $logs) {
    Write-Host '  no log at %LOCALAPPDATA%\myware-voice\log'
    Write-Host '  (an empty log usually means the daemon never started)'
} else {
    foreach ($path in $logs) {
        Write-Host ("  " + $path)
        Get-Content $path -Tail 40 | ForEach-Object { Write-Host ("    " + $_) }
    }
}

Write-Host ''
Write-Host 'Paste the whole block back. Every line above is evidence, not advice.'
