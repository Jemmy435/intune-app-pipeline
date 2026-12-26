<#
.SYNOPSIS
Tells Teams which updates are waiting for someone to approve them. Runs on GitHub, right after the test of an update and
every weekday morning. When nothing is waiting, there is no card.

.PARAMETER Branch
Right after a test: only the update on this branch.

.PARAMETER Result
How that test ended, in GitHub's words. Everything but success counts as failed.
#>
[CmdletBinding()]
param(
    [string]$Branch = '',

    [string]$Result = ''
)

$ErrorActionPreference = 'Stop'
Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath '../src/AppPipeline/AppPipeline.psd1')
$config = Get-Content -Path (Join-Path -Path $PSScriptRoot -ChildPath '../config.json') -Raw | ConvertFrom-Json

$waiting = @(Get-WaitingUpdate -Repository $env:GITHUB_REPOSITORY -Token $env:GITHUB_TOKEN)
if ($Branch) {
    # GitHub may not have noted the result yet, so the workflow says how the test ended.
    $waiting = @($waiting | Where-Object Branch -eq $Branch)
    foreach ($update in $waiting) { $update.Test = if ($Result -eq 'success') { 'passed' } else { 'failed' } }
}
else {
    # An update whose test is still running gets its card when that is done.
    $waiting = @($waiting | Where-Object Test -ne 'running')
}

if ($waiting) {
    Send-ReminderCard -Url $env:TEAMS_WEBHOOK_URL -Update $waiting -TimeZone $config.timeZone -IsTested:([bool]$Branch)
}
else {
    'Nothing is waiting for approval.'
}
