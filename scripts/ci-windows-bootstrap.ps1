#Requires -Version 5.1
<#
.SYNOPSIS
  Make the hosted Windows CI image able to build this repo, and log what it found.

.DESCRIPTION
  GitLab's hosted Windows runner (Beta) hands each job a fresh VM with an
  unpublished toolset -- the fleet's preinstalled-software list 404s (see
  docs/decisions/0002-windows-release.md) -- and the beta documentation's answer
  is that a job installs what it needs. So this script prints an inventory,
  installs Rust when cargo is absent, installs the VS Build Tools C++ workload
  when MSVC is absent, and fails with one clear sentence if the machine still
  cannot build. build-windows.ps1 keeps owning the build; this only makes the
  machine able to run it.

  -Signing is the same idea for the split signing job: it skips Rust and MSVC,
  installs the Windows SDK command-line tools (makeappx, makepri, signtool) when
  they are missing, and installs the Artifact Signing Client Tools only when the
  six AZURE_* variables are set. A merge-request signing job therefore still
  packs an unsigned MSIX smoke without downloading the signing toolchain.

  None of this persists and none of it needs to: the VM is thrown away after the
  job, which is also why every run pays the install cost again.
#>
[CmdletBinding()]
param(
    [switch]$Signing
)

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

$azureRequired = @(
    'AZURE_TENANT_ID', 'AZURE_CLIENT_ID', 'AZURE_CLIENT_SECRET',
    'AZURE_CODESIGN_ENDPOINT', 'AZURE_CODESIGN_ACCOUNT', 'AZURE_CODESIGN_PROFILE'
)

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

