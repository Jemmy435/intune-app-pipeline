function Get-UnapprovedChange {
    <#
    .SYNOPSIS
    Finds what reached main without a tested pull request that a person merged.

    .DESCRIPTION
    On a paid plan GitHub stops such a change by itself. On GitHub Free it can't protect a private repository, so the
    deploy job looks back before it deploys: every commit after the approved one has to come from a merged pull request
    with green checks.

    This catches mistakes, such as a push straight to main. It can't stop someone who may write to the repository and wants
    to get around it, because that person could change this check as well.

    .PARAMETER Folder
    The repository on disk, with its history.

    .PARAMETER App
    The apps in it, by file name without .json.

    .PARAMETER Repository
    The repository on GitHub, as owner/name.

    .PARAMETER Token
    A GitHub token that may read pull requests and checks.

    .PARAMETER Since
    The approved commit: everything up to it counts as approved.

    .OUTPUTS
    An object with Everything (reasons to deploy nothing at all) and Apps (reasons to leave out an app, by its key).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Folder,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [string[]]$App,

        [Parameter(Mandatory)]
        [string]$Repository,

        [Parameter(Mandatory)]
        [string]$Token,

        [AllowEmptyString()]
        [string]$Since = ''
    )

    $result = [pscustomobject]@{ Everything = @(); Apps = @{} }
    if (-not $Since) {
        $result.Everything = @('The repository variable APPROVED_COMMIT is missing. The setup script creates it.')
        return $result
    }
    $null = git -C $Folder merge-base --is-ancestor $Since HEAD 2>&1
    if ($LASTEXITCODE) {
        $result.Everything = @("The approved commit $Since isn't part of main any more, so its history was changed.")
        return $result
    }

    # An app's own file concerns only that app. Everything else concerns them all, except documents, because they don't run.
    $shared = @('.') + @($App | ForEach-Object { ":(exclude)apps/$_.json" }) + @(':(exclude)docs', ':(exclude,glob)*.md')
    $commits = @{}
    foreach ($part in @('') + $App) {
        $files = if ($part) { "apps/$part.json" } else { $shared }
        $commits[$part] = @(git -C $Folder rev-list "$Since..HEAD" -- $files)
        if ($LASTEXITCODE) {
            throw 'Git can''t read the history of main.'
        }
    }

    $problems = Get-CommitProblem -Commit @($commits.Values | ForEach-Object { $_ } | Select-Object -Unique) -Repository $Repository -Token $Token
    foreach ($part in $commits.Keys) {
        # One pull request can have many commits, and then the reason is the same for each of them.
        $reasons = @($commits[$part] | Where-Object { $problems[$_] } | ForEach-Object { $problems[$_] } | Select-Object -Unique)
        if ($reasons -and $part) {
            $result.Apps[$part] = $reasons
        }
        elseif ($reasons) {
            $result.Everything = $reasons
        }
    }
    $result
}
