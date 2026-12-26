# Only what came through a tested pull request may be deployed. With a real git repository and a GitHub in memory.

BeforeAll {
    $root = (Resolve-Path -Path (Join-Path -Path $PSScriptRoot -ChildPath '..')).Path
    Import-Module -Name "$root/src/AppPipeline/AppPipeline.psd1" -Force
    Import-Module -Name "$PSScriptRoot/FakeIntune.psm1" -Force

    function Invoke-Git {
        $output = git -C $repo -c user.name=test -c user.email=test@example.com @args 2>&1
        if ($LASTEXITCODE) { throw "git $args`: $output" }
        $output
    }

    function Save-Change {
        # Commits a change to these files. With a pull request, GitHub knows where it came from.
        param([string[]]$File, $Pull)
        foreach ($name in $File) {
            $null = New-Item -Path (Split-Path -Path "$repo/$name") -ItemType Directory -Force
            Add-Content -Path "$repo/$name" -Value ' '
        }
        Invoke-Git add --all
        Invoke-Git commit --quiet --message "Change $File"
        $commit = Invoke-Git rev-parse HEAD
        if ($Pull) { $fake.Pulls[$commit] = @($Pull) }
        $commit
    }

    function Find-Change {
        param([string]$Since = $start)
        Get-UnapprovedChange -Folder $repo -App '7zip', 'git' -Repository 'contoso/apps' -Token 'github-token' -Since $Since
    }
}

