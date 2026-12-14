#Requires -Version 5.1
<#
.SYNOPSIS
  Fetch and unpack the windows-build stage for windows-sign-repair.

.DESCRIPTION
  The before_script step of windows-sign-repair. It is a script rather than an
  inline `- |` block on purpose (0003, Run 4 attempt 1): the hosted runner's
  PowerShell wrapper swallowed that block's `throw` -- the job printed the
  error and CONTINUED into the script steps -- while a `-File` script's exit
  code fails the job immediately. Every failure here must stop the run, so
  every failure here is a script failure.

  The job id comes from the sign_repair_job_id pipeline input and must be
  digits only: a trailing comma pasted from a comma-separated instruction
  produced `.../jobs/18966535354,/artifacts` and an API 400.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$jobId = "$env:SIGN_REPAIR_JOB_ID"
if ($jobId -notmatch '^\d+$') {
    throw "sign_repair_job_id must be the numeric windows-build job id -- digits only, copied from the job-page URL; got '$jobId'. A trailing comma or space from a pasted list is the usual cause."
}

$url = "$env:CI_API_V4_URL/projects/$env:CI_PROJECT_ID/jobs/$jobId/artifacts"
$zip = Join-Path $env:CI_PROJECT_DIR 'stage.zip'
Write-Host "fetching $url"

# The curl guard is fetch-sherpa.ps1's: Windows PowerShell 5.1 wraps redirected
# native stderr into ErrorRecords, and with $ErrorActionPreference = 'Stop' the
# first one is terminating, so localize 'Continue' and treat the exit code as
# data (0003, "PowerShell 5.1 native-stderr trap class").
$eap = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
& curl.exe -fsSL --retry 3 -o $zip $url
$ErrorActionPreference = $eap
if ($LASTEXITCODE -ne 0) {
    throw "fetching the artifacts of windows-build job $jobId failed with curl exit code $LASTEXITCODE ($url)"
}

Expand-Archive -LiteralPath $zip -DestinationPath $env:CI_PROJECT_DIR -Force
$stage = Join-Path $env:CI_PROJECT_DIR 'dist\myware-voice-0.2.0-win-x64'
if (-not (Test-Path -LiteralPath $stage -PathType Container)) {
    $found = @(Get-ChildItem -LiteralPath (Join-Path $env:CI_PROJECT_DIR 'dist') -ErrorAction SilentlyContinue |
        Select-Object -ExpandProperty Name) -join ', '
    throw "no dist\myware-voice-0.2.0-win-x64 after extracting job $jobId; dist contains: $found"
}
Write-Host "stage: $stage"
