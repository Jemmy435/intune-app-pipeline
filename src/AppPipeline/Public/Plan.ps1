function Get-RingDecision {
    <#
    .SYNOPSIS
    Looks at the results of one rollout and decides: Wait, Promote, Stop, Ask or Done, with the reason in words.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object]$Entry,

        [Parameter(Mandatory)]
        [object]$Result,

        [Parameter(Mandatory)]
        [object]$Config,

        [Parameter(Mandatory)]
        [datetime]$Now
    )

    $onMac = $Entry.Platform -eq 'mac'
    $noun = if ($onMac) { 'Mac' } else { 'laptop' }
    $answer = { param($Action, $Reason) [pscustomobject]@{ Action = $Action; Reason = $Reason } }
    # Days as people count them: Monday to Thursday is three, whatever the time of day.
    $zone = [TimeZoneInfo]::FindSystemTimeZoneById($Config.timeZone)
    $today = [TimeZoneInfo]::ConvertTimeFromUtc($Now, $zone)
    $days = ($today.Date - [TimeZoneInfo]::ConvertTimeFromUtc($Entry.Since, $zone).Date).Days
    $done = "$(Format-Count $Result.Installed $noun) up to date"
    $failed = "$(Format-Count $Result.Failed $noun) failed$(if ($Result.ErrorCode) { " ($($Result.ErrorCode -join ', '))" })"

    if ($Entry.Ring -eq 'everyone') {
        $limit = $Config.everyone
        $share = 100 * $Result.Failed / [math]::Max(1, $Result.Failed + $Result.Installed)
        if ($Result.Failed -ge $limit.stopAtFailures -and $share -ge $limit.stopAtFailurePercent) {
            return & $answer 'Stop' "$failed, $done"
        }
        return & $answer 'Done' $done
    }

    $limit = $Config.pilot
    if ($Result.Failed -ge $limit.stopAtFailures) {
        return & $answer 'Stop' "$failed, $done"
    }
    if ($days -lt $limit.days) {
        return & $answer 'Wait' "day $days of $($limit.days), $done"
    }
    # At least one, whatever the settings say: without a single good result, nothing goes to everyone by itself.
    $needed = [math]::Max(1, $(if ($onMac) { $limit.minInstallsMac } else { $limit.minInstalls }))
    if ($Result.Installed -lt $needed) {
        if ($days -ge $limit.askAfterDays -and (-not $Entry.Asked -or ($Now - $Entry.Asked).TotalDays -ge 6.5)) {
            return & $answer 'Ask' "only $done after $days days, and it needs $needed. Maybe $(if ($onMac) { 'the pilot has too few Macs' } else { 'nobody else in the pilot has this app' })"
        }
        return & $answer 'Wait' "day $days, $done, it needs $needed"
    }
    if ($Config.promoteOn -notcontains "$($today.DayOfWeek)") {
        return & $answer 'Wait' "ready ($done), but not on a $($today.DayOfWeek)"
    }
    & $answer 'Promote' "$done, none failed, $days days in the pilot"
}

