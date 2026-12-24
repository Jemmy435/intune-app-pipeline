# The app files: the approved software list. A mistake in one has to be refused before it reaches Intune.

BeforeAll {
    Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath '../src/AppPipeline/AppPipeline.psd1') -Force
    $apps = Join-Path -Path $PSScriptRoot -ChildPath '../apps'
    $folder = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath "apps-$([guid]::NewGuid().ToString('N'))"
}

Describe 'The approved apps in this repository' {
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
        $null = New-Item -Path $folder -ItemType Directory -Force
        foreach ($app in Get-AppDefinition -Path $apps) {
            Save-AppDefinition -App $app -Path $folder
            [System.IO.File]::ReadAllText("$folder/$($app.Key).json") | Should -Be ([System.IO.File]::ReadAllText("$apps/$($app.Key).json") -replace "`r`n", "`n")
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
        Remove-Item -Path $folder -Recurse -Force -ErrorAction SilentlyContinue
        $null = New-Item -Path $folder -ItemType Directory -Force
        Copy-Item -Path "$apps/app.schema.json" -Destination $folder
        $app = Get-Content -Path "$apps/7zip.json" -Raw | ConvertFrom-Json -AsHashtable
    }
    AfterAll { Remove-Item -Path $folder -Recurse -Force -ErrorAction SilentlyContinue }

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
        @{ What = 'an address that the search can''t follow'; Change = { $mac.installer.url = 'https://github.com/cli/cli/releases/download/latest/gh.pkg' }; Message = '*installer.url has to contain the version*' }
    ) {
        param($Change, $Message = '*doesn''t fit app.schema.json*')
        $mac = Get-Content -Path "$apps/github-cli-mac.json" -Raw | ConvertFrom-Json -AsHashtable
        $mac | ConvertTo-Json -Depth 5 | Set-Content -Path "$folder/gh.json"
        (Get-AppDefinition -Path $folder).platform | Should -Be 'mac'
        . $Change
        $mac | ConvertTo-Json -Depth 5 | Set-Content -Path "$folder/gh.json"
        { Get-AppDefinition -Path $folder } | Should -Throw -ExpectedMessage $Message
    }

    It 'is refused: two apps with the same name, because Company Portal shows only one of them' {
        $app | ConvertTo-Json -Depth 5 | Set-Content -Path "$folder/7zip.json"
        $app | ConvertTo-Json -Depth 5 | Set-Content -Path "$folder/7zip-old.json"
        { Get-AppDefinition -Path $folder } | Should -Throw -ExpectedMessage 'apps/7zip.json and apps/7zip-old.json have the same name.*'
    }

    It 'is refused: a file name that would not work as a branch name' {
        $app | ConvertTo-Json -Depth 5 | Set-Content -Path "$folder/7 Zip.json"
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
        { Get-PipelineConfig -Path (Join-Path -Path $PSScriptRoot -ChildPath '../config.json') } | Should -Throw -ExpectedMessage 'PILOT_GROUP_ID has to be the ID of an Entra group.'
        $env:PILOT_GROUP_ID = 'allDevices'
        { Get-PipelineConfig -Path (Join-Path -Path $PSScriptRoot -ChildPath '../config.json') } | Should -Throw -ExpectedMessage 'PILOT_GROUP_ID has to be the ID of an Entra group.'
        $env:PILOT_GROUP_ID = [guid]::NewGuid()
        $env:EVERYONE_GROUP_ID = ''
        { Get-PipelineConfig -Path (Join-Path -Path $PSScriptRoot -ChildPath '../config.json') } | Should -Throw -ExpectedMessage 'EVERYONE_GROUP_ID has to be the ID of an Entra group, allDevices or allUsers.'
    }
}
