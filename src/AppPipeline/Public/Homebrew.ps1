function Get-HomebrewVersion {
    <#
    .SYNOPSIS
    The versions of an app that Homebrew has had, as a table with the date that each of them came out. Without previews.

    .DESCRIPTION
    Homebrew's own list only has the current version. For an app with a release every day, that one is always too new to
    take. Homebrew's history on GitHub has them all: each new version is a commit with the title "<name> <version>".

    .PARAMETER Id
    formula/<name> or cask/<name>.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory)]
        [string]$Id
    )

    $kind, $name = $Id -split '/'
    $repository, $folder = if ($kind -eq 'cask') { 'homebrew-cask', 'Casks' } else { 'homebrew-core', 'Formula' }
    # gh -> Formula/g/gh.rb. Only libraries share a folder.
    $letter = if ($kind -eq 'formula' -and $name.StartsWith('lib')) { 'lib' } else { $name.Substring(0, 1) }
    $request = @{
        Method = 'Get'
        Uri    = "https://api.github.com/repos/Homebrew/$repository/commits?per_page=50&path=$([uri]::EscapeDataString("$folder/$letter/$name.rb"))"
        Label  = 'Reading Homebrew''s history'
    }
    if ($env:GH_TOKEN) {
        # Without a token, GitHub answers only 60 questions an hour.
        $request.Headers = @{ Authorization = "Bearer $env:GH_TOKEN" }
    }
    $commits = @((Invoke-PipelineRequest @request).Body | Where-Object { $_ })
    if (-not $commits) {
        throw "Homebrew has no $kind with the name $name."
    }

    $versions = [ordered]@{}
    foreach ($item in $commits.commit) {
        # The newest commit comes first. If a version came twice, its last date counts.
        if (($item.message -split "`n")[0] -match "^$([regex]::Escape($name)) (\d+(\.\d+)*)$" -and -not $versions.Contains($Matches[1])) {
            $versions[$Matches[1]] = ([datetime]$item.committer.date).ToUniversalTime()
        }
    }
    $versions
}

function Get-MacInstaller {
    <#
    .SYNOPSIS
    Downloads another version from the address of the approved one, and works out its hash and the version it shows.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object]$App,

        [Parameter(Mandatory)]
        [string]$Version
    )

    $url = $App.installer.url.Replace($App.version, $Version)
    $file = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath "$($App.Key)-$Version.pkg"
    try {
        try {
            & $script:Transport.Download $url $file
        }
        catch {
            throw "$Version isn't at $url ($($_.Exception.Message))"
        }
        $parts = (Read-MacPackage -Path $file).Parts
        $match = $parts | Where-Object Id -eq $App.installed.id | Select-Object -First 1
        if (-not $match) {
            throw "$Version contains $($parts.Id -join ', ') and not $($App.installed.id). Find out why before you change installed.id"
        }
        [pscustomobject]@{ Url = $url; Sha256 = (Get-FileHash -Path $file -Algorithm SHA256).Hash; ShownVersion = $match.Version }
    }
    finally {
        Remove-Item -Path $file -Force -ErrorAction SilentlyContinue
    }
}
