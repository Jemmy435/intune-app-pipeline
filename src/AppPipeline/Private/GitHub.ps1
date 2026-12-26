function Get-CommitProblem {
    <#
    .SYNOPSIS
    Asks GitHub which pull request each commit came from, and says what was wrong. Commits that are fine aren't in the answer.

    .DESCRIPTION
    Uses GraphQL, because it answers for 50 commits at once. The REST API needs three requests for each of them.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [string[]]$Commit,

        [Parameter(Mandatory)]
        [string]$Repository,

        [Parameter(Mandatory)]
        [string]$Token
    )

    $web = "$(if ($env:GITHUB_SERVER_URL) { $env:GITHUB_SERVER_URL } else { 'https://github.com' })/$Repository"
    $pulls = @{}
    $waiting = @($Commit)
    for ($attempt = 1; $waiting.Count -and $attempt -le 6; $attempt++) {
        if ($attempt -gt 1) {
            # Right after a merge, GitHub may need a moment to connect the commit with its pull request.
            & $script:Transport.Sleep 10
        }
        for ($start = 0; $start -lt $waiting.Count; $start += 50) {
            $batch = @($waiting | Select-Object -Skip $start -First 50)
            $answer = Read-CommitOrigin -Commit $batch -Repository $Repository -Token $Token
            for ($i = 0; $i -lt $batch.Count; $i++) {
                $pulls[$batch[$i]] = $answer."c$i".associatedPullRequests.nodes | Where-Object { $_.merged -and $_.baseRefName -eq 'main' } | Select-Object -First 1
            }
        }
        $waiting = @($waiting | Where-Object { -not $pulls[$_] })
    }

    $problems = @{}
    foreach ($id in $Commit) {
        $pull = $pulls[$id]
        if (-not $pull) {
            $problems[$id] = "[$($id.Substring(0, 7))]($web/commit/$id) didn't come from a merged pull request."
            continue
        }

        $name = "[Pull request $($pull.number)]($web/pull/$($pull.number))"
        $checks = @($pull.commits.nodes.commit.checkSuites.nodes | Where-Object { $_.app.slug -eq 'github-actions' } | ForEach-Object { $_.checkRuns.nodes })
        if ($pull.mergedBy.__typename -ne 'User') {
            $problems[$id] = "$name wasn't merged by a person."
        }
        elseif ($checks.conclusion -contains 'SUCCESS') {
            continue
        }
        elseif (-not $checks) {
            $problems[$id] = "$name was merged without any checks."
        }
        elseif ($checks.status -ne 'COMPLETED') {
            $problems[$id] = "$name was merged while its checks are still running. Start this job again when they're green."
        }
        else {
            $problems[$id] = "$name was merged, but its checks aren't green."
        }
    }
    $problems
}

function Read-CommitOrigin {
    <#
    .SYNOPSIS
    The merged pull request of each commit, who merged it, and how its last checks ended. The answer has c0 for the first
    commit, c1 for the second, and so on.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateCount(1, 50)]
        [string[]]$Commit,

        [Parameter(Mandatory)]
        [string]$Repository,

        [Parameter(Mandatory)]
        [string]$Token
    )

    $lines = for ($i = 0; $i -lt $Commit.Count; $i++) {
        "c$($i): object(oid: `"$($Commit[$i])`") { ...origin }"
    }
    $query = @"
query(`$owner: String!, `$name: String!) {
  repository(owner: `$owner, name: `$name) {
    $($lines -join "`n    ")
  }
}
fragment origin on Commit {
  associatedPullRequests(first: 3) { nodes {
    number merged baseRefName mergedBy { __typename }
    commits(last: 1) { nodes { commit {
      checkSuites(last: 10, filterBy: { checkName: "All checks" }) { nodes {
        app { slug }
        checkRuns(first: 1, filterBy: { checkName: "All checks", checkType: LATEST }) { nodes { status conclusion } }
      } }
    } } }
  } }
}
"@
    Invoke-GitHubQuery -Query $query -Repository $Repository -Token $Token -Question 'where the commits on main came from'
}

function Invoke-GitHubQuery {
    <#
    .SYNOPSIS
    Asks GitHub's GraphQL API about one repository. The query gets its owner and name as variables.

    .PARAMETER Question
    What it is about, for the error message: "GitHub didn't say ...".
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Query,

        [Parameter(Mandatory)]
        [string]$Repository,

        [Parameter(Mandatory)]
        [string]$Token,

        [Parameter(Mandatory)]
        [string]$Question
    )

    $owner, $name = $Repository -split '/', 2
    $body = @{ query = $Query; variables = @{ owner = $owner; name = $name } } | ConvertTo-Json -Compress
    $uri = if ($env:GITHUB_GRAPHQL_URL) { $env:GITHUB_GRAPHQL_URL } else { 'https://api.github.com/graphql' }
    $answer = (Invoke-PipelineRequest -Method Post -Uri $uri -Label 'Asking GitHub about pull requests' -Headers @{ Authorization = "Bearer $Token" } -Body $body).Body
    if ($answer.errors -or -not $answer.data.repository) {
        # GraphQL reports errors with HTTP 200.
        throw "GitHub didn't say ${Question}: $(@($answer.errors.message)[0])"
    }
    $answer.data.repository
}
