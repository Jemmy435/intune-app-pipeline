# Whole runs of the deploy job against an Intune in memory (FakeIntune.psm1), over days and weeks.
# The fake checks every request against Microsoft's Graph schema and opens every package that arrives.

BeforeAll {
    Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath '../src/AppPipeline/AppPipeline.psd1') -Force
    Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath 'FakeIntune.psm1') -Force
}

Describe 'A new app' {
    BeforeEach {
        $fake = New-FakeIntune
        $app = New-TestApp -Version '26.06'
    }
    AfterEach { $fake.Problems | Should -BeNullOrEmpty }

    It 'puts the app in Company Portal and sends the update to the pilot only' {
        $report = Invoke-TestRun -Fake $fake -App $app

        $report.Problems | Should -BeNullOrEmpty
        Get-FakeState -Fake $fake | Should -Be @(
            '7-Zip | 7-Zip 26.06 | available for all users'
            'Update: 7-Zip 26.06 | 7-Zip 26.06 | required for pilot'
        )
    }

    It 'delivers exactly the approved installer and the script, and nothing else' {
        $null = Invoke-TestRun -Fake $fake -App $app

        foreach ($entry in $fake.Apps.Values) {
            ($entry.Content.Keys | Sort-Object) -join ' ' | Should -Be '(size) App.ps1 installer.exe'
            [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($entry.Content['installer.exe'])) | Should -Be $app.installer.sha256
            [Convert]::ToHexString($entry.Content['App.ps1'][0..2]) | Should -Be 'EFBBBF'
        }
    }

    It 'only updates laptops that have an older version, and only offers the app to the others' {
        $null = Invoke-TestRun -Fake $fake -App $app

        $portal, $update = $fake.Apps.Values | Sort-Object -Property { $_.Body.displayName }
        $portal.Body.rules | Should -HaveCount 1
        $portal.Body.rules[0].ruleType | Should -Be 'detection'
        $update.Body.rules | Should -HaveCount 2
        $update.Body.rules[1].ruleType | Should -Be 'requirement'
        $update.Body.rules[1].comparisonValue | Should -Be 'Installed'
        $script = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($update.Body.rules[1].scriptContent))
        $script | Should -Match "Version            = '26\.06'"
        $script | Should -Match "(?m)^if \(\(Get-AppState -App \`$App\) -ne 'Missing'\) { 'Installed' } else { 'Missing' }\s*$"
    }

    It 'changes nothing on the next run' {
        $null = Invoke-TestRun -Fake $fake -App $app
        $fake.Now = $fake.Now.AddHours(2)
        $report = Invoke-TestRun -Fake $fake -App $app

        Format-TestStep -Report $report | Should -Be 'Wait 7-Zip 26.06'
        Get-FakeWrite -Fake $fake | Should -BeNullOrEmpty
        $fake.Downloads | Should -BeNullOrEmpty
    }

    It 'changes nothing in a dry run, but shows the plan' {
        $report = Invoke-TestRun -Fake $fake -App $app -DryRun

        Format-TestStep -Report $report | Should -Be @('StartPilot 7-Zip 26.06', 'AddToPortal 7-Zip 26.06')
        Get-FakeWrite -Fake $fake | Should -BeNullOrEmpty
        $fake.Downloads | Should -BeNullOrEmpty
        $fake.Apps.Count | Should -Be 0
    }

    It 'can also be for everyone in a group instead of all devices' {
        $null = Invoke-TestRun -Fake $fake -App $app -Config (New-TestConfig -Everyone '44444444-4444-4444-8444-444444444444')
        Set-FakeResult -Fake $fake -Name 'Update: 7-Zip 26.06' -Installed 2
        $fake.Now = $fake.Now.AddDays(3)
        $null = Invoke-TestRun -Fake $fake -App $app -Config (New-TestConfig -Everyone '44444444-4444-4444-8444-444444444444')

        Get-FakeState -Fake $fake | Should -Be @(
            '7-Zip | 7-Zip 26.06 | available for 44444444-4444-4444-8444-444444444444'
            'Update: 7-Zip 26.06 | 7-Zip 26.06 | required for pilot + required for 44444444-4444-4444-8444-444444444444'
        )
    }

    It 'can start with one small group for everything, and move on to the whole company later' {
        $test = '11111111-1111-4111-8111-111111111111' # the same group as the pilot
        $null = Invoke-TestRun -Fake $fake -App $app -Config (New-TestConfig -Everyone $test)
        Set-FakeResult -Fake $fake -Name 'Update: 7-Zip 26.06' -Installed 2
        $fake.Now = $fake.Now.AddDays(3)
        $null = Invoke-TestRun -Fake $fake -App $app -Config (New-TestConfig -Everyone $test)
        Get-FakeState -Fake $fake | Should -Be @(
            '7-Zip | 7-Zip 26.06 | available for pilot'
            'Update: 7-Zip 26.06 | 7-Zip 26.06 | required for pilot'
        )

        $report = Invoke-TestRun -Fake $fake -App $app -Config (New-TestConfig -Everyone 'allDevices')
        Format-TestStep -Report $report | Should -Be @('Done 7-Zip 26.06', 'Assign 7-Zip 26.06', 'Assign 7-Zip 26.06')
        Get-FakeState -Fake $fake | Should -Be @(
            '7-Zip | 7-Zip 26.06 | available for all users'
            'Update: 7-Zip 26.06 | 7-Zip 26.06 | required for all devices'
        )
    }

    It 'uploads a large installer in blocks, and renews the upload address and the sign-in when they run out' {
        $bytes = [byte[]]::new(17MB)
        [System.Random]::new(1).NextBytes($bytes)
        $app.installer.sha256 = [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($bytes))
        $fake.Installers[$app.installer.url] = $bytes
        $fake.MinutesPerBlock = 40
        $report = Invoke-TestRun -Fake $fake -App $app

        $report.Problems | Should -BeNullOrEmpty
        @($fake.Requests | Where-Object { $_ -match '&comp=block&' }) | Should -HaveCount 6
        @($fake.Requests | Where-Object { $_ -match '/renewUpload$' }).Count | Should -Be 2
        @($fake.Requests | Where-Object { $_ -match 'login\.microsoftonline\.com' }).Count -gt 1 | Should -BeTrue
        foreach ($entry in $fake.Apps.Values) { $entry.Content['installer.exe'].Length | Should -Be 17MB }
    }
}

