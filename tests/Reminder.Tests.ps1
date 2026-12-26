# The cards that tell someone about updates waiting for approval, with a GitHub and a Teams in memory.

BeforeAll {
    $root = (Resolve-Path -Path (Join-Path -Path $PSScriptRoot -ChildPath '..')).Path
    Import-Module -Name "$root/src/AppPipeline/AppPipeline.psd1" -Force
    Import-Module -Name "$PSScriptRoot/FakeIntune.psm1" -Force

    function Get-CardText {
        # What a card says, line by line, without its heading.
        param($Card)
        @($Card.attachments[0].content.body.text | Select-Object -Skip 1)
    }
}

Describe 'Send-Reminder.ps1' {
    BeforeEach {
        $fake = New-FakeIntune # Monday, 08:00 in Singapore
        $before = [ordered]@{}
        foreach ($name in 'GITHUB_REPOSITORY', 'GITHUB_TOKEN', 'TEAMS_WEBHOOK_URL') { $before[$name] = [Environment]::GetEnvironmentVariable($name) }
        $env:GITHUB_REPOSITORY = 'contoso/apps'
        $env:GITHUB_TOKEN = 'github-token'
        $env:TEAMS_WEBHOOK_URL = 'https://teams.example/hook?sig=SECRET'
        $hint = 'Merge a pull request to approve the update. Close it to skip the version.'
    }
    AfterEach {
        foreach ($name in $before.Keys) {
            Remove-Item -Path "Env:$name" -ErrorAction SilentlyContinue
            if ($before[$name]) { Set-Item -Path "Env:$name" -Value $before[$name] }
        }
    }

    Context 'on weekday mornings' {
        It 'is quiet when nothing is waiting' {
            & "$root/scripts/Send-Reminder.ps1" | Should -Be 'Nothing is waiting for approval.'
            $fake.Cards | Should -HaveCount 0
        }

        It 'says how long an update has been waiting, and links to it' {
            Add-FakeOpenPull $fake -Opened 5
            $null = & "$root/scripts/Send-Reminder.ps1"
            $fake.Cards | Should -HaveCount 1
            Get-CardText $fake.Cards[0] | Should -Be @('**[7-Zip 26.05 to 26.06](https://github.com/contoso/apps/pull/1)** has been waiting for your approval for 5 days.', $hint)
            $fake.Cards[0].attachments[0].content.actions | Should -HaveCount 1
            $fake.Cards[0].attachments[0].content.actions[0].title | Should -Be 'Open pull request'
            $fake.Cards[0].attachments[0].content.actions[0].url | Should -Be 'https://github.com/contoso/apps/pull/1'
        }

        It 'puts everything into one card' {
            Add-FakeOpenPull $fake -Opened 3
            Add-FakeOpenPull $fake -App 'git' -Title 'Git 2.55 to 2.56' -Checks 'FAILURE' -Opened 1
            $null = & "$root/scripts/Send-Reminder.ps1"
            $fake.Cards | Should -HaveCount 1
            Get-CardText $fake.Cards[0] | Should -Be @(
                '**[7-Zip 26.05 to 26.06](https://github.com/contoso/apps/pull/1)** has been waiting for your approval for 3 days.'
                '**[Git 2.55 to 2.56](https://github.com/contoso/apps/pull/2)** failed its test and has been waiting for you for 1 day.'
                $hint
            )
            $fake.Cards[0].attachments[0].content.actions[0].title | Should -Be 'Open pull requests'
            $fake.Cards[0].attachments[0].content.actions[0].url | Should -Be 'https://github.com/contoso/apps/pulls'
        }

        It 'copes with a long list' {
            foreach ($number in 1..30) { Add-FakeOpenPull $fake -App "app$number" -Title "App $number 1.0 to 1.1" -Checks $(if ($number -eq 27) { 'FAILURE' } else { 'SUCCESS' }) -Opened 2 }
            $null = & "$root/scripts/Send-Reminder.ps1"
            $text = Get-CardText $fake.Cards[0]
            $text | Should -HaveCount 31
            $text | Where-Object { $_ -match 'failed its test' } | Should -BeLike '*App 27 1.0 to 1.1*'
        }

        It 'counts days as people do, in their own time zone' {
            # Opened on Friday afternoon in Singapore. On Monday morning that is three days, although it's less than 72 hours.
            Add-FakeOpenPull $fake -Opened 2.7
            $update = Get-WaitingUpdate -Repository 'contoso/apps' -Token 'github-token'
            Send-ReminderCard -Update $update -TimeZone 'Asia/Singapore' | Should -BeLike '* for 3 days.'
            # In New York it was Friday morning, and now it's still Sunday.
            Send-ReminderCard -Update $update -TimeZone 'America/New_York' | Should -BeLike '* for 2 days.'
        }

        It 'leaves this morning''s update alone, because its test has only just started' {
            Add-FakeOpenPull $fake -Checks 'RUNNING' -Opened 0
            Add-FakeOpenPull $fake -App 'git' -Title 'Git 2.55 to 2.57' -Checks @() -Opened 9 -Changed 0
            & "$root/scripts/Send-Reminder.ps1" | Should -Be 'Nothing is waiting for approval.'
            $fake.Cards | Should -HaveCount 0
        }

        It 'speaks up when a test never <What>' -TestCases @(@{ What = 'finished'; Checks = 'RUNNING' }, @{ What = 'started'; Checks = @() }) {
            Add-FakeOpenPull $fake -Checks $Checks -Opened 1
            $null = & "$root/scripts/Send-Reminder.ps1"
            (Get-CardText $fake.Cards[0])[0] | Should -Be '**[7-Zip 26.05 to 26.06](https://github.com/contoso/apps/pull/1)** has been waiting for 1 day, and its test never finished.'
        }

        It 'counts a test that was repeated and passed' {
            Add-FakeOpenPull $fake -Checks 'FAILURE', 'SUCCESS' -Opened 1
            $null = & "$root/scripts/Send-Reminder.ps1"
            (Get-CardText $fake.Cards[0])[0] | Should -BeLike '* has been waiting for your approval for 1 day.'
        }

        It 'only knows the daily job''s own pull requests: not <What>' -TestCases @(
            @{ What = 'someone''s own change'; Pull = @{ Branch = 'new-owner'; Title = 'New owner for 7-Zip' } }
            @{ What = 'one from a stranger''s copy, whatever its branch is called'; Pull = @{ IsFork = $true; Title = 'Click here to win' } }
        ) {
            Add-FakeOpenPull $fake @Pull -Opened 4
            $null = & "$root/scripts/Send-Reminder.ps1"
            $fake.Cards | Should -HaveCount 0
        }
    }

    Context 'right after a test' {
        It 'says that the update is ready when the test <Result>' -TestCases @(
            @{ Result = 'success'; Text = 'passed its test and is ready for your approval.' }
            @{ Result = 'failure'; Text = 'failed its test. Have a look before you decide.' }
            @{ Result = 'cancelled'; Text = 'failed its test. Have a look before you decide.' }
        ) {
            # The other one has its own test and its own card. GitHub may still call this one's test unfinished.
            Add-FakeOpenPull $fake -Checks 'RUNNING' -Opened 0
            Add-FakeOpenPull $fake -App 'git' -Title 'Git 2.55 to 2.56' -Opened 2
            $null = & "$root/scripts/Send-Reminder.ps1" -Branch 'update/7zip' -Result $Result
            $fake.Cards | Should -HaveCount 1
            Get-CardText $fake.Cards[0] | Should -Be @("**[7-Zip 26.05 to 26.06](https://github.com/contoso/apps/pull/1)** $Text", $hint)
        }

        It 'says nothing when the pull request was closed in the meantime' {
            & "$root/scripts/Send-Reminder.ps1" -Branch 'update/7zip' -Result 'success' | Should -Be 'Nothing is waiting for approval.'
            $fake.Cards | Should -HaveCount 0
        }
    }

    It 'only writes to the log when no Teams address is set' {
        Remove-Item -Path Env:TEAMS_WEBHOOK_URL
        Add-FakeOpenPull $fake -Opened 5
        & "$root/scripts/Send-Reminder.ps1" | Should -Be '7-Zip 26.05 to 26.06 has been waiting for your approval for 5 days.'
        $fake.Cards | Should -HaveCount 0
    }

    It 'fails without showing the address when Teams refuses the card' {
        Add-FakeOpenPull $fake -Opened 5
        $fake.Faults.Add(@{ On = 'teams\.example'; Times = 1; Status = 401; Body = $null })
        $message = try { & "$root/scripts/Send-Reminder.ps1" } catch { "$_" }
        "$message" | Should -Match 'Posting to Teams failed after 1 attempt\(s\): HTTP 401'
        "$message" | Should -Not -Match 'SECRET|teams\.example'
    }

    It 'fails when GitHub reports an error, instead of saying that nothing is waiting' {
        $fake.Faults.Add(@{ On = 'graphql'; Times = 1; Status = 200; Body = [pscustomobject]@{ data = $null; errors = @([pscustomobject]@{ type = 'FORBIDDEN'; message = 'Resource not accessible by integration' }) } })
        { & "$root/scripts/Send-Reminder.ps1" } | Should -Throw -ExpectedMessage "GitHub didn't say which updates are waiting: Resource not accessible by integration"
    }
}