Describe 'Get-UnapprovedChange' {
    BeforeEach {
        $fake = New-FakeIntune
        $repo = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath "approval-$([guid]::NewGuid().ToString('N'))"
        $null = New-Item -Path $repo -ItemType Directory
        git init --quiet --initial-branch main $repo
        $start = Save-Change 'apps/7zip.json', 'apps/git.json', 'apps/app.schema.json', 'src/code.ps1', 'config.json', 'README.md'
    }
    AfterEach { Remove-Item -Path $repo -Recurse -Force }

    It 'is happy when everything came through tested pull requests' {
        $null = Save-Change 'apps/7zip.json' -Pull (New-FakePull 1)
        $null = Save-Change 'apps/git.json', 'src/code.ps1' -Pull (New-FakePull 2 -Checks 'FAILURE', 'SUCCESS')
        $found = Find-Change
        $found.Everything | Should -BeNullOrEmpty
        $found.Apps.Count | Should -Be 0
        $fake.Requests | Should -HaveCount 2 # where the commits came from, and how the tests ended
    }

    It 'asks nothing when nothing changed, or only documents' {
        $null = Save-Change 'README.md', 'docs/setup.md'
        $found = Find-Change
        $found.Everything | Should -BeNullOrEmpty
        $found.Apps.Count | Should -Be 0
        $fake.Requests | Should -HaveCount 0
    }

    It 'leaves out only the app that was changed on main directly, also when a good change came after it' {
        $commit = Save-Change 'apps/7zip.json'
        $null = Save-Change 'apps/7zip.json', 'apps/git.json' -Pull (New-FakePull 3)
        $found = Find-Change
        $found.Everything | Should -BeNullOrEmpty
        $found.Apps.Keys | Should -Be '7zip'
        $found.Apps['7zip'] | Should -Be "[$($commit.Substring(0, 7))](https://github.com/contoso/apps/commit/$commit) didn't come from a merged pull request."
    }

    It 'stops everything when <File> was changed on main directly' -TestCases @(
        @{ File = 'src/code.ps1' }, @{ File = 'config.json' }, @{ File = 'apps/app.schema.json' }, @{ File = '.github/workflows/deploy.yml' }, @{ File = 'src/README.md' }
    ) {
        $null = Save-Change $File
        $null = Save-Change 'src/other.ps1' -Pull (New-FakePull 4)
        $found = Find-Change
        $found.Everything | Should -HaveCount 1
        $found.Everything | Should -BeLike "*didn't come from a merged pull request."
        $found.Apps.Count | Should -Be 0
    }

    It 'refuses a pull request <What>' -TestCases @(
        @{ What = 'that a bot merged'; Pull = @{ MergedBy = 'Bot' }; Message = "*pull/5) wasn't merged by a person." }
        @{ What = 'without checks'; Pull = @{ Checks = @() }; Message = '*pull/5) was merged without any checks.' }
        @{ What = 'with failed checks'; Pull = @{ Checks = 'FAILURE' }; Message = "*pull/5) was merged, but its checks aren't green." }
        @{ What = 'with skipped checks'; Pull = @{ Checks = 'SKIPPED' }; Message = "*pull/5) was merged, but its checks aren't green." }
        @{ What = 'whose checks still run'; Pull = @{ Checks = 'RUNNING' }; Message = "*pull/5) was merged while its checks are still running. Start this job again when they're green." }
        @{ What = 'whose failed checks run again'; Pull = @{ Checks = 'FAILURE', 'RUNNING' }; Message = '*pull/5) was merged while its checks are still running.*' }
        @{ What = 'that something else than GitHub Actions checked'; Pull = @{ CheckedBy = 'other-app' }; Message = '*pull/5) was merged without any checks.' }
        @{ What = 'for another branch'; Pull = @{ Base = 'test' }; Message = "*didn't come from a merged pull request." }
        @{ What = 'that is still open'; Pull = @{ Merged = $false }; Message = "*didn't come from a merged pull request." }
    ) {
        $null = Save-Change 'apps/git.json' -Pull (New-FakePull 5 @Pull)
        $found = Find-Change
        $found.Everything | Should -BeNullOrEmpty
        $found.Apps['git'] | Should -HaveCount 1
        $found.Apps['git'] | Should -BeLike $Message
    }

    It 'waits a moment for a merge that GitHub has not connected with its pull request yet' {
        $commit = Save-Change 'apps/git.json'
        $pull = New-FakePull 6
        # The first two answers don't know the pull request yet.
        Register-PipelineTransport -Send {
            param([hashtable]$Request)
            if ($fake.Requests.Count -eq 2) { $fake.Pulls[$commit] = @($pull) }
            & (Get-Module -Name FakeIntune) { param($Fake, $Request) Invoke-FakeIntune -Fake $Fake -Request $Request } $fake $Request
        }.GetNewClosure()
        (Find-Change).Apps.Count | Should -Be 0
        $fake.Requests | Should -HaveCount 4
    }

    It 'keeps the commits apart when there are more than fit in one question' {
        foreach ($number in 1..60) { $null = Save-Change 'apps/7zip.json' -Pull (New-FakePull $number) }
        # git lists the newest first, so this one is in the second question.
        $wrong = Invoke-Git rev-parse 'HEAD~55'
        $fake.Pulls[$wrong] = @(New-FakePull 5 -Checks 'FAILURE')
        (Find-Change).Apps['7zip'] | Should -Be "[Pull request 5](https://github.com/contoso/apps/pull/5) was merged, but its checks aren't green."
        $fake.Requests | Should -HaveCount 8 # 50 and 10 commits, then 6 times 10 tests
    }

    It 'comes back later when GitHub asks for a break' {
        $null = Save-Change 'apps/git.json' -Pull (New-FakePull 8)
        $fake.Faults.Add(@{ On = 'graphql'; Times = 1; Status = 403; Headers = @{ 'Retry-After' = '60' } })
        (Find-Change).Apps.Count | Should -Be 0
        $fake.Requests | Should -HaveCount 3
    }

    It 'looks at every commit of a branch that was merged as it is, and gives one reason for all of them' {
        $pull = New-FakePull 7 -Checks 'FAILURE'
        Invoke-Git switch --quiet --create change
        $null = Save-Change 'apps/git.json' -Pull $pull
        $null = Save-Change 'apps/git.json', 'src/code.ps1' -Pull $pull
        Invoke-Git switch --quiet main
        $null = Save-Change 'apps/7zip.json', 'config.json' -Pull (New-FakePull 8)
        Invoke-Git merge --quiet --no-ff --no-edit change
        $fake.Pulls[(Invoke-Git rev-parse HEAD)] = @($pull)
        $found = Find-Change
        $found.Apps.Keys | Should -Be 'git'
        $found.Apps['git'] | Should -HaveCount 1
        $found.Everything | Should -HaveCount 1
    }

    It 'stops everything when nobody knows what is approved: <What>' -TestCases @(
        @{ What = 'no commit'; Since = ''; Message = 'The repository variable APPROVED_COMMIT is missing*' }
        @{ What = 'not on main'; Since = '1234567890123456789012345678901234567890'; Message = "The approved commit 1234567890123456789012345678901234567890 isn't part of main any more*" }
    ) {
        (Find-Change -Since $Since).Everything | Should -BeLike $Message
        $fake.Requests | Should -HaveCount 0
    }

    It 'fails when GitHub reports an error, which GraphQL does with HTTP 200' {
        $null = Save-Change 'apps/git.json' -Pull (New-FakePull 9)
        $fake.Faults.Add(@{ On = 'graphql'; Times = 1; Status = 200; Body = [pscustomobject]@{ data = $null; errors = @([pscustomobject]@{ type = 'FORBIDDEN'; message = 'Resource not accessible by integration' }) } })
        { Find-Change } | Should -Throw -ExpectedMessage "GitHub didn't say where the commits on main came from: Resource not accessible by integration"
    }
}

