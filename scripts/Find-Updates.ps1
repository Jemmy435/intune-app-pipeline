<#
.SYNOPSIS
Looks for newer versions of the approved apps and opens one pull request per app. Runs every weekday on GitHub.

.PARAMETER App
Only this app, and without waiting: for a security release, or for a version that was declined before.

.PARAMETER DryRun
Only say what it finds, and open nothing.
#>
[CmdletBinding()]
param(
    [string]$App = '',

    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath '../src/AppPipeline/AppPipeline.psd1')
$apps = Join-Path -Path $PSScriptRoot -ChildPath '../apps'
$config = Get-Content -Path (Join-Path -Path $PSScriptRoot -ChildPath '../config.json') -Raw | ConvertFrom-Json
$copy = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath 'winget-pkgs'

function Invoke-Tool {
    # Runs git or gh and stops when it fails, which PowerShell doesn't do by itself.
    $name = $args[0]
    $rest = @($args | Select-Object -Skip 1)
    $output = & $name @rest
    if ($LASTEXITCODE) {
        throw "$name $($rest[0]) $($rest[1]) ended with $LASTEXITCODE."
    }
    $output
}

function Get-PullRequestText {
    param($Update, [string]$From)

    $app = $Update.App
    $age = if ($Update.Released) { '{0} ({1} days ago)' -f $Update.Released.ToString('yyyy-MM-dd'), [math]::Floor(([datetime]::UtcNow - $Update.Released).TotalDays) } else { 'unknown' }
    $notes = if ($Update.ReleaseNotes) { $Update.ReleaseNotes } else { 'none found' }
    $test = if ($app.platform -eq 'mac') { 'installs and updates to this version on a clean Mac' } else { 'installs, updates and removes this version on a clean Windows machine' }
    @"
**$($app.name)** $From to **$($Update.Version)**

| | |
|---|---|
| Released | $age |
| Release notes | $notes |
| Download | ``$($app.installer.url)`` |
| Signed by | $(if ($app.installer.signedBy) { "$($app.installer.signedBy), checked in the test" } else { 'not signed, as accepted in the app file' }) |
| Owner | $($app.owner) |

The test $test. Merge when it's green and you agree with the change. The update then goes to the pilot first.

Close this pull request to skip the version.
"@
}

Invoke-Tool git config user.name 'github-actions[bot]'
Invoke-Tool git config user.email '41898282+github-actions[bot]@users.noreply.github.com'
Initialize-WingetCopy -Path $copy

$summary = [System.Collections.Generic.List[string]]::new()
$problems = [System.Collections.Generic.List[string]]::new()
$names = if ($App) { @($App) } else { @() }
foreach ($item in Get-AppDefinition -Path $apps -Name $names) {
    try {
        $from = $item.version
        $find = @{ App = $item; Path = $copy }
        if (-not $App) {
            $find.WaitAfterRelease = $config.waitAfterRelease
            $changed = Invoke-Tool git log -1 --format=%cI '-G"version": ' -- "apps/$($item.Key).json"
            if ($changed) { $find.LastChange = [datetimeoffset]::Parse($changed).UtcDateTime }
        }
        $update = Find-AppUpdate @find
        $outcome = $update.Reason
        if ($update.Problem) {
            $problems.Add("$($item.name): $($update.Reason).")
        }
        elseif ($update.Found -and -not $DryRun) {
            $branch = "update/$($item.Key)"
            $title = "$($item.name) $from to $($update.Version)"
            # In a public repository, a stranger's copy can have a branch with the same name.
            $known = @(Invoke-Tool gh pr list --head $branch --state all --limit 30 --json 'number,state,title,isCrossRepository' | ConvertFrom-Json | Where-Object { -not $_.isCrossRepository })
            $open = $known | Where-Object state -eq 'OPEN' | Select-Object -First 1
            $before = $known | Where-Object { $_.title -eq $title -and $_.state -ne 'OPEN' } | Select-Object -First 1
            if ($before -and -not $App) {
                # Closed: someone said no. Merged, but not approved any more: someone took it back.
                $outcome = "$($update.Version) was $(if ($before.state -eq 'MERGED') { 'taken back' } else { 'declined' }) (#$($before.number)), so it is skipped"
            }
            elseif ($open.title -eq $title) {
                $outcome = "$($update.Version) is waiting in pull request #$($open.number)"
            }
            else {
                Invoke-Tool git switch --quiet --force-create $branch origin/main
                Save-AppDefinition -App (Edit-AppVersion -Update $update) -Path $apps
                Invoke-Tool git add "apps/$($item.Key).json"
                Invoke-Tool git commit --quiet --message $title
                Invoke-Tool git push --quiet --force origin $branch

                $body = Get-PullRequestText -Update $update -From $from
                if ($open) {
                    $null = Invoke-Tool gh api --method PATCH "repos/{owner}/{repo}/pulls/$($open.number)" -f "title=$title" -f "body=$body"
                }
                else {
                    $null = Invoke-Tool gh pr create --base main --head $branch --title $title --body $body
                }
                # For a pull request from a workflow, GitHub waits until someone allows the checks. Started like this, they run at once.
                $null = Invoke-Tool gh workflow run checks.yml --ref $branch
                $outcome = "opened a pull request for $($update.Version)"
            }
        }
        $summary.Add("| $($item.name) | $from | $outcome |")
    }
    catch {
        $problems.Add("$($item.name): $($_.Exception.Message)")
    }
    finally {
        Invoke-Tool git switch --quiet --force --detach origin/main
    }
}

$text = @('| App | Approved | Result |', '|---|---|---|') + $summary
if ($problems.Count) {
    $text += '', '**Needs a look**', '' + ($problems | ForEach-Object { "- $_" })
}
$text | Write-Output
if ($env:GITHUB_STEP_SUMMARY) {
    $text | Add-Content -Path $env:GITHUB_STEP_SUMMARY
}
if ($problems.Count) {
    throw "$($problems.Count) app(s) need a look."
}
