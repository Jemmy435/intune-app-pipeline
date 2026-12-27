# The app files: the approved software list. A mistake in one has to be refused before it reaches Intune.

BeforeAll {
    Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath '../src/AppPipeline/AppPipeline.psd1') -Force
    Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath 'FakeIntune.psm1') -Force
}

# These are the only tests about apps/ and config.json as they are here. They hold for any list. All others bring their own.
Describe 'The approved apps in this repository' {
    BeforeAll { $apps = Join-Path -Path $PSScriptRoot -ChildPath '../apps' }

    It 'are all valid' {
        @(Get-AppDefinition -Path $apps).Count -gt 0 | Should -BeTrue
    }

    It 'come from the vendor over a fixed address, and say who signed them' {
        foreach ($app in Get-AppDefinition -Path $apps) {
            $app.installer.url.StartsWith($app.installer.from) | Should -BeTrue
            $app.installer.PSObject.Properties.Name -contains 'signedBy' | Should -BeTrue
        }
    }

    It 'are written the way the daily job writes them, so pull requests only show real changes' {
        foreach ($app in Get-AppDefinition -Path $apps) {
            Save-AppDefinition -App $app -Path $TestDrive
            [System.IO.File]::ReadAllText("$TestDrive/$($app.Key).json") | Should -Be ([System.IO.File]::ReadAllText("$apps/$($app.Key).json") -replace "`r`n", "`n")
        }
    }

    It 'can all be planned, with the rules in config.json' {
        $null = New-FakeIntune
        $null = New-TestConfig
        $env:GITHUB_STEP_SUMMARY = "$TestDrive/summary.md"
        $plan = & (Join-Path -Path $PSScriptRoot -ChildPath '../scripts/Deploy.ps1') -DryRun | Out-String
        Remove-Item -Path Env:GITHUB_STEP_SUMMARY
        foreach ($app in Get-AppDefinition -Path $apps) {
            $plan | Should -Match ([regex]::Escape("| $($app.name) $($app.version) | Pilot started | approved in Git |"))
        }
    }

    It 'have limits in config.json that make sense' {
        $env:PILOT_GROUP_ID = [guid]::NewGuid()
        $env:EVERYONE_GROUP_ID = 'allDevices'
        $config = Get-PipelineConfig -Path (Join-Path -Path $PSScriptRoot -ChildPath '../config.json')
        $config.pilot.days -ge 1 -and $config.pilot.minInstalls -ge 1 -and $config.pilot.minInstallsMac -ge 1 -and $config.pilot.stopAtFailures -ge 1 | Should -BeTrue
        $config.pilot.askAfterDays -gt $config.pilot.days | Should -BeTrue
        foreach ($day in $config.promoteOn) { [Enum]::GetNames([DayOfWeek]) -ccontains $day | Should -BeTrue }
        [TimeZoneInfo]::FindSystemTimeZoneById($config.timeZone) | Should -Not -BeNullOrEmpty
    }
}