Describe 'From the pilot to everyone' {
    BeforeEach {
        $fake = New-FakeIntune
        $app = New-TestApp -Version '26.06'
        $null = Invoke-TestRun -Fake $fake -App $app
    }
    AfterEach { $fake.Problems | Should -BeNullOrEmpty }

    It 'goes to everyone after three good days on two laptops' {
        Set-FakeResult -Fake $fake -Name 'Update: 7-Zip 26.06' -Installed 2 -Pending 1 -NotApplicable 5
        $fake.Now = $fake.Now.AddDays(2)
        Format-TestStep -Report (Invoke-TestRun -Fake $fake -App $app) | Should -Be 'Wait 7-Zip 26.06'
        $fake.Now = $fake.Now.AddDays(1)
        $report = Invoke-TestRun -Fake $fake -App $app

        Format-TestStep -Report $report | Should -Be 'Promote 7-Zip 26.06'
        $report.Steps[0].Reason | Should -Be '2 laptops up to date, none failed, 3 days in the pilot'
        Get-FakeState -Fake $fake | Should -Be @(
            '7-Zip | 7-Zip 26.06 | available for all users'
            'Update: 7-Zip 26.06 | 7-Zip 26.06 | required for all devices'
        )
    }

    It 'stops at the first failure in the pilot, and stays stopped' {
        Set-FakeResult -Fake $fake -Name 'Update: 7-Zip 26.06' -Installed 4 -Failed 1
        $fake.Now = $fake.Now.AddDays(1)
        $report = Invoke-TestRun -Fake $fake -App $app

        Format-TestStep -Report $report | Should -Be 'Stop 7-Zip 26.06'
        $report.Steps[0].Reason | Should -Be '1 laptop failed (0x80070643), 4 laptops up to date'
        (Get-FakeState -Fake $fake)[1] | Should -Be 'Update: 7-Zip 26.06 | 7-Zip 26.06 | nobody'

        Set-FakeResult -Fake $fake -Name 'Update: 7-Zip 26.06' -Installed 5
        $fake.Now = $fake.Now.AddDays(5)
        Format-TestStep -Report (Invoke-TestRun -Fake $fake -App $app) | Should -Be 'Wait 7-Zip 26.06'
        Get-FakeWrite -Fake $fake | Should -BeNullOrEmpty
    }

    It 'does not count a laptop as failed when the app was open' {
        Set-FakeResult -Fake $fake -Name 'Update: 7-Zip 26.06' -Installed 2 -Busy 3
        $fake.Now = $fake.Now.AddDays(3)
        Format-TestStep -Report (Invoke-TestRun -Fake $fake -App $app) | Should -Be 'Promote 7-Zip 26.06'
    }

    It 'makes no decision when the report has a state that it does not know' {
        Set-FakeResult -Fake $fake -Name 'Update: 7-Zip 26.06' -Installed 2
        $fake.Results['Update: 7-Zip 26.06'][0].InstallState = 42
        $fake.Now = $fake.Now.AddDays(3)
        $report = Invoke-TestRun -Fake $fake -App $app
        $report.Problems | Should -Be "7-Zip: Intune's install report has a state that the pipeline doesn't know: '42'."
        Get-FakeWrite -Fake $fake | Should -BeNullOrEmpty
    }

    It 'counts a laptop as failed when it failed for one of its people' {
        Set-FakeResult -Fake $fake -Name 'Update: 7-Zip 26.06' -Installed 3
        $fake.Results['Update: 7-Zip 26.06'][1].InstallState = 2
        $fake.Now = $fake.Now.AddDays(3)
        $report = Invoke-TestRun -Fake $fake -App $app
        Format-TestStep -Report $report | Should -Be 'Stop 7-Zip 26.06'
        $report.Steps[0].Reason | Should -Match '^1 laptop failed .*, 2 laptops up to date$'
    }

    It 'does not start for everyone on a Friday' {
        Set-FakeResult -Fake $fake -Name 'Update: 7-Zip 26.06' -Installed 2
        $fake.Now = $fake.Now.AddDays(4)
        $report = Invoke-TestRun -Fake $fake -App $app
        Format-TestStep -Report $report | Should -Be 'Wait 7-Zip 26.06'
        $report.Steps[0].Reason | Should -Match 'not on a Friday'

        $fake.Now = $fake.Now.AddDays(3)
        Format-TestStep -Report (Invoke-TestRun -Fake $fake -App $app) | Should -Be 'Promote 7-Zip 26.06'
    }

    It 'asks a person once a week when too few laptops in the pilot have the app' {
        Set-FakeResult -Fake $fake -Name 'Update: 7-Zip 26.06' -Installed 1 -NotApplicable 7
        $steps = foreach ($day in 1..16) {
            $fake.Now = $fake.Now.AddDays(1)
            "$day " + (Format-TestStep -Report (Invoke-TestRun -Fake $fake -App $app))
        }
        @($steps -match 'Ask') | Should -Be @('7 Ask 7-Zip 26.06', '14 Ask 7-Zip 26.06')
        (Get-FakeState -Fake $fake)[1] | Should -Match 'required for pilot$'
    }

    It 'lets a person promote or restart by hand' {
        Set-FakeResult -Fake $fake -Name 'Update: 7-Zip 26.06' -Failed 1
        $fake.Now = $fake.Now.AddDays(1)
        $null = Invoke-TestRun -Fake $fake -App $app
        $fake.Results.Clear()

        $report = Invoke-TestRun -Fake $fake -App $app -ManualApp '7zip' -ManualAction 'retry'
        Format-TestStep -Report $report | Should -Be @('Remove 7-Zip 26.06', 'StartPilot 7-Zip 26.06')
        (Get-FakeState -Fake $fake)[1] | Should -Match 'required for pilot$'

        $report = Invoke-TestRun -Fake $fake -App $app -ManualApp '7zip' -ManualAction 'promote'
        Format-TestStep -Report $report | Should -Be 'Promote 7-Zip 26.06'
        (Get-FakeState -Fake $fake)[1] | Should -Match 'required for all devices$'
    }

    It 'keeps watching after it went to everyone: a few failures are normal, many stop it' {
        Set-FakeResult -Fake $fake -Name 'Update: 7-Zip 26.06' -Installed 2
        $fake.Now = $fake.Now.AddDays(3)
        $null = Invoke-TestRun -Fake $fake -App $app

        # 3 failures of 40 are 7.5 percent.
        Set-FakeResult -Fake $fake -Name 'Update: 7-Zip 26.06' -Installed 37 -Failed 3
        $fake.Now = $fake.Now.AddDays(1)
        Format-TestStep -Report (Invoke-TestRun -Fake $fake -App $app) | Should -Be 'Done 7-Zip 26.06'

        Set-FakeResult -Fake $fake -Name 'Update: 7-Zip 26.06' -Installed 20 -Failed 3
        $fake.Now = $fake.Now.AddDays(1)
        Format-TestStep -Report (Invoke-TestRun -Fake $fake -App $app) | Should -Be 'Stop 7-Zip 26.06'
        (Get-FakeState -Fake $fake)[1] | Should -Match 'nobody$'
    }

    It 'stops asking for reports two weeks after it went to everyone' {
        Set-FakeResult -Fake $fake -Name 'Update: 7-Zip 26.06' -Installed 2
        $fake.Now = $fake.Now.AddDays(3)
        $null = Invoke-TestRun -Fake $fake -App $app
        $fake.Now = $fake.Now.AddDays(15)
        $null = Invoke-TestRun -Fake $fake -App $app
        $fake.Requests -match 'exportJobs' | Should -BeNullOrEmpty
    }
}

