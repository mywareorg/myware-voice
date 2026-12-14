#!/usr/bin/env pwsh
# Build myware-voice on Windows and stage a release folder.
#
# One command: finds the MSVC toolchain (entering the Visual Studio developer
# environment when link.exe is not already on PATH), fetches the native runtime if
# it is missing, runs the tests, builds both executables, and stages exactly the
# files a user needs into dist\myware-voice-<version>-win-x64.
#
# The zip is written under its publish name, `voice-windows-x64.zip`, with no
# version in it: every release replaces the same object on the download page. The
# version still appears inside the archive, in the folder a user extracts, and a
# `.sha256` sidecar in `sha256sum` format is written beside it.
#
# The speech model is NOT bundled by default - it is 640 MB and downloaded once by
# the user. Pass -WithModel to fetch it into the checkout for offline testing.
#
# The licence public key is compiled in from src\licence.rs, with
# MYWARE_VOICE_LICENCE_PUBKEY as an override. The build prints which one it baked
# and checks the exe carries it; only the public half exists here to print.
#
# CI splits the work this script does into two jobs: windows-build compiles and
# stages (`-NoSign -NoZip`), then windows-sign re-signs and packages the restored
# stage (`-StageOnly`). A retried sign job therefore never recompiles. On a tag a
# signature is required (CI_COMMIT_TAG is set); elsewhere it is opt-in through
# the six AZURE_* variables, exactly as before.
#
# Usage:
#   .\scripts\build-windows.ps1
#   .\scripts\build-windows.ps1 -SkipTests
#   .\scripts\build-windows.ps1 -Dev -NoZip
#   .\scripts\build-windows.ps1 -WithModel
#   .\scripts\build-windows.ps1 -NoSign -NoZip
#   .\scripts\build-windows.ps1 -StageOnly
#
# Output:
#   dist\voice-windows-x64.zip
#   dist\voice-windows-x64.zip.sha256
[CmdletBinding()]
param(
    [switch]$Dev,
    [switch]$SkipTests,
    [switch]$WithModel,
    [switch]$NoZip,
    [switch]$NoSign,
    [switch]$StageOnly,
    [switch]$RequireSigning
)

$ErrorActionPreference = 'Stop'

# The publish name, exactly. The store's publish script accepts only this name,
# so changing this line changes what the download page must link to; it is
# deliberately the only place the name is spelled. The version is not in it.
$package = 'voice-windows-x64'

# All six or none: a half-configured account would sign with whatever identity
# the runner happened to have, which is worse than refusing.
$azureRequired = @(
    'AZURE_TENANT_ID', 'AZURE_CLIENT_ID', 'AZURE_CLIENT_SECRET',
    'AZURE_CODESIGN_ENDPOINT', 'AZURE_CODESIGN_ACCOUNT', 'AZURE_CODESIGN_PROFILE'
)

# --- Visual Studio environment ------------------------------------------------
#
# Rust's MSVC target needs link.exe. It is only on PATH inside a Developer
# PowerShell, so a plain terminal fails with "linker `link.exe` not found" long
# after the build starts. This imports the environment instead of asking the user
# to know about Developer PowerShell.

function Find-VsInstallPath {
    $base = ${env:ProgramFiles(x86)}
    if (-not $base) { $base = 'C:\Program Files (x86)' }
    $vswhere = Join-Path $base 'Microsoft Visual Studio\Installer\vswhere.exe'
    if (-not (Test-Path -LiteralPath $vswhere)) { return $null }

    $path = & $vswhere -latest -products * `
        -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 `
        -property installationPath
    if (-not $path) { return $null }
    return $path.Trim()
}

