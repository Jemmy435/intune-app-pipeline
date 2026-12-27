<#
.SYNOPSIS
Makes Intune match Git: new versions go to the pilot, good ones to everyone, bad ones stop. Runs on GitHub.

.PARAMETER App
With Action: the app to promote or to start again.

.PARAMETER Path
The folder with the approved apps.

.PARAMETER DryRun
Only show the plan.

.PARAMETER RequireApproval
Deploy only what came through a tested pull request (Get-UnapprovedChange). The workflow always uses this. It needs the
history of main, GITHUB_REPOSITORY, GITHUB_TOKEN and APPROVED_COMMIT.
#>
[CmdletBinding()]
param(
    [string]$App = '',

    [ValidateSet('none', 'promote', 'retry')]
    [string]$Action = 'none',

    [switch]$DryRun,

    [switch]$RequireApproval,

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

$unapproved = [pscustomobject]@{ Everything = @(); Apps = @{} }
if ($RequireApproval) {
    $unapproved = Get-UnapprovedChange -Folder $root -App $apps.Key -Repository $env:GITHUB_REPOSITORY -Token $env:GITHUB_TOKEN -Since $env:APPROVED_COMMIT
}
if ($unapproved.Everything) {
    # The code or the settings aren't approved, so they don't get to touch Intune.
    $report = [pscustomobject]@{ Steps = @(); Problems = $unapproved.Everything }
}
else {
    $report = Invoke-Deployment -App $apps -Config (Get-PipelineConfig -Path (Join-Path -Path $root -ChildPath 'config.json')) `
        -WorkFolder (Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath 'packages') `
        -ManualApp $App -ManualAction ($Action -replace '^none$') -Refused $unapproved.Apps -DryRun:$DryRun
}

$words = @{
    StartPilot = 'Pilot started'; Promote = 'Now for everyone'; Stop = 'Stopped'; Ask = 'Needs you'; Wait = 'In the pilot'; Done = 'Up to date'
    Remove = 'Old entry removed'; AddToPortal = 'New in Company Portal'; RefreshPortal = 'Company Portal updated'; Assign = 'Assignment put back'
    Push = 'Pushed'; Offer = 'No longer pushed'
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
    $word = $words[$step.Action]
    if ($step.Ring -in 'pilot', 'everyone') {
        # An app with "push" doesn't wait in Company Portal.
        $word = switch ($step.Action) { 'AddToPortal' { 'New, will be pushed' } 'RefreshPortal' { 'New laptops get it' } default { $word } }
    }
    $text.Add("| $($step.Title) | $word | $($step.Reason) |")
}
foreach ($problem in $report.Problems) {
    $text.Add('')
    $text.Add("**Failed:** $problem")
}
if ($unapproved.Everything -or $unapproved.Apps.Count) {
    $text.Add('')
    $text.Add('Only tested pull requests are deployed. If main is right as it is, approve it by hand:')
    $text.Add('')
    $text.Add("    gh variable set APPROVED_COMMIT --repo $env:GITHUB_REPOSITORY --body $(git -C $root rev-parse HEAD)")
}
$text | Write-Output
if ($env:GITHUB_STEP_SUMMARY) {
    $text | Add-Content -Path $env:GITHUB_STEP_SUMMARY
}

if ($env:TEAMS_WEBHOOK_URL -and -not $DryRun) {
    $runUrl = if ($env:GITHUB_RUN_ID) { "$env:GITHUB_SERVER_URL/$env:GITHUB_REPOSITORY/actions/runs/$env:GITHUB_RUN_ID" } else { '' }
    Send-TeamsCard -Url $env:TEAMS_WEBHOOK_URL -Report $report -RunUrl $runUrl
}
if ($unapproved.Everything) {
    throw 'Nothing was deployed, because the code or the settings on main didn''t come through a tested pull request.'
}
if ($report.Problems) {
    throw "$(@($report.Problems).Count) problem(s). Everything else was handled."
}
if ($env:HEARTBEAT_URL -and -not $DryRun) {
    # Healthchecks.io or something like it: it warns when this ping stays away, so a pipeline that stopped is noticed.
    $null = Invoke-PipelineRequest -Method Get -Uri $env:HEARTBEAT_URL -Label 'Heartbeat'
}