Describe 'A mistake in an app file' {
    BeforeEach {
        $folder = New-TestAppFolder -Key '7zip'
        $app = Get-Content -Path "$folder/7zip.json" -Raw | ConvertFrom-Json -AsHashtable
    }
    AfterEach { Remove-Item -Path $folder -Recurse -Force }

    It 'is refused: <What>' -TestCases @(
        @{ What = 'no signer decision'; Change = { $app.installer.Remove('signedBy') }; Message = '*7zip.json doesn''t fit app.schema.json*' }
        @{ What = 'an unknown field'; Change = { $app.instaler = 'x' }; Message = '*doesn''t fit app.schema.json*' }
        @{ What = 'no owner'; Change = { $app.Remove('owner') }; Message = '*doesn''t fit app.schema.json*' }
        @{ What = 'a download without https'; Change = { $app.installer.url = 'http://github.com/x' }; Message = '*doesn''t fit app.schema.json*' }
        @{ What = 'a cut-off hash'; Change = { $app.installer.sha256 = 'ABC' }; Message = '*doesn''t fit app.schema.json*' }
        @{ What = 'a download from somewhere else'; Change = { $app.installer.url = 'https://github.com/someone/7zip/releases/download/7z.exe' }; Message = '*doesn''t start with installer.from*' }
        @{ What = 'an origin that covers all of GitHub'; Change = { $app.installer.from = 'https://github.com/ip7z' }; Message = '*needs the owner, the repository*' }
        @{ What = 'a broken name pattern'; Change = { $app.installed.name = '7-Zip (' }; Message = '*isn''t a valid regular expression*' }
        @{ What = 'no platform'; Change = { $app.Remove('platform') }; Message = '*doesn''t fit app.schema.json*' }
        @{ What = 'a Mac package for Windows'; Change = { $app.installer.type = 'pkg' }; Message = '*doesn''t fit app.schema.json*' }
        @{ What = 'no name in Windows'' list'; Change = { $app.installed.Remove('name') }; Message = '*doesn''t fit app.schema.json*' }
        @{ What = 'no silent switches'; Change = { $app.installer.Remove('arguments') }; Message = '*doesn''t fit app.schema.json*' }
        @{ What = 'push as a text'; Change = { $app.push = 'yes' }; Message = '*doesn''t fit app.schema.json*' }
    ) {
        param($Change, $Message)
        . $Change
        $app | ConvertTo-Json -Depth 5 | Set-Content -Path "$folder/7zip.json"
        { Get-AppDefinition -Path $folder } | Should -Throw -ExpectedMessage $Message
    }

    It 'is refused for a Mac: <What>' -TestCases @(
        @{ What = 'winget instead of Homebrew'; Change = { $mac.Remove('homebrew'); $mac.winget = 'GitHub.cli' } }
        @{ What = 'a wrong place at Homebrew'; Change = { $mac.homebrew = 'gh' } }
        @{ What = 'no ID'; Change = { $mac.installed.Remove('id') } }
        @{ What = 'another type than a package'; Change = { $mac.installer.type = 'exe' } }
        @{ What = 'switches, which a package doesn''t have'; Change = { $mac.installer.arguments = '/S' } }
        @{ What = 'closing the app, which only works on Windows'; Change = { $mac.whenRunning = 'close' } }
        @{ What = 'pushing it to everyone, which only works on Windows'; Change = { $mac.push = $true } }
        @{ What = 'removing a 32-bit copy, which only Windows has'; Change = { $mac.remove32Bit = $true } }
        @{ What = 'an address that the search can''t follow'; Change = { $mac.installer.url = 'https://github.com/cli/cli/releases/download/latest/gh.pkg' }; Message = '*installer.url has to contain the version*' }
    ) {
        param($Change, $Message = '*doesn''t fit app.schema.json*')
        $macs = New-TestAppFolder -Key 'github-cli-mac'
        try {
            $mac = Get-Content -Path "$macs/github-cli-mac.json" -Raw | ConvertFrom-Json -AsHashtable
            (Get-AppDefinition -Path $macs).platform | Should -Be 'mac'
            . $Change
            $mac | ConvertTo-Json -Depth 5 | Set-Content -Path "$macs/github-cli-mac.json"
            { Get-AppDefinition -Path $macs } | Should -Throw -ExpectedMessage $Message
        }
        finally { Remove-Item -Path $macs -Recurse -Force }
    }

    It 'is refused: two apps with the same name, because Company Portal shows only one of them' {
        $app | ConvertTo-Json -Depth 5 | Set-Content -Path "$folder/7zip-old.json"
        { Get-AppDefinition -Path $folder } | Should -Throw -ExpectedMessage 'apps/7zip.json and apps/7zip-old.json have the same name.*'
    }

    It 'is refused: a file name that would not work as a branch name' {
        Rename-Item -Path "$folder/7zip.json" -NewName '7 Zip.json'
        { Get-AppDefinition -Path $folder } | Should -Throw -ExpectedMessage '*lowercase letters*'
    }

    It 'is refused: asking for an app that is not there' {
        { Get-AppDefinition -Path $folder -Name 'chrome' } | Should -Throw -ExpectedMessage 'There is no apps/chrome.json.'
    }
}

Describe 'The groups' {
    AfterAll { $env:EVERYONE_GROUP_ID = 'allDevices' }

    It 'must be IDs, not names' {
        $env:PILOT_GROUP_ID = 'Pilot laptops'
        { Get-PipelineConfig -Path (Join-Path -Path $PSScriptRoot -ChildPath 'fixtures/config.json') } | Should -Throw -ExpectedMessage 'PILOT_GROUP_ID has to be the ID of an Entra group.'
        $env:PILOT_GROUP_ID = 'allDevices'
        { Get-PipelineConfig -Path (Join-Path -Path $PSScriptRoot -ChildPath 'fixtures/config.json') } | Should -Throw -ExpectedMessage 'PILOT_GROUP_ID has to be the ID of an Entra group.'
        $env:PILOT_GROUP_ID = [guid]::NewGuid()
        $env:EVERYONE_GROUP_ID = ''
        { Get-PipelineConfig -Path (Join-Path -Path $PSScriptRoot -ChildPath 'fixtures/config.json') } | Should -Throw -ExpectedMessage 'EVERYONE_GROUP_ID has to be the ID of an Entra group, allDevices or allUsers.'
    }
}
