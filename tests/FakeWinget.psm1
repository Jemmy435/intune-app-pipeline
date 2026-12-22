# A small copy of winget's public repository, with made-up apps, as a real git repository.

function New-FakeWinget {
    param([Parameter(Mandatory)][string]$Path)

    $null = New-Item -Path $Path -ItemType Directory -Force
    git -C $Path init --quiet --initial-branch main
    git -C $Path config user.name 'test'
    git -C $Path config user.email 'test@example.com'
}

function Add-FakeWingetVersion {
    # One version of an app, in the layout and the words of the real repository.
    param(
        [Parameter(Mandatory)][string]$Path,
        [string]$Key = '7zip',
        [Parameter(Mandatory)][string]$Version,
        [string]$Released = '2026-12-01',
        [string]$Url = "https://vendor.example/$Key/$Version/x64.exe",
        [string]$Type = 'exe',
        [string]$Scope = 'machine',
        [string]$Architecture = 'x64',
        [string]$Shown = ''
    )

    $folder = "$Path/manifests/$($Key.Substring(0, 1))/$Key/$Key/$Version"
    $null = New-Item -Path $folder -ItemType Directory -Force
    @(
        "PackageIdentifier: $Key.$Key"
        "PackageVersion: `"$Version`""
        "InstallerType: $Type"
        "Scope: $Scope"
        "ReleaseDate: $Released"
        'Installers:'
        '- Architecture: x86'
        "  InstallerUrl: https://vendor.example/$Key/$Version/x86.exe"
        "  InstallerSha256: $('A' * 64)"
        "- Architecture: $Architecture"
        "  InstallerUrl: $Url"
        "  InstallerSha256: $('b' * 64)"
        if ($Shown) { '  AppsAndFeaturesEntries:'; "  - DisplayVersion: `"$Shown`"" }
        'ManifestType: installer'
    ) | Set-Content -Path "$folder/$Key.$Key.installer.yaml"
    @(
        "PackageIdentifier: $Key.$Key"
        "ReleaseNotesUrl: https://vendor.example/$Key/notes/$Version"
        'ManifestType: defaultLocale'
    ) | Set-Content -Path "$folder/$Key.$Key.locale.en-US.yaml"
    git -C $Path add --all
    git -C $Path commit --quiet --message "$Key $Version"
}

Export-ModuleMember -Function *
