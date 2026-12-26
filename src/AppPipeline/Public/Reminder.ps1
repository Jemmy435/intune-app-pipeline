function Get-WaitingUpdate {
    <#
    .SYNOPSIS
    The open pull requests of the daily job: updates that nobody has approved or declined yet. The oldest comes first.

    .OUTPUTS
    Objects with Title, Link, Branch, Opened (UTC) and Test: passed, failed, running, or none when it never finished.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Repository,

        [Parameter(Mandatory)]
        [string]$Token
    )

    $query = @'
query($owner: String!, $name: String!) {
  repository(owner: $owner, name: $name) {
    pullRequests(states: OPEN, baseRefName: "main", first: 100, orderBy: { field: CREATED_AT, direction: ASC }) { nodes {
      title url createdAt headRefName isCrossRepository
      commits(last: 1) { nodes { commit {
        committedDate
        checkSuites(last: 10, filterBy: { checkName: "All checks" }) { nodes {
          app { slug }
          checkRuns(first: 1, filterBy: { checkName: "All checks", checkType: LATEST }) { nodes { status conclusion } }
        } }
      } } }
    } }
  }
}
'@
    $answer = Invoke-GitHubQuery -Query $query -Repository $Repository -Token $Token -Question 'which updates are waiting'
    $now = & $script:Transport.Now
    foreach ($pull in $answer.pullRequests.nodes) {
        # In a public repository, a stranger can send a pull request from a copy and call its branch whatever they like.
        if ($pull.isCrossRepository -or $pull.headRefName -notlike 'update/*') {
            continue
        }
        $commit = $pull.commits.nodes.commit
        $checks = @($commit.checkSuites.nodes | Where-Object { $_.app.slug -eq 'github-actions' } | ForEach-Object { $_.checkRuns.nodes })
        $test = if ($checks.conclusion -contains 'SUCCESS') { 'passed' }
        elseif ($checks.status -contains 'COMPLETED') { 'failed' }
        elseif (($now - ([datetime]$commit.committedDate).ToUniversalTime()).TotalHours -lt 12) { 'running' }
        else { 'none' }
        [pscustomobject]@{
            Title = $pull.title; Link = $pull.url; Branch = $pull.headRefName; Opened = ([datetime]$pull.createdAt).ToUniversalTime(); Test = $test
        }
    }
}

function Send-ReminderCard {
    <#
    .SYNOPSIS
    One card for all updates that wait for approval. Returns the same as plain text, for the log.

    .PARAMETER Url
    The Teams address. Without one, nothing is sent.

    .PARAMETER Update
    The updates (Get-WaitingUpdate).

    .PARAMETER IsTested
    The test has just ended, so say how, instead of how long the update has been waiting.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowEmptyString()]
        [string]$Url = '',

        [Parameter(Mandatory)]
        [object[]]$Update,

        [Parameter(Mandatory)]
        [string]$TimeZone,

        [switch]$IsTested
    )

    # Days as people count them: Friday to Monday is three, whatever the time of day.
    $zone = [TimeZoneInfo]::FindSystemTimeZoneById($TimeZone)
    $today = [TimeZoneInfo]::ConvertTimeFromUtc((& $script:Transport.Now), $zone).Date
    $lines = foreach ($item in $Update) {
        $days = ($today - [TimeZoneInfo]::ConvertTimeFromUtc($item.Opened, $zone).Date).Days
        $time = if ($days -gt 0) { "for $(Format-Count $days 'day')" } else { 'since today' }
        $state = switch ($item.Test) {
            'passed' { if ($IsTested) { 'passed its test and is ready for your approval.' } else { "has been waiting for your approval $time." } }
            'failed' { if ($IsTested) { 'failed its test. Have a look before you decide.' } else { "failed its test and has been waiting for you $time." } }
            default { "has been waiting $time, and its test never finished." }
        }
        "$($item.Title) $state"
        $line = @{ text = "**[$($item.Title)]($($item.Link))** $state" }
        if ($item.Test -ne 'passed') { $line.color = 'Attention' }
        $line
    }

    $lines | Where-Object { $_ -is [string] }
    if ($Url) {
        $more = @{ Button = 'Open pull request'; ButtonUrl = $Update[0].Link }
        if ($Update.Count -gt 1) {
            $more = @{ Button = 'Open pull requests'; ButtonUrl = $Update[0].Link -replace 'pull/\d+$', 'pulls' }
        }
        $hint = @{ text = 'Merge a pull request to approve the update. Close it to skip the version.'; isSubtle = $true }
        Send-Card -Url $Url -Title 'App updates' -Line (@($lines | Where-Object { $_ -is [hashtable] }) + $hint) @more
    }
}
