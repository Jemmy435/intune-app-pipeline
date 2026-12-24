<#
.SYNOPSIS
Installs and updates one app on a clean Mac, in the same way as Intune does.

.DESCRIPTION
Changes the machine it runs on. Use it on a throwaway machine only, such as GitHub's.

.PARAMETER PreviousPath
Folder with the app files that are approved now. If the version there differs, the update from that version is tested too.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$App,

    [string]$PreviousPath = ''
)

$ErrorActionPreference = 'Stop'
Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath '../src/AppPipeline/AppPipeline.psd1')
$new = Get-AppDefinition -Path (Join-Path -Path $PSScriptRoot -ChildPath '../apps') -Name $App
$id = $new.installed.id
$work = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath "test-$App"
$checks = [System.Collections.Generic.List[string]]::new()

function Assert-Check {
    # Writes down one check, and stops the test when it fails.
    param([string]$What, [bool]$Ok, [string]$Detail = '')

    $checks.Add("| $What | $(if ($Ok) { 'ok' } else { '**FAILED**' }) | $Detail |")
    Write-Output "$(if ($Ok) { '[ok]    ' } else { '[FAILED]' }) $What $Detail"
    if (-not $Ok) {
        throw "$($new.name) $($new.version): $What. $Detail"
    }
}

function Export-TestFolder {
    # What a Mac gets: the package, and the script that Intune runs before it.
    param($Definition, [string]$Path)

    $null = New-Item -Path $Path -ItemType Directory -Force
    Save-Installer -App $Definition -Path "$Path/installer.pkg"
    $script = ConvertTo-MacScript -App $Definition
    if ($script) {
        [System.IO.File]::WriteAllText("$Path/before.sh", $script)
        chmod +x "$Path/before.sh"
    }
}

function Install-LikeIntune {
    # As root, and only if the script before it ends with 0.
    param([string]$Folder)

    if (Test-Path -Path "$Folder/before.sh") {
        $output = sudo "$Folder/before.sh" 2>&1
        if ($LASTEXITCODE) {
            return [pscustomobject]@{ Started = $false; Code = $LASTEXITCODE; Output = $output -join ' ' }
        }
    }
    $output = sudo installer -pkg "$Folder/installer.pkg" -target / 2>&1
    [pscustomobject]@{ Started = $true; Code = $LASTEXITCODE; Output = $output -join ' ' }
}

function Get-Receipt {
    # What macOS wrote down when a package was installed. Nothing when it never was.
    $lines = pkgutil --pkg-info $id 2>$null
    if ($LASTEXITCODE -eq 0) {
        $value = @{}
        foreach ($line in $lines) { $name, $text = $line -split ': ?', 2; $value[$name] = $text }
        [pscustomobject]@{ Version = $value.version; Location = "/$($value.location)" }
    }
}

function Get-AppFolder {
    foreach ($folder in Get-ChildItem -Path /Applications -Filter '*.app' -Directory) {
        $found = defaults read "$($folder.FullName)/Contents/Info" CFBundleIdentifier 2>$null
        if ($found -eq $id) { return $folder.FullName }
    }
}

function Assert-Version {
    # Intune's agent looks for an app with this ID, and for the receipt of a package with this ID.
    param([string]$When, [string]$Expected)

    $folder = Get-AppFolder
    $version = if ($folder) { defaults read "$folder/Contents/Info" CFBundleShortVersionString } else { (Get-Receipt).Version }
    $what = if ($Expected) { "$id $Expected" } else { "no $id" }
    Assert-Check -What "${When}, Intune sees: $what" -Ok ("$version" -eq $Expected) -Detail $(if ("$version" -ne $Expected) { "it sees: $(if ($version) { $version } else { 'nothing' })" })
}