Describe 'Deploy.ps1 -RequireApproval' {
    BeforeEach {
        # A copy of the repository with two apps and its own history. The fake is connected to the module in that copy.
        $repo = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath "approval-$([guid]::NewGuid().ToString('N'))"
        $null = New-Item -Path "$repo/apps" -ItemType Directory
        Copy-Item -Path "$root/src", "$root/scripts" -Destination $repo -Recurse
        Copy-Item -Path "$PSScriptRoot/fixtures/config.json" -Destination $repo
        Copy-Item -Path "$root/apps/app.schema.json" -Destination "$repo/apps"
        Save-AppDefinition -App (New-TestApp) -Path "$repo/apps"
        Save-AppDefinition -App (New-TestApp -Key 'git' -Name 'Git' -Version '2.55') -Path "$repo/apps"
        git init --quiet --initial-branch main $repo
        Import-Module -Name "$repo/src/AppPipeline/AppPipeline.psd1" -Force
        $fake = New-FakeIntune
        $null = New-TestConfig
        # GitHub sets some of these for its own jobs, so they get their values back afterwards.
        $before = [ordered]@{}
        foreach ($name in 'APPROVED_COMMIT', 'GITHUB_REPOSITORY', 'GITHUB_TOKEN', 'GITHUB_STEP_SUMMARY', 'TEAMS_WEBHOOK_URL') { $before[$name] = [Environment]::GetEnvironmentVariable($name) }
        $env:APPROVED_COMMIT = Save-Change 'README.md'
        $env:GITHUB_REPOSITORY = 'contoso/apps'
        $env:GITHUB_TOKEN = 'github-token'
        $env:GITHUB_STEP_SUMMARY = "$repo/summary.md"
        $env:TEAMS_WEBHOOK_URL = 'https://teams.example/hook?sig=SECRET'
    }
    AfterEach {
        foreach ($name in $before.Keys) {
            Remove-Item -Path "Env:$name" -ErrorAction SilentlyContinue
            if ($before[$name]) { Set-Item -Path "Env:$name" -Value $before[$name] }
        }
        Remove-Item -Path $repo -Recurse -Force
        Import-Module -Name "$root/src/AppPipeline/AppPipeline.psd1" -Force
    }

    It 'deploys what is approved' {
        $null = Save-Change 'apps/7zip.json' -Pull (New-FakePull 1)
        & "$repo/scripts/Deploy.ps1" -RequireApproval | Out-String | Should -Not -Match 'Failed|gh variable set'
        Get-FakeState -Fake $fake | Should -HaveCount 4
    }

    It 'leaves out an app that was changed on main directly, handles the others and says how to approve it' {
        $commit = Save-Change 'apps/7zip.json'
        $output = & { try { & "$repo/scripts/Deploy.ps1" -RequireApproval } catch { "THROWN $_" } } | Out-String
        $output | Should -Match "\*\*Failed:\*\* 7-Zip: \[$($commit.Substring(0, 7))\]\(https://github\.com/contoso/apps/commit/$commit\) didn't come from a merged pull request\."
        $output | Should -Match "(?m)^    gh variable set APPROVED_COMMIT --repo contoso/apps --body $commit\r?$"
        $output | Should -Match 'THROWN 1 problem\(s\)\. Everything else was handled\.'
        Get-Content -Path "$repo/summary.md" -Raw | Should -Match 'gh variable set APPROVED_COMMIT'
        Get-FakeState -Fake $fake | Should -HaveCount 2
        Get-FakeState -Fake $fake | Should -Not -Match '7-Zip'
        $fake.Cards | Should -HaveCount 1

        # Approved by hand: the next run takes it along.
        $env:APPROVED_COMMIT = $commit
        $null = & "$repo/scripts/Deploy.ps1" -RequireApproval
        Get-FakeState -Fake $fake | Should -HaveCount 4
    }

    It 'does not even sign in when the code was changed on main directly<Mode>' -TestCases @(
        @{ Mode = ''; Switches = @{}; Cards = 1 }
        @{ Mode = ' (dry run)'; Switches = @{ DryRun = $true }; Cards = 0 }
    ) {
        $null = Save-Change 'src/AppPipeline/Public/Plan.ps1'
        { & "$repo/scripts/Deploy.ps1" -RequireApproval @Switches } | Should -Throw -ExpectedMessage "Nothing was deployed, because the code or the settings on main didn't come through a tested pull request."
        $fake.Requests | Where-Object { $_ -notmatch 'api\.github\.com/graphql|teams\.example' } | Should -BeNullOrEmpty
        $fake.Cards | Should -HaveCount $Cards
        if ($Cards) { $fake.Cards[0].attachments[0].content.body[1].text | Should -Match "^Failed: \[\w{7}\]\(.+\) didn't come from a merged pull request\.$" }
    }
}
