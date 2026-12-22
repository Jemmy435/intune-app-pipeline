<#
.SYNOPSIS
Makes Intune match Git: new versions go to the pilot, good ones to everyone, bad ones stop. Runs on GitHub.

.PARAMETER App
With Action: the app to promote or to start again.

.PARAMETER Path
The folder with the approved apps.

.PARAMETER DryRun
Only show the plan.
#>
[CmdletBinding()]
param(
    [string]$App = '',

    [ValidateSet('none', 'promote', 'retry')]
    [string]$Action = 'none',

    [switch]$DryRun,

    [string]$Path = (Join-Path -Path $PSScriptRoot -ChildPath '../apps')
)

$ErrorActionPreference = 'Stop'
$root = Join-Path -Path $PSScriptRoot -ChildPath '..'
Import-Module -Name (Join-Path -Path $root -ChildPath 'src/AppPipeline/AppPipeline.psd1')

if ([bool]$App -ne ($Action -ne 'none')) {
    throw 'To promote or retry, give both the app and the action.'
}
$apps = @(Get-AppDefinition -Path $Path)
if ($App -and $apps.Key -notcontains $App) {
    throw "There is no apps/$App.json."
}

$report = Invoke-Deployment -App $apps -Config (Get-PipelineConfig -Path (Join-Path -Path $root -ChildPath 'config.json')) `
    -WorkFolder (Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath 'packages') `
    -ManualApp $App -ManualAction ($Action -replace '^none$') -DryRun:$DryRun

$words = @{
    StartPilot = 'Pilot started'; Promote = 'Now for everyone'; Stop = 'Stopped'; Ask = 'Needs you'; Wait = 'In the pilot'; Done = 'Up to date'
    Remove = 'Old entry removed'; AddToPortal = 'New in Company Portal'; RefreshPortal = 'Company Portal updated'; Assign = 'Assignment put back'
    Orphan = 'Not in Git'
}
$text = [System.Collections.Generic.List[string]]::new()
if ($DryRun) {
    $text.Add('**Dry run.** This is the plan. Nothing was changed.')
    if ($env:GITHUB_EVENT_NAME -in 'push', 'schedule') {
        $text.Add('Automatic runs only show the plan until the repository variable LIVE is true (docs/setup.md).')
    }
    $text.Add('')
}
$text.Add('| App | Step | Why |')
$text.Add('|---|---|---|')
foreach ($step in $report.Steps) {
    $text.Add("| $($step.Title) | $($words[$step.Action]) | $($step.Reason) |")
}
foreach ($problem in $report.Problems) {
    $text.Add('')
    $text.Add("**Failed:** $problem")
}
$text | Write-Output
if ($env:GITHUB_STEP_SUMMARY) {
    $text | Add-Content -Path $env:GITHUB_STEP_SUMMARY
}

if ($env:TEAMS_WEBHOOK_URL -and -not $DryRun) {
    $runUrl = if ($env:GITHUB_RUN_ID) { "$env:GITHUB_SERVER_URL/$env:GITHUB_REPOSITORY/actions/runs/$env:GITHUB_RUN_ID" } else { '' }
    Send-TeamsCard -Url $env:TEAMS_WEBHOOK_URL -Report $report -RunUrl $runUrl
}
if ($report.Problems) {
    throw "$(@($report.Problems).Count) app(s) failed. The others were handled."
}
if ($env:HEARTBEAT_URL -and -not $DryRun) {
    # Healthchecks.io or something like it: it warns when this ping stays away, so a pipeline that stopped is noticed.
    $null = Invoke-PipelineRequest -Method Get -Uri $env:HEARTBEAT_URL -Label 'Heartbeat'
}