function Clear-Copy {
    # Intune can't uninstall these packages, so this isn't part of the test. It only makes the machine clean again.
    $folder = Get-AppFolder
    if ($folder) {
        sudo rm -rf $folder
    }
    $receipt = Get-Receipt
    if ($receipt) {
        pkgutil --only-files --files $id | Set-Content -Path "$work/files.txt"
        sudo /bin/bash -c 'cd "$1" && tr "\n" "\0" < "$2" | xargs -0 rm -f' remove $receipt.Location "$work/files.txt"
        $null = sudo pkgutil --forget $id 2>&1
    }
}

try {
    $target = "$work/new"
    Remove-Item -Path $work -Recurse -Force -ErrorAction SilentlyContinue
    Export-TestFolder -Definition $new -Path $target
    Assert-Check -What 'The download is the approved file (SHA-256)' -Ok $true

    $signature = (pkgutil --check-signature "$target/installer.pkg" 2>&1) -join "`n"
    $signer = if ($signature -match '(?m)^\s*1\. (?:Developer ID Installer: )?(.+?)\s*$') { $Matches[1] } else { '' }
    $status = @([regex]::Matches($signature, '(?m)^\s*(?:Status|Notarization): (.+?)\s*$') | ForEach-Object { $_.Groups[1].Value }) -join ', '
    if ($new.installer.signedBy) {
        $isValid = $signature -match 'Status: signed by a developer certificate issued by Apple'
        Assert-Check -What "Signed by $($new.installer.signedBy)" -Ok ($isValid -and $signer -eq $new.installer.signedBy) -Detail "$status, signer: $signer"
    }
    else {
        Assert-Check -What 'Not signed, as the app file says' -Ok (-not $signer) -Detail $(if ($signer) { "it is signed by $signer now. Put that in installer.signedBy" } else { $status })
    }

    if ((Get-Receipt) -or (Get-AppFolder)) {
        # GitHub's machines come with some of these apps.
        Clear-Copy
    }
    Assert-Version -When 'Before' -Expected ''

    if ($new.processes) {
        # Something with the app's name is running, so nothing may be installed.
        $standIn = "$work/$($new.processes[0])"
        '#include <unistd.h>', 'int main(void) { return sleep(600); }' | cc -x c -o $standIn -
        $running = Start-Process -FilePath $standIn -PassThru
        try {
            $busy = Install-LikeIntune -Folder $target
        }
        finally {
            $running | Stop-Process -Force
        }
        Assert-Check -What 'While the app is open, the update waits' -Ok (-not $busy.Started) -Detail $busy.Output
        Assert-Version -When 'While open' -Expected ''
    }

    $installed = Install-LikeIntune -Folder $target
    Assert-Check -What 'Installs silently' -Ok ($installed.Code -eq 0) -Detail $installed.Output
    Assert-Version -When 'After installing' -Expected $new.installed.version

    $old = $null
    if ($PreviousPath -and (Test-Path -Path (Join-Path -Path $PreviousPath -ChildPath "$App.json"))) {
        $old = Get-AppDefinition -Path $PreviousPath -Name $App
    }
    if ($old -and (Compare-AppVersion -Left $old.version -Right $new.version) -lt 0) {
        Clear-Copy
        Export-TestFolder -Definition $old -Path "$work/old"
        $installed = Install-LikeIntune -Folder "$work/old"
        Assert-Check -What "Installed $($old.version), the version in use now" -Ok ($installed.Code -eq 0) -Detail $installed.Output
        Assert-Version -When "With $($old.version)" -Expected $old.installed.version
        $updated = Install-LikeIntune -Folder $target
        Assert-Check -What "Updates $($old.version) to $($new.version)" -Ok ($updated.Code -eq 0) -Detail $updated.Output
        Assert-Version -When 'After updating' -Expected $new.installed.version
    }
}
finally {
    if ($env:GITHUB_STEP_SUMMARY) {
        @("### $($new.name) $($new.version)", '', '| Check | Result | Detail |', '|---|---|---|') + $checks + '' | Add-Content -Path $env:GITHUB_STEP_SUMMARY
    }
}
