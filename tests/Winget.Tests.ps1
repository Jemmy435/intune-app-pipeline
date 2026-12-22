# Finding newer versions in winget's public repository.

BeforeAll {
    Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath '../src/AppPipeline/AppPipeline.psd1') -Force
    Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath 'FakeIntune.psm1') -Force
    Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath 'FakeWinget.psm1') -Force
}

Describe 'Find-AppUpdate' {
    BeforeEach {
        $fake = New-FakeIntune # for its clock: 21 December 2026
        $winget = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath "winget-$([guid]::NewGuid().ToString('N'))"
        New-FakeWinget -Path $winget
        Add-FakeWingetVersion -Path $winget -Version '26.05' -Released '2026-10-01'
        $app = New-TestApp -Version '26.05'
    }
    AfterEach { Remove-Item -Path $winget -Recurse -Force }

    It 'says so when the app is up to date' {
        $update = Find-AppUpdate -App $app -Path $winget
        $update.Found | Should -BeFalse
        $update.Problem | Should -BeFalse
        $update.Reason | Should -Be 'up to date'
    }

    It 'takes the newest version, compares numbers as numbers, and leaves out previews' {
        foreach ($version in '26.9', '26.10', '27.0-beta1') { Add-FakeWingetVersion -Path $winget -Version $version }
        $update = Find-AppUpdate -App $app -Path $winget
        $update.Version | Should -Be '26.10'
        $update.Installer.Url | Should -Be 'https://vendor.example/7zip/26.10/x64.exe'
        $update.Installer.Sha256 | Should -Be ('B' * 64)
        $update.ReleaseNotes | Should -Be 'https://vendor.example/7zip/notes/26.10'
    }

    It 'waits a few days after a release, and takes the one before in the meantime' {
        Add-FakeWingetVersion -Path $winget -Version '26.06' -Released '2026-12-10'
        Add-FakeWingetVersion -Path $winget -Version '26.07' -Released '2026-12-20'
        (Find-AppUpdate -App $app -Path $winget -WaitAfterRelease 3).Version | Should -Be '26.06'
        $app.version = '26.06'
        $update = Find-AppUpdate -App $app -Path $winget -WaitAfterRelease 3
        $update.Found | Should -BeFalse
        $update.Reason | Should -Be '26.07 is less than 3 days old'
    }

    It 'can stay on one major version' {
        Add-FakeWingetVersion -Path $winget -Version '26.06'
        Add-FakeWingetVersion -Path $winget -Version '27.00'
        $app | Add-Member -NotePropertyName track -NotePropertyValue '26.'
        (Find-AppUpdate -App $app -Path $winget).Version | Should -Be '26.06'
    }

    It 'can leave more time between updates' {
        Add-FakeWingetVersion -Path $winget -Version '26.06'
        $app | Add-Member -NotePropertyName daysBetweenUpdates -NotePropertyValue 30
        (Find-AppUpdate -App $app -Path $winget -LastChange $fake.Now.AddDays(-29)).Reason | Should -Be 'updated less than 30 days ago'
        (Find-AppUpdate -App $app -Path $winget -LastChange $fake.Now.AddDays(-31)).Version | Should -Be '26.06'
    }

    It 'raises the alarm when the download comes from another address' {
        Add-FakeWingetVersion -Path $winget -Version '26.06' -Url 'https://mirror.example/7zip/26.06/x64.exe'
        $update = Find-AppUpdate -App $app -Path $winget
        $update.Found | Should -BeFalse
        $update.Problem | Should -BeTrue
        $update.Reason | Should -Match 'comes from another address \(https://mirror\.example/'
    }

    It 'raises the alarm when there is no installer for the whole laptop: <What>' -TestCases @(
        @{ What = 'only for one user'; Change = @{ Scope = 'user' } }
        @{ What = 'another type'; Change = @{ Type = 'msi' } }
        @{ What = 'only ARM'; Change = @{ Architecture = 'arm64' } }
    ) {
        param($Change)
        Add-FakeWingetVersion -Path $winget -Version '26.06' @Change
        $update = Find-AppUpdate -App $app -Path $winget
        $update.Problem | Should -BeTrue
        $update.Reason | Should -Be '26.06 has no 64-bit exe installer for the whole laptop'
    }

    It 'fails for a package that winget does not have' {
        $app.winget = 'Nobody.Nothing'
        { Find-AppUpdate -App $app -Path $winget } | Should -Throw -ExpectedMessage 'winget has no package with the ID Nobody.Nothing.'
    }

    It 'writes the version that Windows will show, when winget knows it' {
        Add-FakeWingetVersion -Path $winget -Version '26.06' -Shown '26.06.00.0'
        $new = Edit-AppVersion -Update (Find-AppUpdate -App $app -Path $winget)
        $new.version | Should -Be '26.06'
        $new.installed.version | Should -Be '26.06.00.0'
        $new.installer.arguments | Should -Be '/S'
    }
}
