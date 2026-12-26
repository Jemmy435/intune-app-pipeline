function Get-CommitProblem {
    <#
    .SYNOPSIS
    Asks GitHub which pull request each commit came from, and says what was wrong. Commits that are fine aren't in the answer.

    .DESCRIPTION
    Uses GraphQL, because it answers for many commits at once. The REST API needs three requests for each of them.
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
    $origin = @{
        Question = 'where the commits on main came from'
        Field    = 'associatedPullRequests(first: 3) { nodes { number merged baseRefName headRefOid mergedBy { __typename } } }'
        Size     = 50
    }
    $pulls = @{}
    $waiting = @($Commit)
    for ($attempt = 1; $waiting.Count -and $attempt -le 6; $attempt++) {
        if ($attempt -gt 1) {
            # Right after a merge, GitHub may need a moment to connect the commit with its pull request.
            & $script:Transport.Sleep 10
        }
        $answers = Read-Commit -Commit $waiting -Repository $Repository -Token $Token @origin
        foreach ($id in $waiting) {
            $pulls[$id] = $answers[$id].associatedPullRequests.nodes | Where-Object { $_.merged -and $_.baseRefName -eq 'main' } | Select-Object -First 1
        }
        $waiting = @($waiting | Where-Object { -not $pulls[$_] })
    }
    $tests = Get-TestState -Commit @($pulls.Values | Where-Object { $_ } | ForEach-Object { $_.headRefOid } | Select-Object -Unique) -Repository $Repository -Token $Token

    $problems = @{}
    foreach ($id in $Commit) {
        $pull = $pulls[$id]
        if (-not $pull) {
            $problems[$id] = "[$($id.Substring(0, 7))]($web/commit/$id) didn't come from a merged pull request."
            continue
        }

        $name = "[Pull request $($pull.number)]($web/pull/$($pull.number))"
        $test = $tests[$pull.headRefOid]
        if ($pull.mergedBy.__typename -ne 'User') {
            $problems[$id] = "$name wasn't merged by a person."
        }
        elseif ($test -eq 'passed') {
            continue
        }
        elseif ($test -eq 'none') {
            $problems[$id] = "$name was merged without any checks."
        }
        elseif ($test -eq 'running') {
            $problems[$id] = "$name was merged while its checks are still running. Start this job again when they're green."
        }
        else {
            $problems[$id] = "$name was merged, but its checks aren't green."
        }
    }
    $problems
}

function Get-TestState {
    <#
    .SYNOPSIS
    How the checks of each commit ended: passed, failed, running or none.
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

    $checks = @{
        Question = 'how the checks ended'
        # The suites have a filter by name as well, but GitHub never finds anything with it.
        Field    = 'checkSuites(last: 20) { nodes { status app { slug } checkRuns(first: 1, filterBy: { checkName: "All checks", checkType: LATEST }) { nodes { conclusion } } } }'
        # This is a lot of work for GitHub. With 50 commits it refused, with 25 it didn't.
        Size     = 10
    }
    $answers = Read-Commit -Commit $Commit -Repository $Repository -Token $Token @checks
    $states = @{}
    foreach ($id in $Commit) {
        # Every app with access to the repository has a suite here, used or not. Only GitHub Actions counts.
        $suites = @($answers[$id].checkSuites.nodes | Where-Object { $_.app.slug -eq 'github-actions' })
        $results = @($suites | ForEach-Object { $_.checkRuns.nodes.conclusion } | Where-Object { $_ })
        $states[$id] = if ($results -contains 'SUCCESS') { 'passed' }
        # "All checks" waits for the other jobs, and GitHub doesn't know it before they are done.
        elseif ($suites | Where-Object status -ne 'COMPLETED') { 'running' }
        elseif ($results) { 'failed' }
        else { 'none' }
    }
    $states
}

function Read-Commit {
    <#
    .SYNOPSIS
    Asks GitHub the same about many commits. Returns the answers by commit.

    .PARAMETER Field
    What to ask about each commit, in GraphQL.

    .PARAMETER Size
    How many commits go into one request.

    .PARAMETER Question
    As in Invoke-GitHubQuery.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [string[]]$Commit,

        [Parameter(Mandatory)]
        [string]$Field,

        [Parameter(Mandatory)]
        [int]$Size,

        [Parameter(Mandatory)]
        [string]$Repository,

        [Parameter(Mandatory)]
        [string]$Token,

        [Parameter(Mandatory)]
        [string]$Question
    )

    $answers = @{}
    for ($start = 0; $start -lt $Commit.Count; $start += $Size) {
        $batch = @($Commit | Select-Object -Skip $start -First $Size)
        # c0 is the first commit of the request, c1 the second, and so on.
        $lines = for ($i = 0; $i -lt $batch.Count; $i++) {
            "c$($i): object(oid: `"$($batch[$i])`") { ... on Commit { $Field } }"
        }
        $answer = Invoke-GitHubQuery -Field ($lines -join "`n") -Repository $Repository -Token $Token -Question $Question
        for ($i = 0; $i -lt $batch.Count; $i++) {
            $answers[$batch[$i]] = $answer."c$i"
        }
    }
    $answers
}

function Invoke-GitHubQuery {
    <#
    .SYNOPSIS
    Asks GitHub's GraphQL API about one repository.

    .PARAMETER Field
    What to ask about the repository, in GraphQL.

    .PARAMETER Question
    What it is about, for the error message: "GitHub didn't say ...".
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Field,

        [Parameter(Mandatory)]
        [string]$Repository,

        [Parameter(Mandatory)]
        [string]$Token,

        [Parameter(Mandatory)]
        [string]$Question
    )

    $owner, $name = $Repository -split '/', 2
    $query = "query(`$owner: String!, `$name: String!) { repository(owner: `$owner, name: `$name) {`n$Field`n} }"
    $body = @{ query = $query; variables = @{ owner = $owner; name = $name } } | ConvertTo-Json -Compress
    $uri = if ($env:GITHUB_GRAPHQL_URL) { $env:GITHUB_GRAPHQL_URL } else { 'https://api.github.com/graphql' }
    $answer = (Invoke-PipelineRequest -Method Post -Uri $uri -Label 'Asking GitHub about pull requests' -Headers @{ Authorization = "Bearer $Token" } -Body $body).Body
    if ($answer.errors -or -not $answer.data.repository) {
        # GraphQL reports errors with HTTP 200.
        throw "GitHub didn't say ${Question}: $(@($answer.errors.message)[0])"
    }
    $answer.data.repository
}