function Enter-DevEnvironment {
    param([Parameter(Mandatory = $true)][string]$VsPath)

    $cmd = Join-Path $VsPath 'Common7\Tools\VsDevCmd.bat'
    if (-not (Test-Path -LiteralPath $cmd)) {
        throw "VsDevCmd.bat was not found under $VsPath"
    }
    Write-Host 'entering the Visual Studio developer environment'

    # cmd.exe is started through Start-Process because the command line needs a
    # path with spaces, a nested call and a captured environment, and hand-built
    # quoting for `cmd /c` silently loses its final quote. Both streams go to
    # files: in Windows PowerShell 5.1 a native command's stderr becomes an
    # ErrorRecord as soon as it joins the pipeline, and with
    # $ErrorActionPreference = 'Stop' that aborts the script even on success.
    $stdoutFile = [System.IO.Path]::GetTempFileName()
    $stderrFile = [System.IO.Path]::GetTempFileName()
    $inner = '""{0}" -arch=x64 -host_arch=x64 && set"' -f $cmd

    $process = Start-Process -FilePath 'cmd.exe' `
        -ArgumentList @('/c', $inner) `
        -NoNewWindow -Wait -PassThru `
        -RedirectStandardOutput $stdoutFile -RedirectStandardError $stderrFile
    $code = $process.ExitCode

    $lines = @()
    if (Test-Path -LiteralPath $stdoutFile) { $lines = @(Get-Content -Path $stdoutFile) }
    $errors = @()
    if (Test-Path -LiteralPath $stderrFile) { $errors = @(Get-Content -Path $stderrFile) }
    Remove-Item -LiteralPath $stdoutFile, $stderrFile -Force -ErrorAction SilentlyContinue

    if ($code -ne 0) {
        $why = @(@($errors) + @($lines) | Where-Object { $_ -and "$_".Trim() } |
            Select-Object -First 20) -join ' / '
        throw "VsDevCmd.bat failed with exit code $code. Output: $why"
    }

    $imported = 0
    foreach ($line in $lines) {
        if ($line -match '^([^=]+)=(.*)$') {
            [Environment]::SetEnvironmentVariable($matches[1], $matches[2], 'Process')
            $imported++
        }
    }
    if ($imported -eq 0) {
        throw 'VsDevCmd.bat produced no environment variables; the developer environment was not applied.'
    }
}

# Rust links the dynamic C runtime, so a clean machine without the Visual C++
# redistributable cannot start the exe. Stage the three DLLs that matter.
function Copy-VcRuntime {
    param([string]$VsPath, [string]$Destination)

    if (-not $VsPath) { return $false }
    $redist = Join-Path $VsPath 'VC\Redist\MSVC'
    if (-not (Test-Path -LiteralPath $redist)) {
        Write-Warning 'no VC redistributable found; the app will need the Visual C++ runtime installed'
        return $false
    }

    $crt = Get-ChildItem -LiteralPath $redist -Recurse -Directory -Filter 'Microsoft.VC*.CRT' `
        -ErrorAction SilentlyContinue |
        Where-Object { $_.FullName -match '\\x64\\' } |
        Select-Object -First 1 -ExpandProperty FullName
    if (-not $crt) {
        Write-Warning 'no x64 VC redistributable found; the app will need the Visual C++ runtime installed'
        return $false
    }

    # Copy by family, not by a fixed list: sherpa-onnx-c-api.dll imports
    # VCRUNTIME140 and MSVCP140, and onnxruntime.dll also imports MSVCP140_1.
    # A missing member of either family fails the load with "the specified module
    # could not be found", which reads like a missing sherpa DLL.
    $copied = 0
    foreach ($pattern in @('vcruntime140*.dll', 'msvcp140*.dll', 'concrt140*.dll')) {
        Get-ChildItem -LiteralPath $crt -Filter $pattern -File -ErrorAction SilentlyContinue |
            ForEach-Object {
                Copy-Item -LiteralPath $_.FullName -Destination $Destination -Force
                $copied++
            }
    }

    $needed = @('vcruntime140.dll', 'vcruntime140_1.dll', 'msvcp140.dll', 'msvcp140_1.dll')
    $missing = @($needed | Where-Object { -not (Test-Path -LiteralPath (Join-Path $Destination $_)) })
    if ($missing.Count -gt 0) {
        Write-Warning ("missing from the staged runtime: {0}" -f ($missing -join ', '))
        Write-Warning 'the app will need the Microsoft Visual C++ Redistributable (x64) installed'
    }
    return ($copied -gt 0)
}