# signtool, makeappx and makepri ship with the Windows SDK. The hosted image is
# bare, so a signing job cannot assume the SDK that the build job's VS installer
# happened to leave behind. Probe PATH, the installed SDKs, and the per-user
# copy this script extracts.
function Find-SdkTool([string]$Name) {
    $command = Get-Command $Name -ErrorAction SilentlyContinue
    if ($command) { return $command.Source }

    $roots = @()
    if (${env:ProgramFiles(x86)}) { $roots += (Join-Path ${env:ProgramFiles(x86)} 'Windows Kits\10\bin') }
    if ($env:ProgramFiles) { $roots += (Join-Path $env:ProgramFiles 'Windows Kits\10\bin') }
    $roots += (Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsSDKBuildTools')

    foreach ($dir in $roots) {
        if (-not (Test-Path -LiteralPath $dir)) { continue }
        $found = Get-ChildItem -LiteralPath $dir -Recurse -Filter $Name -File -ErrorAction SilentlyContinue |
            Where-Object { $_.FullName -match '\\x64\\' } |
            Select-Object -First 1 -ExpandProperty FullName
        if ($found) { return $found }
    }
    return $null
}

function Ensure-PackageTools {
    $missing = @(@('signtool.exe', 'makeappx.exe', 'makepri.exe') |
        Where-Object { -not (Find-SdkTool $_) })
    if ($missing.Count -eq 0) {
        Say "SDK tools: $(Find-SdkTool 'signtool.exe')"
        return
    }

    Say "Windows SDK tools missing ($($missing -join ', ')); installing Microsoft.Windows.SDK.BuildTools"
    # Microsoft Learn, "Set up signing integrations to use Artifact Signing":
    # https://learn.microsoft.com/en-us/azure/artifact-signing/how-to-signing-integrations
    # The NuGet package carries bin\<sdk version>\x64\{signtool,makeappx,makepri}.exe.
    $nuget = Join-Path $env:TEMP 'nuget.exe'
    Invoke-WebRequest -UseBasicParsing -Uri 'https://dist.nuget.org/win-x86-commandline/latest/nuget.exe' -OutFile $nuget
    $sdkRoot = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsSDKBuildTools'
    & $nuget install Microsoft.Windows.SDK.BuildTools -OutputDirectory $sdkRoot -ExcludeVersion -NonInteractive | Out-Host
    if ($LASTEXITCODE -ne 0) { throw "nuget install of Microsoft.Windows.SDK.BuildTools failed with $LASTEXITCODE" }

    foreach ($name in @('signtool.exe', 'makeappx.exe', 'makepri.exe')) {
        if (-not (Find-SdkTool $name)) { throw "$name is still missing after installing Microsoft.Windows.SDK.BuildTools" }
    }
    Say "SDK tools: $(Find-SdkTool 'signtool.exe')"
}

function Find-ArtifactSigningDlib {
    $candidates = @(
        (Join-Path $env:LOCALAPPDATA 'Microsoft\MicrosoftArtifactSigningClientTools\Azure.CodeSigning.Dlib.dll'),
        'C:\Users\Public\Documents\MicrosoftTrustedSigningClientTools\Azure.CodeSigning.Dlib.dll'
    )
    foreach ($path in $candidates) {
        if (Test-Path -LiteralPath $path) { return $path }
    }
    # The MSI's payload moves between releases; trust the filename over the folder.
    $found = Get-ChildItem -LiteralPath (Join-Path $env:LOCALAPPDATA 'Microsoft') -Recurse `
        -Filter 'Azure.CodeSigning.Dlib.dll' -File -ErrorAction SilentlyContinue |
        Select-Object -First 1 -ExpandProperty FullName
    return $found
}

# The dlib is managed code and also links the Visual C++ runtime. Microsoft
# Learn lists both as Client Tools prerequisites; the hosted VM is fresh, so a
# signing job installs them itself.
function Ensure-SigningRuntime {
    $hasDotNet8 = $false
    if (Get-Command dotnet -ErrorAction SilentlyContinue) {
        # `2>$null` makes Windows PowerShell 5.1 wrap dotnet's stderr into
        # ErrorRecords, which terminate under $ErrorActionPreference = 'Stop'.
        # This is a probe for a version string, so the exit code and the noise do
        # not matter: localize 'Continue'.
        $eap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        $runtimes = & dotnet --list-runtimes 2>$null
        $ErrorActionPreference = $eap
        $hasDotNet8 = [bool]($runtimes -match 'Microsoft\.NETCore\.App 8\.')
    }
    if ($hasDotNet8) {
        Say 'the .NET 8 runtime is installed'
    } else {
        Say 'installing the .NET 8 runtime'
        $dotnet = Join-Path $env:TEMP 'dotnet-runtime-8-win-x64.exe'
        Invoke-WebRequest -UseBasicParsing -Uri 'https://aka.ms/dotnet/8.0/dotnet-runtime-win-x64.exe' -OutFile $dotnet
        $process = Start-Process -FilePath $dotnet -ArgumentList '/install', '/quiet', '/norestart' -Wait -PassThru
        if ($process.ExitCode -notin 0, 3010) { throw ".NET 8 runtime installer exited with $($process.ExitCode)" }
        Remove-Item -LiteralPath $dotnet -Force -ErrorAction SilentlyContinue
    }

    if (Test-Path -LiteralPath (Join-Path $env:SystemRoot 'System32\msvcp140.dll')) {
        Say 'the Visual C++ runtime is installed'
        return
    }
    Say 'installing the Microsoft Visual C++ Redistributable (x64)'
    $vc = Join-Path $env:TEMP 'vc_redist.x64.exe'
    Invoke-WebRequest -UseBasicParsing -Uri 'https://aka.ms/vs/17/release/vc_redist.x64.exe' -OutFile $vc
    $process = Start-Process -FilePath $vc -ArgumentList '/install', '/quiet', '/norestart' -Wait -PassThru
    # 1638 means a newer or equal runtime is already registered.
    if ($process.ExitCode -notin 0, 1638, 3010) { throw "VC++ redistributable installer exited with $($process.ExitCode)" }
    Remove-Item -LiteralPath $vc -Force -ErrorAction SilentlyContinue
}

function Install-ArtifactSigningClientTools {
    $existing = Find-ArtifactSigningDlib
    if ($existing) {
        Say "Artifact Signing dlib: $existing"
        return
    }

    Ensure-SigningRuntime

    # Microsoft Learn, "Set up signing integrations to use Artifact Signing":
    # https://learn.microsoft.com/en-us/azure/artifact-signing/how-to-signing-integrations
    # MSI URL and the documented /quiet install. /norestart keeps the fresh VM
    # from rebooting mid-job. The MSI installs per user, under
    # %LOCALAPPDATA%\Microsoft\MicrosoftArtifactSigningClientTools.
    Say 'installing the Artifact Signing Client Tools'
    $msi = 'ArtifactSigningClientTools.msi'
    $msiLog = 'artifact-signing-client-tools.log'
    Invoke-WebRequest -UseBasicParsing `
        -Uri 'https://download.microsoft.com/download/70ad2c3b-761f-4aa9-a9de-e7405aa2b4c1/ArtifactSigningClientTools.msi' `
        -OutFile (Join-Path $env:TEMP $msi)
    # 1603 (ERROR_INSTALL_FAILURE) is the generic Windows Installer failure and
    # is usually transient on a fresh VM: another installer (first-boot
    # servicing, Windows Update) holds the MSI mutex. Retry before believing
    # it (0003, Run 4 attempt 3), and log verbosely so a persistent failure
    # names its real cause instead of a bare 1603.
    $exitCode = $null
    foreach ($attempt in 1, 2, 3) {
        Push-Location $env:TEMP
        try {
            $process = Start-Process -FilePath 'msiexec.exe' `
                -ArgumentList '/i', $msi, '/quiet', '/norestart', '/l*v', $msiLog `
                -Wait -PassThru
        } finally {
            Pop-Location
        }
        $exitCode = $process.ExitCode
        if ($exitCode -in 0, 3010) { break }
        Say "ArtifactSigningClientTools.msi attempt $attempt exited with $exitCode"
        if ($attempt -ne 3) { Start-Sleep -Seconds 15 }
    }
    if ($exitCode -notin 0, 3010) {
        $fullLog = Join-Path $env:TEMP $msiLog
        if (Test-Path -LiteralPath $fullLog) {
            Say 'msiexec verbose log tail:'
            Get-Content -LiteralPath $fullLog -Tail 40 | ForEach-Object { Write-Host "  $_" }
        }
        Remove-Item -LiteralPath (Join-Path $env:TEMP $msi), $fullLog -Force -ErrorAction SilentlyContinue
        throw "ArtifactSigningClientTools.msi exited with $exitCode after 3 attempts"
    }
    Remove-Item -LiteralPath (Join-Path $env:TEMP $msi), (Join-Path $env:TEMP $msiLog) `
        -Force -ErrorAction SilentlyContinue

    $dlib = Find-ArtifactSigningDlib
    if (-not $dlib) {
        throw 'Azure.CodeSigning.Dlib.dll is still missing after the Artifact Signing Client Tools install'
    }
    Say "Artifact Signing dlib: $dlib"
}

if ($Signing) {
    Say "signing inventory: signtool=$(ToolState signtool) makeappx=$(ToolState makeappx) makepri=$(ToolState makepri) dotnet=$(ToolState dotnet)"
    Ensure-PackageTools

    $azureMissing = @($azureRequired | Where-Object {
            [string]::IsNullOrEmpty([Environment]::GetEnvironmentVariable($_, 'Process'))
        })
    if ($azureMissing.Count -eq 0) {
        Install-ArtifactSigningClientTools
    } else {
        # A merge-request job legitimately has none of the protected variables;
        # it still packages an unsigned MSIX smoke, so only the Client Tools are
        # skipped.
        Say "Azure signing is not configured ($($azureMissing -join ', ') unset); not installing the Client Tools"
    }
    Say 'signing prerequisites ready'
    return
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
    # 3010 is "success, reboot required" -- the compiler works without the reboot.
    & $boot --quiet --wait --norestart --add Microsoft.VisualStudio.Workload.VCTools --includeRecommended | Out-Host
    if ($LASTEXITCODE -notin 0, 3010) { throw "VS Build Tools installer exited with $LASTEXITCODE" }
}

$vs = Find-VisualStudio
if (-not $vs) {
    throw "MSVC is still missing after the Build Tools install; this VM cannot build the Windows target. See docs/decisions/0002-windows-release.md."
}
Say "MSVC: $vs"