Describe 'A newer version' {
    BeforeEach {
        # 26.05 has reached everyone.
        $fake = New-FakeIntune
        $null = Invoke-TestRun -Fake $fake -App (New-TestApp -Version '26.05')
        Set-FakeResult -Fake $fake -Name 'Update: 7-Zip 26.05' -Installed 9
        $fake.Now = $fake.Now.AddDays(3)
        $null = Invoke-TestRun -Fake $fake -App (New-TestApp -Version '26.05')
        $fake.Now = $fake.Now.AddDays(4)
        $app = New-TestApp -Version '26.06'
    }
    AfterEach { $fake.Problems | Should -BeNullOrEmpty }

    It 'starts in the pilot, while everyone else keeps the old one' {
        $null = Invoke-TestRun -Fake $fake -App $app
        Get-FakeState -Fake $fake | Should -Be @(
            '7-Zip | 7-Zip 26.05 | available for all users'
            'Update: 7-Zip 26.05 | 7-Zip 26.05 | required for all devices'
            'Update: 7-Zip 26.06 | 7-Zip 26.06 | required for pilot'
        )
    }

    It 'replaces the old one everywhere once it goes to everyone' {
        $null = Invoke-TestRun -Fake $fake -App $app
        Set-FakeResult -Fake $fake -Name 'Update: 7-Zip 26.06' -Installed 3
        $fake.Now = $fake.Now.AddDays(3)
        $report = Invoke-TestRun -Fake $fake -App $app

        Format-TestStep -Report $report | Should -Be @('Promote 7-Zip 26.06', 'Remove 7-Zip 26.05', 'RefreshPortal 7-Zip 26.05')
        Get-FakeState -Fake $fake | Should -Be @(
            '7-Zip | 7-Zip 26.06 | available for all users'
            'Update: 7-Zip 26.06 | 7-Zip 26.06 | required for all devices'
        )
    }

    It 'replaces a version that is still in the pilot' {
        $null = Invoke-TestRun -Fake $fake -App $app
        $fake.Now = $fake.Now.AddDays(1)
        $null = Invoke-TestRun -Fake $fake -App (New-TestApp -Version '26.07')
        Get-FakeState -Fake $fake | Should -Be @(
            '7-Zip | 7-Zip 26.05 | available for all users'
            'Update: 7-Zip 26.05 | 7-Zip 26.05 | required for all devices'
            'Update: 7-Zip 26.07 | 7-Zip 26.07 | required for pilot'
        )
    }

    It 'goes away again after git revert, and Company Portal gets the old version back' {
        $null = Invoke-TestRun -Fake $fake -App $app
        Set-FakeResult -Fake $fake -Name 'Update: 7-Zip 26.06' -Installed 3
        $fake.Now = $fake.Now.AddDays(3)
        $null = Invoke-TestRun -Fake $fake -App $app
        $null = Invoke-TestRun -Fake $fake -App (New-TestApp -Version '26.05')
        Get-FakeState -Fake $fake | Should -Be @(
            '7-Zip | 7-Zip 26.05 | available for all users'
            'Update: 7-Zip 26.05 | 7-Zip 26.05 | required for pilot'
        )
    }

    It 'goes away again after git revert during the pilot, and everyone keeps the old version' {
        $null = Invoke-TestRun -Fake $fake -App $app
        $null = Invoke-TestRun -Fake $fake -App (New-TestApp -Version '26.05')
        Get-FakeState -Fake $fake | Should -Be @(
            '7-Zip | 7-Zip 26.05 | available for all users'
            'Update: 7-Zip 26.05 | 7-Zip 26.05 | required for all devices'
        )
    }

    It 'starts the pilot again when the package changed in Git' {
        $null = Invoke-TestRun -Fake $fake -App $app
        $fake.Now = $fake.Now.AddDays(1)
        $report = Invoke-TestRun -Fake $fake -App (New-TestApp -Version '26.06' -Arguments '/S /D=C:\7-Zip')
        Format-TestStep -Report $report | Should -Be @('Remove 7-Zip 26.06', 'StartPilot 7-Zip 26.06')
    }
}

