# Apps for Macs: reading their packages, finding versions in Homebrew's history, and whole runs of the deploy job.

BeforeAll {
    Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath '../src/AppPipeline/AppPipeline.psd1') -Force
    Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath 'FakeIntune.psm1') -Force
}

Describe 'Read-MacPackage' {
    It 'finds the IDs and versions of the package and of the app in it' {
        $app = '<bundle path="./Example.app" id="com.example.app" CFBundleShortVersionString="7.3.0" CFBundleVersion="7.3.0.93366"/><bundle id="com.example.part"/>'
        $package = Read-TestMacPackage -Bytes (New-TestMacPackage -Id 'com.example.pkg' -Version '7.3.0.93366' -App $app)
        $package.Parts | ForEach-Object { "$($_.Id) $($_.Version)" } | Should -Be @('com.example.pkg 7.3.0.93366', 'com.example.app 7.3.0')
        $package.Signer | Should -Be ''
    }

    It 'says who signed it, in the words of the app file' {
        (Read-TestMacPackage -Bytes (New-TestMacPackage -Id 'com.example.pkg' -Version '1.0' -SignedBy 'Example, Inc. (ABCDE12345)')).Signer | Should -Be 'Example, Inc. (ABCDE12345)'
    }

    It 'refuses a file that is not a package' {
        { Read-TestMacPackage -Bytes ([System.Text.Encoding]::UTF8.GetBytes('<html>' + 'x' * 100)) } | Should -Throw -ExpectedMessage "This isn't a Mac package*"
        { Read-TestMacPackage -Bytes ([byte[]](1, 2, 3)) } | Should -Throw -ExpectedMessage "This isn't a Mac package*"
    }
}

