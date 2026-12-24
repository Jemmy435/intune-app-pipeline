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
    All released versions of a package. Previews (anything with letters) are left out.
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
    $names -match '^\d+(\.\d+)*$'
}

function Get-WingetManifest {
    <#
    .SYNOPSIS
    Reads one version's installer details, when it came out, and the link to its release notes if there is one.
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
    $date = [datetime]::MinValue
    $isKnown = [datetime]::TryParse("$($manifest.ReleaseDate)", [cultureinfo]::InvariantCulture, 'AssumeUniversal, AdjustToUniversal', [ref]$date)
    $manifest | Add-Member -Force -PassThru -NotePropertyMembers @{ ReleaseNotesUrl = $notes; Released = if ($isKnown) { $date } else { $null } }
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