function Get-ReleaseVersion {
    param([Parameter(Mandatory = $true)][string]$Root)

    $manifest = Get-Content -Path (Join-Path $Root 'Cargo.toml') -Raw
    if ($manifest -notmatch '(?m)^version = "([^"]+)"') {
        throw 'cannot read the version from Cargo.toml'
    }
    return $Matches[1]
}

# Compile and check the licence key. The stage is written by Stage-Release so
# -StageOnly can skip this half and still sign and zip an artefact restored from
# CI.
function Invoke-Build {
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [switch]$Dev,
        [switch]$SkipTests,
        [switch]$WithModel
    )

    if (-not (Get-Command cargo -ErrorAction SilentlyContinue)) {
        # rustup's install path is not on PATH until the terminal is reopened;
        # look there before declaring the toolchain absent.
        $rustupCargo = Join-Path $env:USERPROFILE '.cargo\bin\cargo.exe'
        if (Test-Path -LiteralPath $rustupCargo) {
            $env:Path = "$(Split-Path -Parent $rustupCargo);$env:Path"
        }
    }
    if (-not (Get-Command cargo -ErrorAction SilentlyContinue)) {
        throw 'cargo not found. Install Rust from https://rustup.rs, then reopen the terminal.'
    }

    $hostLine = (& rustc -vV | Select-String '^host:').ToString()
    $hostTarget = $hostLine.Substring($hostLine.IndexOf(':') + 1).Trim()
    if ($hostTarget -notmatch 'windows') {
        throw "this script builds a Windows target, but the host is $hostTarget"
    }

    $vsPath = Find-VsInstallPath
    if (-not (Get-Command link.exe -ErrorAction SilentlyContinue)) {
        if (-not $vsPath) {
            throw 'link.exe is not on PATH and no Visual Studio C++ build tools were found. Install "Build Tools for Visual Studio" with the Desktop development with C++ workload, then rerun this script.'
        }
        Enter-DevEnvironment -VsPath $vsPath
    }
    if (-not (Get-Command link.exe -ErrorAction SilentlyContinue)) {
        throw 'link.exe is still not on PATH after entering the Visual Studio environment. Add the "Desktop development with C++" workload.'
    }

    # --- native runtime ----------------------------------------------------
    $sherpaDll = Join-Path $Root 'vendor\sherpa\lib\sherpa-onnx-c-api.dll'
    if (-not (Test-Path -LiteralPath $sherpaDll)) {
        Write-Host 'fetching the sherpa-onnx runtime'
        & (Join-Path $Root 'scripts\fetch-sherpa.ps1') | Out-Host
        if ($LASTEXITCODE -ne 0) { throw 'fetch-sherpa.ps1 failed' }
    }

    if ($WithModel) {
        Write-Host 'fetching the speech model (640 MB)'
        & (Join-Path $Root 'scripts\fetch-model.ps1') | Out-Host
        if ($LASTEXITCODE -ne 0) { throw 'fetch-model.ps1 failed' }
    }

    # --- licence key -------------------------------------------------------
    #
    # The public half of the store's keypair is committed in src\licence.rs and
    # baked in unless MYWARE_VOICE_LICENCE_PUBKEY overrides it. A release build
    # says which one it used: the key ends up inside the exe, and two downloads
    # cannot be told apart by looking at them. Only the public half is printed.
    $licenceLine = Select-String -Path (Join-Path $Root 'src\licence.rs') `
        -Pattern '^pub const LICENCE_PUBKEY_DEFAULT' -Context 0, 3 |
        Select-Object -First 1
    $licenceMatch = if ($licenceLine) {
        $licenceText = (@($licenceLine.Line) + @($licenceLine.Context.PostContext)) -join ' '
        [regex]::Match($licenceText, '[0-9a-f]{64}')
    }
    if (-not $licenceMatch -or -not $licenceMatch.Success) {
        throw 'cannot read LICENCE_PUBKEY_DEFAULT from src\licence.rs'
    }
    $licenceCommitted = $licenceMatch.Value
    $licenceOverride = [Environment]::GetEnvironmentVariable('MYWARE_VOICE_LICENCE_PUBKEY', 'Process')
    if ($null -ne $licenceOverride) {
        if (-not $licenceOverride) {
            throw 'MYWARE_VOICE_LICENCE_PUBKEY is set but empty, and a build with an empty key verifies nothing. Unset it to use the committed default.'
        }
        $licenceKey = $licenceOverride
        $licencePrefix = $licenceKey.Substring(0, [Math]::Min(8, $licenceKey.Length))
        Write-Host "baking MYWARE_VOICE_LICENCE_PUBKEY from the environment ($($licencePrefix)...)"
    } else {
        $licenceKey = $licenceCommitted
        $licencePrefix = $licenceCommitted.Substring(0, 8)
        Write-Host "baking the committed default licence public key ($($licencePrefix)...); MYWARE_VOICE_LICENCE_PUBKEY is not set"
    }

    # --- build -------------------------------------------------------------
    $cargoProfile = if ($Dev) { 'dev' } else { 'release' }
    $outDir = if ($Dev) { 'debug' } else { 'release' }

    if (-not $SkipTests) {
        Write-Host 'running tests'
        & cargo test --workspace | Out-Host
        if ($LASTEXITCODE -ne 0) { throw 'tests failed' }
    }

    Write-Host "building ($cargoProfile)"
    if ($Dev) {
        & cargo build --workspace | Out-Host
    } else {
        & cargo build --workspace --release | Out-Host
    }
    if ($LASTEXITCODE -ne 0) { throw 'build failed' }

    # The key is a string constant, so it is literally in the exe. Checked rather
    # than assumed: a build that silently dropped it is the bug this replaces,
    # and it is invisible from the outside.
    $builtExe = Join-Path $Root "target\$outDir\myware-voice.exe"
    $builtText = [System.Text.Encoding]::ASCII.GetString([System.IO.File]::ReadAllBytes($builtExe))
    if (-not $builtText.Contains($licenceKey)) {
        throw "the built myware-voice.exe does not contain licence key $($licencePrefix)..., so the build did not bake it"
    }

    return [pscustomobject]@{ VsPath = $vsPath; OutDir = $outDir }
}

function Stage-Release {
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [Parameter(Mandatory = $true)][string]$Stage,
        [Parameter(Mandatory = $true)][string]$OutDir,
        [string]$VsPath
    )

    if (Test-Path -LiteralPath $Stage) { Remove-Item -LiteralPath $Stage -Recurse -Force }
    New-Item -ItemType Directory -Force -Path $Stage | Out-Null

    $bin = Join-Path $Root "target\$OutDir"
    foreach ($name in @('myware-voice.exe', 'myware-voice-daemon.exe', 'myware-voice-settings.exe')) {
        $from = Join-Path $bin $name
        if (-not (Test-Path -LiteralPath $from)) { throw "expected $from after the build" }
        Copy-Item -LiteralPath $from -Destination $Stage
    }
    foreach ($name in @('sherpa-onnx-c-api.dll', 'onnxruntime.dll', 'onnxruntime_providers_shared.dll')) {
        $from = Join-Path $Root "vendor\sherpa\lib\$name"
        if (-not (Test-Path -LiteralPath $from)) { throw "missing $name; run scripts\fetch-sherpa.ps1" }
        Copy-Item -LiteralPath $from -Destination $Stage
    }
    foreach ($name in @('README.md', 'LICENSE', 'models.lock')) {
        Copy-Item -LiteralPath (Join-Path $Root $name) -Destination $Stage
    }
    foreach ($name in @('install.ps1', 'uninstall.ps1')) {
        Copy-Item -LiteralPath (Join-Path $Root "scripts\$name") -Destination $Stage
    }
    if (Copy-VcRuntime -VsPath $VsPath -Destination $Stage) {
        Write-Host 'staged the Visual C++ runtime'
    }
}

# Sign the staged executables before they are zipped, the way myware-scribe's
# build does (docs/decisions/0002-windows-release.md). sign-azure.ps1 is all six
# variables or none and refuses a half-configured account, so it is only called
# when all six are set: then it signs and verifies, and a failure fails the run.
# With any of them missing nothing is signed and nothing fails, unless this is a
# tag pipeline, where a missing signature is a release without a signature. The
# third-party DLLs are not ours to sign.
function Invoke-Signing {
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [Parameter(Mandatory = $true)][string]$Stage,
        [Parameter(Mandatory = $true)][string]$Version,
        [switch]$Require
    )

    $missing = @($azureRequired | Where-Object {
            [string]::IsNullOrEmpty([Environment]::GetEnvironmentVariable($_, 'Process'))
        })
    if ($Require -and $missing.Count -gt 0) {
        throw "signing is required but these Azure Trusted Signing variables are unset: $($missing -join ', ')"
    }
    if ($missing.Count -gt 0) {
        Write-Host "Azure Trusted Signing not configured ($($missing -join ', ') unset); the executables are unsigned" -ForegroundColor Yellow
        return
    }

    $toSign = @(Get-ChildItem -LiteralPath $Stage -Filter '*.exe' | ForEach-Object { $_.FullName })
    & (Join-Path $Root 'scripts\sign-azure.ps1') -Files $toSign -Description "myware-voice $Version"
    Write-Host "signed $($toSign.Count) executables"
}

function Write-PackageZip {
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [Parameter(Mandatory = $true)][string]$Stage,
        [Parameter(Mandatory = $true)][string]$Package
    )

    $zip = Join-Path $Root "dist\$Package.zip"
    if (Test-Path -LiteralPath $zip) { Remove-Item -LiteralPath $zip -Force }
    # The archive holds the stage folder, so the version travels inside it.
    Compress-Archive -Path $Stage -DestinationPath $zip
    # Written from inside dist so the sidecar names the archive by basename,
    # which is what `sha256sum -c` expects after both files are downloaded
    # into one folder: hash, two spaces, basename.
    $hash = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash.ToLowerInvariant()
    "$hash  $(Split-Path $zip -Leaf)" | Set-Content -Path "$zip.sha256" -Encoding ASCII
    Write-Host "zip: $zip"
    Write-Host "sha256: $zip.sha256"
}

$root = Split-Path $PSScriptRoot -Parent
Push-Location $root
try {
    $version = Get-ReleaseVersion -Root $root
    $stage = Join-Path $root "dist\myware-voice-$version-win-x64"

    if ($StageOnly) {
        if (-not (Test-Path -LiteralPath $stage)) {
            throw "No stage at $stage. Run without -StageOnly to build one, or restore the windows-build artefacts."
        }
        Write-Host "signing and packaging the existing stage at $stage"
    } else {
        $built = Invoke-Build -Root $root -Dev:$Dev -SkipTests:$SkipTests -WithModel:$WithModel
        Stage-Release -Root $root -Stage $stage -OutDir $built.OutDir -VsPath $built.VsPath
    }

    if ($NoSign) {
        Write-Host 'signing skipped (-NoSign); the staged executables are unsigned'
    } else {
        # A tag is the release (docs/decisions/0002-windows-release.md), so a tag
        # pipeline may not ship unsigned; everywhere else signing is opt-in.
        $requireSigning = $RequireSigning -or [bool]$env:CI_COMMIT_TAG
        Invoke-Signing -Root $root -Stage $stage -Version $version -Require:$requireSigning
    }

    if (-not $NoZip) {
        Write-PackageZip -Root $root -Stage $stage -Package $package
    }

    Write-Host "staged: $stage"
    Write-Host ''
    Write-Host 'Smoke test before shipping:'
    Write-Host "  $stage\myware-voice.exe doctor"
    if (-not $WithModel) {
        Write-Host '  (the model is not bundled: run `myware-voice model download` on the target machine)'
    }
} finally {
    Pop-Location
}