Describe 'ConvertTo-MacScript' {
    BeforeAll {
        $run = {
            # Runs the script with a stand-in for pgrep, which knows the open programs.
            param($Script, [string[]]$Open = @())
            $folder = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath "mac-$([guid]::NewGuid().ToString('N'))"
            $null = New-Item -Path $folder -ItemType Directory
            try {
                [System.IO.File]::WriteAllText("$folder/open.txt", ($Open -join "`n") + "`n")
                [System.IO.File]::WriteAllText("$folder/pgrep", "#!/bin/bash`n[ `"`$1 `$2`" = '-xq --' ] || exit 2`ngrep -Fxq -- `"`$3`" '$folder/open.txt'`n")
                [System.IO.File]::WriteAllText("$folder/before.sh", $Script.Replace('/usr/bin/pgrep', "$folder/pgrep"))
                chmod +x "$folder/pgrep"
                $output = bash "$folder/before.sh" 2>&1
                "$LASTEXITCODE $output".Trim()
            }
            finally {
                Remove-Item -Path $folder -Recurse -Force
            }
        }
    }

    It 'lets the installation go on when the app is closed, and stops it while the app is open' {
        $script = ConvertTo-MacScript -App (New-TestMacApp -Process 'gh', "Bob's App")
        $script | Should -Match '^#!/bin/zsh\n'
        & $run $script | Should -Be '0'
        & $run $script -Open 'ghost', 'git' | Should -Be '0'
        & $run $script -Open "Bob's App" | Should -Be "1 Bob's App is open."
        & $run $script -Open 'gh' | Should -Be '1 gh is open.'
    }

    It 'keeps names from the app file inside their quotes' {
        & $run (ConvertTo-MacScript -App (New-TestMacApp -Process '$(exit 9)', "'; exit 8; '")) | Should -Be '0'
    }

    It 'is not there when the app does not need it' {
        ConvertTo-MacScript -App (New-TestMacApp) | Should -BeNullOrEmpty
    }
}

Describe 'Find-AppUpdate for a Mac' {
    BeforeEach {
        $fake = New-FakeIntune # for its clock: 21 December 2026
        $app = New-TestMacApp -Version '2.106.0'
        Add-FakeHomebrewVersion -Fake $fake -Title 'gh-mac 2.106.0' -Date '2026-11-25T23:46:45Z'
        Add-FakeHomebrewVersion -Fake $fake -Title "gh-mac 2.107.0`n`nCloses #1." -Date '2026-12-10T02:07:19+01:00'
        Add-FakeHomebrewVersion -Fake $fake -Title 'gh-mac: update 2.107.0 bottle.' -Date '2026-12-10T02:21:57Z'
    }

    It 'takes the newest version from the same address, and works out its hash' {
        $update = Find-AppUpdate -App $app -WaitAfterRelease 3
        $update.Found | Should -BeTrue
        $update.Released | Should -Be ([datetime]::new(2026, 12, 10, 1, 7, 19, [DateTimeKind]::Utc))

        $new = Edit-AppVersion -Update $update
        $new.version | Should -Be '2.107.0'
        $new.installed.version | Should -Be '2.107.0'
        $new.installer.url | Should -Be 'https://vendor.example/gh-mac/2.107.0/example.gh-mac.pkg'
        $new.installer.sha256 | Should -Be ([Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData((New-TestMacPackage -Id 'example.gh-mac' -Version '2.107.0'))))
        $new.releaseNotes | Should -Be 'https://vendor.example/gh-mac/notes/2.107.0'
    }

    It 'still finds one that is old enough when there is a release every day' {
        foreach ($day in 18..20) { Add-FakeHomebrewVersion -Fake $fake -Title "gh-mac 2.107.$day" -Date "2026-12-$($day)T20:00:00Z" }
        (Find-AppUpdate -App $app -WaitAfterRelease 3).Version | Should -Be '2.107.0'
        (Find-AppUpdate -App $app).Version | Should -Be '2.107.20'
    }

    It 'leaves out previews and everything else in the history' {
        foreach ($title in 'gh-mac 2.108.0-rc.1', 'gh-mac-extra 3.0.0', 'not-gh-mac 5.0', 'gh-mac 2.108.0 (fix)', 'Revert "gh-mac 2.109.0"', 'gh-mac: use 4.0') {
            Add-FakeHomebrewVersion -Fake $fake -Title $title -Date '2026-12-12T00:00:00Z'
        }
        (Find-AppUpdate -App $app).Version | Should -Be '2.107.0'
    }

    It 'counts the days from the last time, when a version came twice' {
        Add-FakeHomebrewVersion -Fake $fake -Title 'gh-mac 2.107.0' -Date '2026-12-20T00:00:00Z'
        $update = Find-AppUpdate -App $app -WaitAfterRelease 3
        $update.Found | Should -BeFalse
        $update.Reason | Should -Be '2.107.0 is less than 3 days old'
    }

    It 'writes down the version that the package itself has, because Intune compares that one' {
        $fake.Installers['https://vendor.example/gh-mac/2.107.0/example.gh-mac.pkg'] = New-TestMacPackage -Id 'example.gh-mac' -Version '2.107.0.93366'
        $new = Edit-AppVersion -Update (Find-AppUpdate -App $app)
        $new.version | Should -Be '2.107.0'
        $new.installed.version | Should -Be '2.107.0.93366'
    }

    It 'asks GitHub with the token of the job, when there is one' {
        $env:GH_TOKEN = 'github-token'
        try { (Find-AppUpdate -App $app).Version | Should -Be '2.107.0' } finally { Remove-Item -Path Env:GH_TOKEN }
    }

    It 'says so when the app is up to date, without downloading anything' {
        (Find-AppUpdate -App (New-TestMacApp -Version '2.107.0')).Reason | Should -Be 'up to date'
        $fake.Downloads | Should -BeNullOrEmpty
    }

    It 'looks in the right place at Homebrew: <Id>' -TestCases @(
        @{ Id = 'cask/zoom'; File = 'homebrew-cask/Casks/z/zoom.rb'; Title = 'zoom 7.3.0.93366' }
        @{ Id = 'cask/1password-cli'; File = 'homebrew-cask/Casks/1/1password-cli.rb'; Title = '1password-cli 2.44.0' }
        @{ Id = 'formula/libpq'; File = 'homebrew-core/Formula/lib/libpq.rb'; Title = 'libpq 19.1' }
        @{ Id = 'formula/node@26'; File = 'homebrew-core/Formula/n/node@26.rb'; Title = 'node@26 26.4.0' }
    ) {
        param($Id, $File, $Title)
        Add-FakeHomebrewVersion -Fake $fake -File $File -Title $Title -Date '2026-12-01T00:00:00Z'
        @((Get-HomebrewVersion -Id $Id).Keys) | Should -Be ($Title -split ' ')[1]
    }

    It 'fails for a name that Homebrew does not have' {
        $app.homebrew = 'formula/nothing'
        { Find-AppUpdate -App $app } | Should -Throw -ExpectedMessage 'Homebrew has no formula with the name nothing.'
    }

    It 'fails when the package is not where the last one was' {
        $app.installer.url = 'https://vendor.example/2.106.0.pkg'
        { Find-AppUpdate -App $app } | Should -Throw -ExpectedMessage "2.107.0 isn't at https://vendor.example/2.107.0.pkg (*404*"
    }

    It 'raises the alarm when another program is in the package' {
        $fake.Installers['https://vendor.example/gh-mac/2.107.0/example.gh-mac.pkg'] = New-TestMacPackage -Id 'example.other' -Version '2.107.0'
        { Find-AppUpdate -App $app } | Should -Throw -ExpectedMessage '2.107.0 contains example.other and not example.gh-mac.*'
    }
}

Describe 'Deploying to Macs' {
    BeforeEach {
        $fake = New-FakeIntune
        $app = New-TestMacApp -Version '2.108.0'
        $next = New-TestMacApp -Version '2.109.0'
        $windows = New-TestApp
    }
    AfterEach { $fake.Problems | Should -BeNullOrEmpty }

    It 'puts a new app in Company Portal for everyone, and on the Macs in the pilot' {
        $report = Invoke-TestRun -Fake $fake -App $app, $windows
        $report.Problems | Should -BeNullOrEmpty
        Get-FakeState -Fake $fake | Should -Be @(
            '7-Zip | 7-Zip 26.06 | available for all users'
            'GitHub CLI for Mac | example.gh-mac 2.108.0 | available for all users'
            'Update: 7-Zip 26.06 | 7-Zip 26.06 | required for pilot'
            'Update: GitHub CLI for Mac 2.108.0 | example.gh-mac 2.108.0 | required for pilot'
        )
        $fake.Requests -match 'macOS' -notmatch '\(beta\)$' | Should -BeNullOrEmpty
        Format-TestStep -Report (Invoke-TestRun -Fake $fake -App $app, $windows) | Should -Be @('Wait GitHub CLI for Mac 2.108.0', 'Wait 7-Zip 26.06')
    }

    It 'delivers the approved package as it is, and the script only when the app needs one' {
        $null = Invoke-TestRun -Fake $fake -App $app, (New-TestMacApp -Key 'zoom-mac' -Name 'Zoom for Mac' -Process 'zoom.us')
        foreach ($entry in $fake.Apps.Values | Where-Object { $_.Body.displayName -match 'GitHub' }) {
            [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($entry.Content['installer.pkg'])) | Should -Be $app.installer.sha256
            $entry.Body.preInstallScript | Should -BeNullOrEmpty
            $entry.Body.ignoreVersionDetection | Should -BeFalse
        }
        foreach ($entry in $fake.Apps.Values | Where-Object { $_.Body.displayName -match 'Zoom' }) {
            [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($entry.Body.preInstallScript.scriptContent)) | Should -Match "for name in 'zoom\.us'; do"
        }
    }

    It 'starts the pilot again when the script before the installation changed' {
        $null = Invoke-TestRun -Fake $fake -App $app
        Format-TestStep -Report (Invoke-TestRun -Fake $fake -App (New-TestMacApp -Process 'gh')) | Select-Object -First 2 | Should -Be @('Remove GitHub CLI for Mac 2.108.0', 'StartPilot GitHub CLI for Mac 2.108.0')
    }

    It 'updates the pilot first, and never leaves two versions there' {
        $null = Invoke-TestRun -Fake $fake -App $app
        Set-FakeResult -Fake $fake -Name 'Update: GitHub CLI for Mac 2.108.0' -Installed 1
        $fake.Now = $fake.Now.AddDays(3)
        Format-TestStep -Report (Invoke-TestRun -Fake $fake -App $app) | Should -Be 'Promote GitHub CLI for Mac 2.108.0'

        $fake.Now = $fake.Now.AddDays(4)
        Format-TestStep -Report (Invoke-TestRun -Fake $fake -App $next) | Should -Be @('StartPilot GitHub CLI for Mac 2.109.0', 'Remove GitHub CLI for Mac 2.108.0')
        Get-FakeState -Fake $fake | Should -Be @(
            'GitHub CLI for Mac | example.gh-mac 2.108.0 | available for all users'
            'Update: GitHub CLI for Mac 2.109.0 | example.gh-mac 2.109.0 | required for pilot'
        )
    }

    It 'gives everyone the new version through Company Portal after three good days on one Mac' {
        $null = Invoke-TestRun -Fake $fake -App $app
        $portal = $fake.Apps.Values | Where-Object { $_.Body.displayName -eq 'GitHub CLI for Mac' }
        $fake.Now = $fake.Now.AddDays(7)
        $null = Invoke-TestRun -Fake $fake -App $next
        Set-FakeResult -Fake $fake -Name 'Update: GitHub CLI for Mac 2.109.0' -Installed 1
        $fake.Now = $fake.Now.AddDays(2)
        (Invoke-TestRun -Fake $fake -App $next).Steps[0].Reason | Should -Be 'day 2 of 3, 1 Mac up to date'
        $fake.Now = $fake.Now.AddDays(1)
        $report = Invoke-TestRun -Fake $fake -App $next

        Format-TestStep -Report $report | Should -Be @('Promote GitHub CLI for Mac 2.109.0', 'RefreshPortal GitHub CLI for Mac 2.108.0')
        $report.Steps[0].Reason | Should -Be '1 Mac up to date, none failed, 3 days in the pilot'
        Get-FakeState -Fake $fake | Should -Be @(
            'GitHub CLI for Mac | example.gh-mac 2.109.0 | available for all users'
            'Update: GitHub CLI for Mac 2.109.0 | example.gh-mac 2.109.0 | required for pilot'
        )
        # Intune only updates the Macs by itself when it's still the same entry.
        ($fake.Apps.Values | Where-Object { $_.Body.displayName -eq 'GitHub CLI for Mac' }).Id | Should -Be $portal.Id

        # After that there's nothing left to do or to look at.
        $fake.Now = $fake.Now.AddDays(1)
        Format-TestStep -Report (Invoke-TestRun -Fake $fake -App $next) | Should -Be 'Done GitHub CLI for Mac 2.109.0'
        Get-FakeWrite -Fake $fake | Should -BeNullOrEmpty
        $fake.Requests -match 'exportJobs' | Should -BeNullOrEmpty
    }

    It 'stops at the first failure, and everyone else keeps the old version' {
        $null = Invoke-TestRun -Fake $fake -App $app
        $fake.Now = $fake.Now.AddDays(7)
        $null = Invoke-TestRun -Fake $fake -App $next
        Set-FakeResult -Fake $fake -Name 'Update: GitHub CLI for Mac 2.109.0' -Installed 1 -Failed 1 -ErrorCode -2016214709
        $fake.Now = $fake.Now.AddDays(3)
        (Invoke-TestRun -Fake $fake -App $next).Steps[0].Reason | Should -Be '1 Mac failed (0x87D3014B), 1 Mac up to date'
        Get-FakeState -Fake $fake | Should -Be @(
            'GitHub CLI for Mac | example.gh-mac 2.108.0 | available for all users'
            'Update: GitHub CLI for Mac 2.109.0 | example.gh-mac 2.109.0 | nobody'
        )
    }

    It 'does not count a Mac as failed when the app was open: <Code>' -TestCases @(@{ Code = -2016214710 }, @{ Code = 2278752586 }) {
        param($Code)
        $null = Invoke-TestRun -Fake $fake -App $app
        Set-FakeResult -Fake $fake -Name 'Update: GitHub CLI for Mac 2.108.0' -Installed 1 -Busy 2 -BusyCode $Code
        $fake.Now = $fake.Now.AddDays(3)
        Format-TestStep -Report (Invoke-TestRun -Fake $fake -App $app) | Should -Be 'Promote GitHub CLI for Mac 2.108.0'
    }

    It 'asks a person when nobody in the pilot has a Mac' {
        $null = Invoke-TestRun -Fake $fake -App $app
        $fake.Now = $fake.Now.AddDays(7)
        $step = (Invoke-TestRun -Fake $fake -App $app).Steps[0]
        $step.Action | Should -Be 'Ask'
        $step.Reason | Should -Be 'only 0 Macs up to date after 7 days, and it needs 1. Maybe the pilot has too few Macs'
    }

    It 'gets the old version back after git revert' {
        $null = Invoke-TestRun -Fake $fake -App $next
        Set-FakeResult -Fake $fake -Name 'Update: GitHub CLI for Mac 2.109.0' -Installed 1
        $fake.Now = $fake.Now.AddDays(3)
        $null = Invoke-TestRun -Fake $fake -App $next
        $null = Invoke-TestRun -Fake $fake -App $app
        Get-FakeState -Fake $fake | Should -Be @(
            'GitHub CLI for Mac | example.gh-mac 2.108.0 | available for all users'
            'Update: GitHub CLI for Mac 2.108.0 | example.gh-mac 2.108.0 | required for pilot'
        )
    }

    It 'goes on with the other platform when one of them has a problem: <Broken>' -TestCases @(
        @{ Broken = 'mac'; Type = 'macOSPkgApp'; Message = 'Macs: Reading the apps in Intune failed*'; Good = 'StartPilot 7-Zip 26.06', 'AddToPortal 7-Zip 26.06' }
        @{ Broken = 'windows'; Type = 'win32LobApp'; Message = 'Windows: Reading the apps in Intune failed*'; Good = 'StartPilot GitHub CLI for Mac 2.108.0', 'AddToPortal GitHub CLI for Mac 2.108.0' }
    ) {
        param($Type, $Message, $Good)
        $fake.Faults.Add(@{ On = "isof\('microsoft\.graph\.$Type'\)"; Times = 1; Status = 400; Body = @{ error = @{ code = 'BadRequest'; message = 'No' } } })
        $report = Invoke-TestRun -Fake $fake -App $app, $windows
        $report.Problems | Should -HaveCount 1
        $report.Problems[0] | Should -BeLike $Message
        Format-TestStep -Report $report | Should -Be $Good
    }

    It 'does not take entries for leftovers when the list broke off' {
        $null = Invoke-TestRun -Fake $fake -App $app, $windows, $(New-TestApp -Key 'git' -Name 'Git' -Version '2.56.1')
        $fake.Faults.Add(@{ On = 'skiptoken=2$'; Times = 1; Status = 400 })
        $report = Invoke-TestRun -Fake $fake -App $app, $windows, $(New-TestApp -Key 'git' -Name 'Git' -Version '2.56.1')
        $report.Problems | Should -HaveCount 1
        Format-TestStep -Report $report | Should -Be 'Wait GitHub CLI for Mac 2.108.0'
    }

    It 'only reports the old entries when an app file moves to another platform' {
        $null = Invoke-TestRun -Fake $fake -App $app, $windows
        $report = Invoke-TestRun -Fake $fake -App $app, $(New-TestMacApp -Key '7zip' -Name '7-Zip')
        Format-TestStep -Report $report | Should -Be @('Wait GitHub CLI for Mac 2.108.0', 'StartPilot 7-Zip 2.108.0', 'AddToPortal 7-Zip 2.108.0')
        $report = Invoke-TestRun -Fake $fake -App $app, $(New-TestMacApp -Key '7zip' -Name '7-Zip'), $(New-TestApp -Key 'git' -Name 'Git' -Version '2.56.1')
        Format-TestStep -Report $report | Select-Object -Last 1 | Should -Be 'Orphan 7zip'
    }
}
