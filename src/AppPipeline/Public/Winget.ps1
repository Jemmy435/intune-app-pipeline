function Initialize-WingetCopy {
    <#
    .SYNOPSIS
    Gets winget's public app list from GitHub, without its millions of files: git fetches only what is read later.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )

    if (-not (Test-Path -Path $Path)) {
        git clone --quiet --depth 1 --filter=tree:0 --no-checkout https://github.com/microsoft/winget-pkgs $Path
        if ($LASTEXITCODE) {
            throw "Couldn't read winget's app list (git ended with $LASTEXITCODE)."
        }
    }
}

function Get-WingetFolder {
    # 7zip.7zip -> manifests/7/7zip/7zip
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [string]$Id
    )

    'manifests/{0}/{1}' -f $Id.Substring(0, 1).ToLowerInvariant(), $Id.Replace('.', '/')
}

function Get-WingetVersion {
    <#
    .SYNOPSIS
    All released versions of a package, newest first. Previews (anything with letters) are left out.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [string]$Id,

        [Parameter(Mandatory)]
        [string]$Path
    )

    $names = @(git -C $Path ls-tree --name-only "HEAD:$(Get-WingetFolder -Id $Id)" 2>$null)
    if ($LASTEXITCODE) {
        throw "winget has no package with the ID $Id."
    }
    $versions = [System.Collections.Generic.List[string]]::new()
    foreach ($name in $names) {
        if ($name -match '^\d+(\.\d+)*$') {
            $versions.Add($name)
        }
    }
    $versions.Sort([Comparison[string]] { param($a, $b) Compare-AppVersion -Left $b -Right $a })
    $versions
}

function Get-WingetManifest {
    <#
    .SYNOPSIS
    Reads one version's installer details, and its release notes link if there is one.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Id,

        [Parameter(Mandatory)]
        [string]$Version,

        [Parameter(Mandatory)]
        [string]$Path
    )

    $folder = "$(Get-WingetFolder -Id $Id)/$Version"
    $yaml = git -C $Path show "HEAD:$folder/$Id.installer.yaml" 2>$null
    if ($LASTEXITCODE) {
        throw "winget's entry for $Id $Version has no installer file."
    }
    # yq is part of GitHub's Ubuntu machines, so there's no YAML module to install and trust.
    $manifest = ($yaml -join "`n") | yq -o=json '.' | ConvertFrom-Json -Depth 20

    $notes = ''
    foreach ($name in @(git -C $Path ls-tree --name-only "HEAD:$folder" 2>$null) -match '\.locale\.') {
        $line = @(git -C $Path show "HEAD:$folder/$name" 2>$null) -match '^ReleaseNotesUrl:\s*https://' | Select-Object -First 1
        if ($line -and (-not $notes -or $name -match 'en-US')) {
            $notes = ($line -replace '^ReleaseNotesUrl:\s*', '').Trim(' ', '"', "'")
        }
    }
    $manifest | Add-Member -NotePropertyName ReleaseNotesUrl -NotePropertyValue $notes -Force -PassThru
}

function Select-WingetInstaller {
    <#
    .SYNOPSIS
    Picks the 64-bit installer of the wanted type that installs for the whole laptop.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object]$Manifest,

        [Parameter(Mandatory)]
        [string]$Type
    )

    foreach ($installer in $Manifest.Installers) {
        # Details that count for all installers are written once, at the top of the manifest.
        $detail = {
            param($Name)
            if ($installer.PSObject.Properties[$Name]) { $installer.$Name } else { $Manifest.$Name }
        }
        $scope = & $detail 'Scope'
        if ($installer.Architecture -ne 'x64' -or (& $detail 'InstallerType') -ne $Type -or ($scope -and $scope -ne 'machine')) {
            continue
        }
        # Only filled in when Windows shows another version than winget does.
        $shown = @(& $detail 'AppsAndFeaturesEntries').DisplayVersion | Where-Object { $_ -is [string] -and $_ -match '^\d' } | Select-Object -First 1
        return [pscustomobject]@{
            Url          = [string]$installer.InstallerUrl
            Sha256       = ([string]$installer.InstallerSha256).ToUpperInvariant()
            ShownVersion = $shown
        }
    }
}

function Find-AppUpdate {
    <#
    .SYNOPSIS
    Looks for a newer version of one app and says what it found, in words, whether or not there is one.

    .OUTPUTS
    An object with App, Found, Version, Released, Installer, ReleaseNotes, Reason and Problem.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object]$App,

        [Parameter(Mandatory)]
        [string]$Path,

        # Only take versions that have been out for this many days: bad releases are usually withdrawn within a few.
        [int]$WaitAfterRelease = 0,

        # When this app's version last changed in Git.
        [AllowNull()]
        [Nullable[datetime]]$LastChange
    )

    $now = & $script:Transport.Now
    $result = [pscustomobject]@{
        App = $App; Found = $false; Version = $null; Released = $null; Installer = $null; ReleaseNotes = ''; Reason = ''; Problem = $false
    }

    if ($App.daysBetweenUpdates -and $LastChange -and ($now - $LastChange).TotalDays -lt $App.daysBetweenUpdates) {
        $result.Reason = "updated less than $($App.daysBetweenUpdates) days ago"
        return $result
    }

    $newer = @(Get-WingetVersion -Id $App.winget -Path $Path | Where-Object {
            (-not $App.track -or $_.StartsWith($App.track)) -and (Compare-AppVersion -Left $_ -Right $App.version) -gt 0
        })
    if (-not $newer) {
        $result.Reason = 'up to date'
        return $result
    }

    foreach ($version in $newer) {
        $manifest = Get-WingetManifest -Id $App.winget -Version $version -Path $Path
        $released = [datetime]::MinValue
        $known = [datetime]::TryParse("$($manifest.ReleaseDate)", [cultureinfo]::InvariantCulture, 'AssumeUniversal, AdjustToUniversal', [ref]$released)
        if ($known -and ($now - $released).TotalDays -lt $WaitAfterRelease) {
            $result.Reason = "$version is less than $WaitAfterRelease days old"
            continue
        }

        $installer = Select-WingetInstaller -Manifest $manifest -Type $App.installer.type
        $result.Version = $version
        $result.Released = if ($known) { $released } else { $null }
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
            $result.ReleaseNotes = $manifest.ReleaseNotesUrl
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
