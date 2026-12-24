function Find-AppUpdate {
    <#
    .SYNOPSIS
    Looks for a newer version of one app and says what it found, in words, whether or not there is one.

    .PARAMETER Path
    The copy of winget's list (Initialize-WingetCopy). Apps for Macs don't need it.

    .OUTPUTS
    An object with App, Found, Version, Released, Installer, ReleaseNotes, Reason and Problem.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object]$App,

        [string]$Path,

        # Only take versions that have been out for this many days: bad releases are usually withdrawn within a few.
        [int]$WaitAfterRelease = 0,

        # When this app's version last changed in Git.
        [AllowNull()]
        [Nullable[datetime]]$LastChange
    )

    $onMac = $App.platform -eq 'mac'
    $now = & $script:Transport.Now
    $result = [pscustomobject]@{
        App = $App; Found = $false; Version = $null; Released = $null; Installer = $null; ReleaseNotes = ''; Reason = ''; Problem = $false
    }

    if ($App.daysBetweenUpdates -and $LastChange -and ($now - $LastChange).TotalDays -lt $App.daysBetweenUpdates) {
        $result.Reason = "updated less than $($App.daysBetweenUpdates) days ago"
        return $result
    }

    $dates = if ($onMac) { Get-HomebrewVersion -Id $App.homebrew }
    $versions = if ($onMac) { $dates.Keys } else { Get-WingetVersion -Id $App.winget -Path $Path }
    $newer = [System.Collections.Generic.List[string]]::new()
    foreach ($version in $versions) {
        if ((-not $App.track -or $version.StartsWith($App.track)) -and (Compare-AppVersion -Left $version -Right $App.version) -gt 0) {
            $newer.Add($version)
        }
    }
    if (-not $newer.Count) {
        $result.Reason = 'up to date'
        return $result
    }
    $newer.Sort([Comparison[string]] { param($a, $b) Compare-AppVersion -Left $b -Right $a })

    foreach ($version in $newer) {
        $manifest = if (-not $onMac) { Get-WingetManifest -Id $App.winget -Version $version -Path $Path }
        $released = if ($onMac) { $dates[$version] } else { $manifest.Released }
        if ($released -and ($now - $released).TotalDays -lt $WaitAfterRelease) {
            $result.Reason = "$version is less than $WaitAfterRelease days old"
            continue
        }

        $installer = if ($onMac) { Get-MacInstaller -App $App -Version $version } else { Select-WingetInstaller -Manifest $manifest -Type $App.installer.type }
        $result.Version = $version
        $result.Released = $released
        if (-not $installer) {
            $result.Problem = $true
            $result.Reason = "$version has no 64-bit $($App.installer.type) installer for the whole laptop"
        }
        elseif (-not $installer.Url.StartsWith($App.installer.from, [StringComparison]::Ordinal)) {
            $result.Problem = $true
            $result.Reason = "$version comes from another address ($($installer.Url)). Find out why before you change installer.from"
        }
        else {
            $result.Found = $true
            $result.Installer = $installer
            $result.ReleaseNotes = if ($onMac) { "$($App.releaseNotes)".Replace($App.version, $version) } else { $manifest.ReleaseNotesUrl }
            $result.Reason = "$version is available"
        }
        return $result
    }
    $result
}

function Edit-AppVersion {
    <#
    .SYNOPSIS
    Puts a found update into the app definition. Switches, publisher and rules stay as people wrote them.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object]$Update
    )

    $app = $Update.App
    $app.version = $Update.Version
    $app.installer.url = $Update.Installer.Url
    $app.installer.sha256 = $Update.Installer.Sha256
    $app.installed.version = if ($Update.Installer.ShownVersion) { $Update.Installer.ShownVersion } else { $Update.Version }
    if ($Update.ReleaseNotes) {
        $app | Add-Member -NotePropertyName releaseNotes -NotePropertyValue $Update.ReleaseNotes -Force
    }
    $app
}