Describe 'An app that every laptop should have' {
    BeforeEach {
        $fake = New-FakeIntune
        $app = New-TestApp -Version '26.06' -Push
        $handedOut = @(
            '7-Zip | 7-Zip 26.06 | required for all devices'
            'Update: 7-Zip 26.06 | 7-Zip 26.06 | required for all devices'
        )
        # Three good days, then the next run.
        function Complete-Pilot {
            param($App, [int]$Installed = 2)
            Set-FakeResult -Fake $fake -Name "Update: 7-Zip $($App.version)" -Installed $Installed
            $fake.Now = $fake.Now.AddDays(3)
            Invoke-TestRun -Fake $fake -App $App
        }
    }
    AfterEach { $fake.Problems | Should -BeNullOrEmpty }

    It 'goes to the pilot first, and to every laptop without it once that went well' {
        $null = Invoke-TestRun -Fake $fake -App $app
        Get-FakeState -Fake $fake | Should -Be @(
            '7-Zip | 7-Zip 26.06 | required for pilot'
            'Update: 7-Zip 26.06 | 7-Zip 26.06 | required for pilot'
        )

        $report = Complete-Pilot -App $app
        Format-TestStep -Report $report | Should -Be @('Promote 7-Zip 26.06', 'Push 7-Zip 26.06')
        Get-FakeState -Fake $fake | Should -Be $handedOut

        Format-TestStep -Report (Invoke-TestRun -Fake $fake -App $app) | Should -Be 'Done 7-Zip 26.06'
        Get-FakeWrite -Fake $fake | Should -BeNullOrEmpty
    }

    It 'can start with one small group for everything, and move on to the whole company later' {
        $small = New-TestConfig -Everyone '11111111-1111-4111-8111-111111111111' # the same group as the pilot
        $pilot = @(
            '7-Zip | 7-Zip 26.06 | required for pilot'
            'Update: 7-Zip 26.06 | 7-Zip 26.06 | required for pilot'
        )
        $null = Invoke-TestRun -Fake $fake -App $app -Config $small
        Get-FakeState -Fake $fake | Should -Be $pilot
        Set-FakeResult -Fake $fake -Name 'Update: 7-Zip 26.06' -Installed 2
        $fake.Now = $fake.Now.AddDays(3)
        $null = Invoke-TestRun -Fake $fake -App $app -Config $small
        Get-FakeState -Fake $fake | Should -Be $pilot
        Format-TestStep -Report (Invoke-TestRun -Fake $fake -App $app -Config $small) | Should -Be 'Done 7-Zip 26.06'
        Get-FakeWrite -Fake $fake | Should -BeNullOrEmpty

        $null = Invoke-TestRun -Fake $fake -App $app -Config (New-TestConfig -Everyone 'allUsers')
        Get-FakeState -Fake $fake | Should -Be @(
            '7-Zip | 7-Zip 26.06 | required for all users'
            'Update: 7-Zip 26.06 | 7-Zip 26.06 | required for all users'
        )
        Format-TestStep -Report (Invoke-TestRun -Fake $fake -App $app -Config (New-TestConfig -Everyone 'allUsers')) | Should -Be 'Done 7-Zip 26.06'
    }

    It 'only installs it where it is missing, whatever the version, so an update never skips the pilot' {
        $null = Invoke-TestRun -Fake $fake -App $app
        $entry = $fake.Apps.Values | Where-Object { $_.Body.displayName -eq '7-Zip' }
        $entry.Body.rules | Should -HaveCount 1
        $script = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($entry.Body.rules[0].scriptContent))
        $script | Should -Match "(?m)^if \(\(Get-AppState -App \`$App\) -ne 'Missing'\) { 'Installed'; exit 0 }\s*$"
    }

    It 'gives new laptops the old version while the next one is in the pilot' {
        $old = New-TestApp -Version '26.05' -Push
        $null = Invoke-TestRun -Fake $fake -App $old
        $null = Complete-Pilot -App $old
        $fake.Now = $fake.Now.AddDays(4)

        $null = Invoke-TestRun -Fake $fake -App $app
        Get-FakeState -Fake $fake | Should -Be @(
            '7-Zip | 7-Zip 26.05 | required for all devices'
            'Update: 7-Zip 26.05 | 7-Zip 26.05 | required for all devices'
            'Update: 7-Zip 26.06 | 7-Zip 26.06 | required for pilot'
        )

        $report = Complete-Pilot -App $app
        Format-TestStep -Report $report | Should -Be @('Promote 7-Zip 26.06', 'Remove 7-Zip 26.05', 'RefreshPortal 7-Zip 26.05')
        Get-FakeState -Fake $fake | Should -Be $handedOut
        Format-TestStep -Report (Invoke-TestRun -Fake $fake -App $app) | Should -Be 'Done 7-Zip 26.06'
    }

    It 'keeps the old version for new laptops when the next one is stopped in the pilot' {
        $old = New-TestApp -Version '26.05' -Push
        $null = Invoke-TestRun -Fake $fake -App $old
        $null = Complete-Pilot -App $old
        $null = Invoke-TestRun -Fake $fake -App $app
        Set-FakeResult -Fake $fake -Name 'Update: 7-Zip 26.06' -Installed 1 -Failed 1
        Format-TestStep -Report (Invoke-TestRun -Fake $fake -App $app) | Should -Be 'Stop 7-Zip 26.06'
        (Get-FakeState -Fake $fake)[0] | Should -Be '7-Zip | 7-Zip 26.05 | required for all devices'
    }

    It 'can be switched on later, and off again without removing anything' {
        $offered = New-TestApp -Version '26.06'
        $null = Invoke-TestRun -Fake $fake -App $offered
        $null = Complete-Pilot -App $offered
        (Get-FakeState -Fake $fake)[0] | Should -Match 'available for all users$'

        Format-TestStep -Report (Invoke-TestRun -Fake $fake -App $app) | Should -Be @('Done 7-Zip 26.06', 'Push 7-Zip 26.06')
        Get-FakeState -Fake $fake | Should -Be $handedOut
        $fake.Downloads | Should -BeNullOrEmpty

        Format-TestStep -Report (Invoke-TestRun -Fake $fake -App $offered) | Should -Be @('Done 7-Zip 26.06', 'Offer 7-Zip 26.06')
        (Get-FakeState -Fake $fake)[0] | Should -Match 'available for all users$'
    }

    It 'still waits for the pilot when it is switched on in the middle of one' {
        $null = Invoke-TestRun -Fake $fake -App (New-TestApp -Version '26.06')
        Format-TestStep -Report (Invoke-TestRun -Fake $fake -App $app) | Should -Be @('Wait 7-Zip 26.06', 'Push 7-Zip 26.06')
        (Get-FakeState -Fake $fake)[0] | Should -Match 'required for pilot$'
        $null = Complete-Pilot -App $app
        Get-FakeState -Fake $fake | Should -Be $handedOut
    }

    It 'is no longer handed out to everyone when it fails on many laptops' {
        $null = Invoke-TestRun -Fake $fake -App $app
        $null = Complete-Pilot -App $app
        Set-FakeResult -Fake $fake -Name 'Update: 7-Zip 26.06' -Installed 9 -Failed 3
        Format-TestStep -Report (Invoke-TestRun -Fake $fake -App $app) | Should -Be @('Stop 7-Zip 26.06', 'Push 7-Zip 26.06')
        Get-FakeState -Fake $fake | Should -Be @(
            '7-Zip | 7-Zip 26.06 | required for pilot'
            'Update: 7-Zip 26.06 | 7-Zip 26.06 | nobody'
        )
    }

    It 'goes back to the pilot after git revert' {
        $null = Invoke-TestRun -Fake $fake -App $app
        $null = Complete-Pilot -App $app
        $null = Invoke-TestRun -Fake $fake -App (New-TestApp -Version '26.05' -Push)
        Get-FakeState -Fake $fake | Should -Be @(
            '7-Zip | 7-Zip 26.05 | required for pilot'
            'Update: 7-Zip 26.05 | 7-Zip 26.05 | required for pilot'
        )
    }

    It 'finishes in the next run when it was cut off <Where>' -TestCases @(
        @{ Where = 'before the assignment'; Skip = 1 } # the first one belongs to the update
        @{ Where = 'between the update and the app'; Skip = 0 }
    ) {
        param($Skip)
        $null = Invoke-TestRun -Fake $fake -App $app
        Set-FakeResult -Fake $fake -Name 'Update: 7-Zip 26.06' -Installed 2
        $fake.Now = $fake.Now.AddDays(3)
        $fake.Faults.Add(@{ On = '/assign$'; Times = 1; Skip = $Skip; Cut = $true })
        $null = Invoke-TestRun -Fake $fake -App $app
        $null = Invoke-TestRun -Fake $fake -App $app
        Get-FakeState -Fake $fake | Should -Be $handedOut
        Format-TestStep -Report (Invoke-TestRun -Fake $fake -App $app) | Should -Be 'Done 7-Zip 26.06'
    }

    It 'also works for a group, with a pilot that is not part of it' {
        $config = New-TestConfig -Everyone '44444444-4444-4444-8444-444444444444'
        $null = Invoke-TestRun -Fake $fake -App $app -Config $config
        Set-FakeResult -Fake $fake -Name 'Update: 7-Zip 26.06' -Installed 2
        $fake.Now = $fake.Now.AddDays(3)
        $null = Invoke-TestRun -Fake $fake -App $app -Config $config
        (Get-FakeState -Fake $fake)[0] | Should -Be '7-Zip | 7-Zip 26.06 | required for pilot + required for 44444444-4444-4444-8444-444444444444'
    }
}