function Get-DeploymentPlan {
    <#
    .SYNOPSIS
    Compares one approved app in Git with what is in Intune, and lists the steps that make them match. Changes nothing.

    .PARAMETER Entry
    This app's entries in Intune (Get-ManagedApp).

    .PARAMETER Result
    Install results by entry ID (Get-InstallResult).

    .PARAMETER Manual
    promote: don't wait for the pilot. retry: start the pilot again.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object]$App,

        [AllowEmptyCollection()]
        [object[]]$Entry = @(),

        [hashtable]$Result = @{},

        [Parameter(Mandatory)]
        [object]$Config,

        [Parameter(Mandatory)]
        [datetime]$Now,

        [ValidateSet('', 'promote', 'retry')]
        [string]$Manual = ''
    )

    $steps = [System.Collections.Generic.List[object]]::new()
    $add = {
        param($Action, $Item, $Reason, $Ring)
        $version = if ($Item) { $Item.Version } else { $App.version }
        $steps.Add([pscustomobject]@{ App = $App.Key; Title = "$($App.name) $version"; Action = $Action; Entry = $Item; Reason = $Reason; Ring = $Ring })
    }

    # 1. Leftovers: half-finished uploads, and doubles from a run that was cut off.
    $good = [System.Collections.Generic.List[object]]::new()
    $order = @{ everyone = 0; pilot = 1; stopped = 2 }
    foreach ($item in $Entry | Sort-Object -Property { $order[$_.Ring] }, Since) {
        if (-not $item.Published) {
            & $add 'Remove' $item 'its upload was never finished'
        }
        elseif ($good | Where-Object { $_.Kind -eq $item.Kind -and ($item.Kind -eq 'install' -or $_.Version -eq $item.Version) }) {
            & $add 'Remove' $item 'it was there twice'
        }
        else {
            $good.Add($item)
        }
    }

    # 2. The update for laptops that already have the app.
    $live = $good | Where-Object { $_.Kind -eq 'update' -and $_.Version -eq $App.version }
    if ($live -and $live.Ring -ne 'everyone') {
        if ($Manual -eq 'retry') {
            & $add 'Remove' $live 'started again by hand'
            $live = $null
        }
        elseif ($live.Build -ne (Get-AppBuildId -App $App)) {
            & $add 'Remove' $live 'the package changed in Git'
            $live = $null
        }
    }

    $reachesEveryone = $live -and $live.Ring -eq 'everyone'
    $fix = [System.Collections.Generic.List[object]]::new()
    if (-not $live) {
        & $add 'StartPilot' $null 'approved in Git'
    }
    elseif ($live.Ring -ne 'everyone' -and $Manual -eq 'promote') {
        & $add 'Promote' $live 'promoted by hand'
        $reachesEveryone = $true
    }
    elseif ($live.Ring -eq 'stopped') {
        & $add 'Wait' $live 'stopped. Fix the app file, or start the workflow by hand with retry or promote'
        $fix.Add($live)
    }
    elseif ($Result.ContainsKey($live.Id)) {
        $decision = Get-RingDecision -Entry $live -Result $Result[$live.Id] -Config $Config -Now $Now
        & $add $decision.Action $live $decision.Reason
        if ($decision.Action -eq 'Promote') {
            $reachesEveryone = $true
        }
        elseif ($decision.Action -eq 'Stop') {
            $reachesEveryone = $false
        }
        if ($decision.Action -notin 'Promote', 'Stop') {
            $fix.Add($live)
        }
    }
    else {
        & $add 'Done' $live 'finished'
        $fix.Add($live)
    }

    # 3. Other versions. An older one stays until the new one has reached everyone. A newer one goes: Git went back.
    # On a Mac the older one goes at once: with two required versions, Intune would keep replacing one with the other.
    foreach ($item in $good | Where-Object { $_.Kind -eq 'update' -and $_.Version -ne $App.version }) {
        if ((Compare-AppVersion -Left $item.Version -Right $App.version) -gt 0) {
            & $add 'Remove' $item "Git went back to $($App.version)"
        }
        elseif ($item.Ring -ne 'everyone' -or $reachesEveryone -or $App.platform -eq 'mac') {
            & $add 'Remove' $item "replaced by $($App.version)"
        }
        else {
            $fix.Add($item)
        }
    }

    # 4. The entry for laptops that don't have the app yet. It follows when the update has reached everyone.
    # Usually people install it themselves, from Company Portal. With "push" in the app file every laptop gets it, but never
    # before some version has gone well in the pilot. Until then only the pilot does.
    $ring = 'portal'
    if ($App.push) {
        $older = $good | Where-Object { $_.Kind -eq 'update' -and $_.Ring -eq 'everyone' -and (Compare-AppVersion -Left $_.Version -Right $App.version) -lt 0 }
        $ring = if ($reachesEveryone -or $older) { 'everyone' } else { 'pilot' }
    }
    $portal = $good | Where-Object Kind -eq 'install'
    if (-not $portal) {
        & $add 'AddToPortal' $null "new app$(if ($ring -eq 'pilot') { ', to the pilot first' })" $ring
    }
    else {
        $compare = Compare-AppVersion -Left $portal.Version -Right $App.version
        $refresh = if ($compare -gt 0) { "Git went back to $($App.version)" }
        elseif ($compare -lt 0 -and $reachesEveryone) { "$($App.version) has reached everyone" }
        elseif ($compare -eq 0 -and $portal.Build -ne (Get-AppBuildId -App $App -WithPortalText)) { 'the app file changed' }
        if ($refresh) {
            & $add 'RefreshPortal' $portal $refresh $ring
        }
        elseif ($portal.Ring -ne $ring) {
            switch ($ring) {
                'everyone' { & $add 'Push' $portal 'to every laptop that doesn''t have it' $ring }
                'pilot' { & $add 'Push' $portal "only to the pilot, until $($App.version) has gone well there" $ring }
                'portal' { & $add 'Offer' $portal 'the app file doesn''t say push any more' $ring }
            }
        }
        if ($portal.Ring -eq $ring) {
            $fix.Add($portal)
        }
    }

    # 5. Assignments that someone changed in the portal.
    foreach ($item in $fix) {
        $wanted = @(Get-WantedAssignment -Entry $item -Target $Config.Target)
        if (Compare-Object -ReferenceObject $wanted -DifferenceObject @($item.Assignment)) {
            & $add 'Assign' $item 'the assignment was changed by hand, or never finished'
        }
    }
    $steps
}
