function Invoke-Deployment {
    <#
    .SYNOPSIS
    Makes Intune match Git: plans the steps for every app, carries them out, and reports what happened.

    .DESCRIPTION
    Every app stands on its own. When one fails, the others still get their turn, and the run is reported as failed.

    .PARAMETER DryRun
    Only plan. Nothing in Intune changes and nothing is downloaded.

    .PARAMETER Refused
    Apps that may not be deployed, by key, with the reasons (Get-UnapprovedChange).

    .OUTPUTS
    An object with Steps (what was planned or done) and Problems (what went wrong).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object[]]$App,

        [Parameter(Mandatory)]
        [object]$Config,

        [Parameter(Mandatory)]
        [string]$WorkFolder,

        [switch]$DryRun,

        [hashtable]$Refused = @{},

        [string]$ManualApp = '',

        [ValidateSet('', 'promote', 'retry')]
        [string]$ManualAction = ''
    )

    $steps = [System.Collections.Generic.List[object]]::new()
    $problems = [System.Collections.Generic.List[string]]::new()
    $all = [System.Collections.Generic.List[object]]::new()
    $null = New-Item -Path $WorkFolder -ItemType Directory -Force

    # Macs use another version of Microsoft's interface. If one of the two has a problem, the other platform goes on.
    foreach ($platform in $App.platform | Sort-Object -Descending -Unique) {
        try {
            $all.AddRange(@(Get-ManagedApp -Platform $platform))
        }
        catch {
            $problems.Add("$(if ($platform -eq 'mac') { 'Macs' } else { 'Windows' }): $($_.Exception.Message)")
            $App = @($App | Where-Object platform -ne $platform)
        }
    }

    foreach ($item in $App) {
        try {
            if ($Refused[$item.Key]) {
                throw ($Refused[$item.Key] -join ' ')
            }
            $entries = @($all | Where-Object { $_.App -eq $item.Key -and $_.Platform -eq $item.platform })
            $now = & $script:Transport.Now
            $results = @{}
            foreach ($entry in $entries | Where-Object { $_.Kind -eq 'update' -and $_.Published -and $_.Version -eq $item.version }) {
                # On Macs only the pilot has this entry, so there is nothing more to see once it has reached everyone.
                $isWatched = $entry.Ring -eq 'everyone' -and $entry.Platform -eq 'windows' -and ($now - $entry.Since).TotalDays -le $Config.everyone.watchDays
                if ($entry.Ring -eq 'pilot' -or $isWatched) {
                    $results[$entry.Id] = Get-InstallResult -Id $entry.Id
                }
            }
            $manual = if ($ManualApp -eq $item.Key) { $ManualAction } else { '' }
            $plan = Get-DeploymentPlan -App $item -Entry $entries -Result $results -Config $Config -Now $now -Manual $manual

            $package = $null
            foreach ($step in $plan) {
                if (-not $DryRun) {
                    if (-not $package -and $step.Action -in 'StartPilot', 'AddToPortal', 'RefreshPortal') {
                        $package = Build-AppPackage -App $item -WorkFolder $WorkFolder
                    }
                    Invoke-DeploymentStep -Step $step -App $item -Package $package -Config $Config -Now $now
                }
                $steps.Add($step)
            }
        }
        catch {
            $problems.Add("$($item.name): $($_.Exception.Message)")
        }
        finally {
            Remove-Item -Path (Join-Path -Path $WorkFolder -ChildPath "$($item.Key).encrypted") -Force -ErrorAction SilentlyContinue
        }
    }

    $known = $App | ForEach-Object { "$($_.platform) $($_.Key)" }
    foreach ($group in $all | Where-Object { $known -notcontains "$($_.Platform) $($_.App)" } | Group-Object -Property App) {
        $steps.Add([pscustomobject]@{
                App = $group.Name; Title = $group.Name; Action = 'Orphan'; Entry = $null
                Reason = "still in Intune ($(Format-Count $group.Count 'entry' 'entries')), but no longer in Git. Remove it there by hand"
            })
    }
    [pscustomobject]@{ Steps = $steps.ToArray(); Problems = $problems.ToArray() }
}

function Send-TeamsCard {
    <#
    .SYNOPSIS
    One card with what changed and what needs a person. Quiet days get no card.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Url,

        [Parameter(Mandatory)]
        [object]$Report,

        [string]$RunUrl = ''
    )

    $texts = @{
        StartPilot    = 'is going to the pilot.'
        Promote       = 'is going to everyone'
        Stop          = 'was stopped'
        Ask           = 'is waiting for you'
        AddToPortal   = 'is new in Company Portal.'
        RefreshPortal = 'is now the version in Company Portal.'
        Assign        = 'had its assignment put back'
    }
    $urgent = [System.Collections.Generic.List[string]]::new()
    $normal = [System.Collections.Generic.List[string]]::new()
    foreach ($step in $Report.Steps | Where-Object { $texts.ContainsKey($_.Action) }) {
        $line = "**$($step.Title)** $($texts[$step.Action])"
        if ($step.Action -in 'Promote', 'Stop', 'Ask') {
            $line += ": $($step.Reason)."
        }
        elseif (-not $line.EndsWith('.')) {
            $line += '.'
        }
        if ($step.Action -in 'Stop', 'Ask') { $urgent.Add($line) } else { $normal.Add($line) }
    }
    foreach ($problem in $Report.Problems) {
        $urgent.Add("Failed: $problem")
    }
    if (-not $urgent.Count -and -not $normal.Count) {
        return
    }

    $blocks = [System.Collections.Generic.List[object]]::new()
    $blocks.Add([ordered]@{ type = 'TextBlock'; text = 'App updates'; size = 'Medium'; weight = 'Bolder' })
    foreach ($line in $urgent) { $blocks.Add([ordered]@{ type = 'TextBlock'; text = $line; wrap = $true; color = 'Attention' }) }
    foreach ($line in $normal) { $blocks.Add([ordered]@{ type = 'TextBlock'; text = $line; wrap = $true }) }

    $card = [ordered]@{ type = 'AdaptiveCard'; '$schema' = 'http://adaptivecards.io/schemas/adaptive-card.json'; version = '1.4'; body = $blocks }
    if ($RunUrl) {
        $card.actions = @([ordered]@{ type = 'Action.OpenUrl'; title = 'Details'; url = $RunUrl })
    }
    $message = @{ type = 'message'; attachments = @(@{ contentType = 'application/vnd.microsoft.card.adaptive'; content = $card }) }
    $null = Invoke-PipelineRequest -Method Post -Uri $Url -Label 'Posting to Teams' -Body ($message | ConvertTo-Json -Depth 10 -Compress)
}