Describe 'Repairs' {
    BeforeEach {
        $fake = New-FakeIntune
        $app = New-TestApp -Version '26.06'
        $good = @(
            '7-Zip | 7-Zip 26.06 | available for all users'
            'Update: 7-Zip 26.06 | 7-Zip 26.06 | required for pilot'
        )
    }
    AfterEach { $fake.Problems | Should -BeNullOrEmpty }

    It 'finishes the job in the next run, wherever the first one was cut off' -TestCases @(
        @{ Where = 'before the app exists'; On = '^POST /deviceAppManagement/mobileApps$' }
        @{ Where = 'before the upload'; On = '^POST .*/files$' }
        @{ Where = 'in the middle of the upload'; On = '&comp=blocklist' }
        @{ Where = 'before the keys are handed over'; On = '/commit$' }
        @{ Where = 'before the content is switched on'; On = '^PATCH ' }
        @{ Where = 'before Intune published it'; On = '^GET /deviceAppManagement/mobileApps/[^/]+$' }
        @{ Where = 'before the app is assigned'; On = '/assign$' }
    ) {
        param($On)
        $fake.Faults.Add(@{ On = $On; Times = 1; Cut = $true })
        $null = Invoke-TestRun -Fake $fake -App $app
        $fake.Now = $fake.Now.AddDays(1)
        (Invoke-TestRun -Fake $fake -App $app).Problems | Should -BeNullOrEmpty
        Get-FakeState -Fake $fake | Should -Be $good
    }

    It 'finishes going to everyone when it was cut off halfway' {
        $null = Invoke-TestRun -Fake $fake -App $app
        Set-FakeResult -Fake $fake -Name 'Update: 7-Zip 26.06' -Installed 2
        $fake.Now = $fake.Now.AddDays(3)
        $fake.Faults.Add(@{ On = '/assign$'; Times = 1; Cut = $true })
        $null = Invoke-TestRun -Fake $fake -App $app
        (Get-FakeState -Fake $fake)[1] | Should -Match 'required for pilot$'
        $null = Invoke-TestRun -Fake $fake -App $app
        (Get-FakeState -Fake $fake)[1] | Should -Match 'required for all devices$'
    }

    It 'finishes stopping when it was cut off halfway, even if the failure is gone by then' {
        $null = Invoke-TestRun -Fake $fake -App $app
        Set-FakeResult -Fake $fake -Name 'Update: 7-Zip 26.06' -Installed 2 -Failed 1
        $fake.Faults.Add(@{ On = '/assign$'; Times = 1; Cut = $true })
        $null = Invoke-TestRun -Fake $fake -App $app
        Set-FakeResult -Fake $fake -Name 'Update: 7-Zip 26.06' -Installed 3
        $fake.Now = $fake.Now.AddDays(3)
        $null = Invoke-TestRun -Fake $fake -App $app
        (Get-FakeState -Fake $fake)[1] | Should -Match 'nobody$'
    }

    It 'removes doubles and keeps the one that is furthest' {
        $null = Invoke-TestRun -Fake $fake -App $app
        $twin = @($fake.Apps.Values)[0]
        $copy = Add-FakeApp -Fake $fake -Body ([ordered]@{} + $twin.Body) -State 'published' -Assignment $twin.Assignments
        $copy.Content = $twin.Content
        $fake.Apps.Count | Should -Be 3
        $null = Invoke-TestRun -Fake $fake -App $app
        Get-FakeState -Fake $fake | Should -Be $good
    }

    It 'puts back assignments that someone changed by hand' {
        $null = Invoke-TestRun -Fake $fake -App $app
        foreach ($entry in $fake.Apps.Values) { $entry.Assignments = @() }
        $report = Invoke-TestRun -Fake $fake -App $app
        Format-TestStep -Report $report | Should -Be @('Wait 7-Zip 26.06', 'Assign 7-Zip 26.06', 'Assign 7-Zip 26.06')
        Get-FakeState -Fake $fake | Should -Be $good
    }
}

Describe 'Safety' {
    BeforeEach {
        $fake = New-FakeIntune
        $app = New-TestApp -Version '26.06'
        $other = New-TestApp -Key 'git' -Name 'Git' -Version '2.56.1'
    }

    It 'never touches apps that it did not make, even with the same name' {
        $theirs = Add-FakeApp -Fake $fake -State 'published' -Assignment @(@{ intent = 'required'; target = @{ '@odata.type' = '#microsoft.graph.allDevicesAssignmentTarget' } }) `
            -Body ([ordered]@{ '@odata.type' = '#microsoft.graph.win32LobApp'; displayName = '7-Zip'; notes = 'Packaged by hand'; owner = 'Someone else' })
        $before = $theirs | ConvertTo-Json -Depth 10
        $null = Invoke-TestRun -Fake $fake -App $app
        $theirs | ConvertTo-Json -Depth 10 | Should -Be $before
        Get-FakeWrite -Fake $fake | Where-Object { $_ -match $theirs.Id } | Should -BeNullOrEmpty
    }

    It 'refuses an installer that is not the approved file, and still handles the other apps' {
        $fake.Installers[$app.installer.url] = [System.Text.Encoding]::UTF8.GetBytes('something else')
        $report = Invoke-TestRun -Fake $fake -App $app, $other
        $report.Problems | Should -HaveCount 1
        $report.Problems[0] | Should -Match "^7-Zip: 7-Zip 26\.06: the download isn't the approved file"
        Get-FakeState -Fake $fake | Should -Be @(
            'Git | Git 2.56.1 | available for all users'
            'Update: Git 2.56.1 | Git 2.56.1 | required for pilot'
        )
    }

    It 'leaves no half-finished app behind when Intune refuses the upload' {
        $fake.Faults.Add(@{ On = '/commit$'; Times = 1; Status = 400; Body = @{ error = @{ code = 'BadRequest'; message = 'No' } } })
        $report = Invoke-TestRun -Fake $fake -App $app
        $report.Problems[0] | Should -Match 'Handing over the keys failed after 1 attempt\(s\): HTTP 400, BadRequest: No'
        $fake.Apps.Count | Should -Be 0
    }

    It 'stops rather than creating everything again when Intune leaves out the notes' {
        $null = Add-FakeApp -Fake $fake -State 'published' -Body ([ordered]@{ '@odata.type' = '#microsoft.graph.win32LobApp'; displayName = '7-Zip' })
        (Invoke-TestRun -Fake $fake -App $app).Problems | Should -BeLike "Windows: Intune left out the field notes of '7-Zip'*"
        Get-FakeWrite -Fake $fake | Should -BeNullOrEmpty
    }

    It 'says what to do when Multi Admin Approval protects the apps' {
        $fake.Faults.Add(@{ On = '^POST /deviceAppManagement/mobileApps$'; Times = 9; Status = 412; Headers = @{ 'x-msft-approval-code' = 'abc' } })
        (Invoke-TestRun -Fake $fake -App $app).Problems[0] | Should -Match 'Add the pipeline''s app registration to the Exclusions'
    }

    It 'tries again when Intune is busy' {
        $fake.Faults.Add(@{ On = '^POST /deviceAppManagement/mobileApps$'; Times = 2; Status = 429; Headers = @{ 'Retry-After' = '7' } })
        $fake.Faults.Add(@{ On = '^PUT '; Times = 1; Status = 503 })
        $fake.Faults.Add(@{ On = '^GET /deviceAppManagement'; Times = 1; Status = 504 })
        (Invoke-TestRun -Fake $fake -App $app).Problems | Should -BeNullOrEmpty
        $fake.Apps.Count | Should -Be 2
    }

    It 'never puts a secret address in an error message' {
        $fake.Faults.Add(@{ On = '^PUT '; Times = 9; Status = 403 })
        $text = (Invoke-TestRun -Fake $fake -App $app).Problems -join ' '
        $text | Should -Match 'Uploading a block failed after 1 attempt\(s\): HTTP 403'
        $text | Should -Not -Match 'SECRET|store\.example'
    }

    It 'only reports an app that is no longer in Git' {
        $null = Invoke-TestRun -Fake $fake -App $app, $other
        $before = Get-FakeState -Fake $fake
        $report = Invoke-TestRun -Fake $fake -App $other
        Format-TestStep -Report $report | Should -Be @('Wait Git 2.56.1', 'Orphan 7zip')
        $report.Steps[1].Reason | Should -Match 'still in Intune \(2 entries\)'
        Get-FakeWrite -Fake $fake | Should -BeNullOrEmpty
        Get-FakeState -Fake $fake | Should -Be $before
    }

    It 'explains a sign-in that Entra refuses' {
        $env:AZURE_CLIENT_ID = '55555555-5555-4555-8555-555555555555'
        $fake.Faults.Add(@{ On = 'login\.microsoftonline\.com'; Times = 1; Status = 401; Body = @{ error = 'invalid_client'; error_description = 'AADSTS700213: No matching federated identity record found.' } })
        (Invoke-TestRun -Fake $fake -App $app).Problems | Should -BeLike 'Windows: Entra sign-in failed*AADSTS700213*'
    }
}
