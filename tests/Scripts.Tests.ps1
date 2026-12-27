# The scripts that GitHub runs, as separate processes, with a real git repository and a stand-in for the GitHub CLI.

BeforeAll {
    $root = (Resolve-Path -Path (Join-Path -Path $PSScriptRoot -ChildPath '..')).Path
    Import-Module -Name "$root/src/AppPipeline/AppPipeline.psd1" -Force
    Import-Module -Name "$PSScriptRoot/FakeIntune.psm1" -Force
    Import-Module -Name "$PSScriptRoot/FakeWinget.psm1" -Force
}

Describe 'Find-Updates.ps1' {
    BeforeEach {
        $work = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath "find-$([guid]::NewGuid().ToString('N'))"
        $repo = "$work/repo"
        $null = New-Item -Path "$repo/apps", "$work/bin", "$work/tmp" -ItemType Directory -Force

        # A repository with two approved apps, and its origin.
        Copy-Item -Path "$root/src", "$root/scripts" -Destination $repo -Recurse
        Copy-Item -Path "$PSScriptRoot/fixtures/config.json" -Destination $repo
        Copy-Item -Path "$root/apps/app.schema.json" -Destination "$repo/apps"
        Save-AppDefinition -App (New-TestApp -Version '26.05') -Path "$repo/apps"
        Save-AppDefinition -App (New-TestApp -Key 'git' -Name 'Git' -Version '2.55') -Path "$repo/apps"
        git init --quiet --bare --initial-branch main "$work/origin.git"
        git -C $repo init --quiet --initial-branch main
        git -C $repo add --all
        git -C $repo -c user.name=test -c user.email=test@example.com commit --quiet --message 'Start'
        git -C $repo remote add origin "$work/origin.git"
        git -C $repo push --quiet origin main 2>$null
        git -C $repo fetch --quiet origin

        # winget has a newer 7-Zip. Git is up to date.
        New-FakeWinget -Path "$work/tmp/winget-pkgs"
        Add-FakeWingetVersion -Path "$work/tmp/winget-pkgs" -Version '26.05' -Released '2026-10-01'
        Add-FakeWingetVersion -Path "$work/tmp/winget-pkgs" -Version '26.06' -Released '2026-11-01'
        Add-FakeWingetVersion -Path "$work/tmp/winget-pkgs" -Key 'git' -Version '2.55' -Released '2026-10-01'

        # The stand-in writes down how it was called and knows the pull requests in prs.json.
        Set-Content -Path "$work/prs.json" -Value '[]'
        Set-Content -Path "$work/bin/gh" -Value @(
            '#!/bin/bash'
            'printf "%s\n" "$*" >> "$GH_STANDIN/calls.txt"'
            'if [ "$1 $2" = "pr list" ]; then cat "$GH_STANDIN/prs.json"; fi'
        )
        chmod +x "$work/bin/gh"

        $run = {
            param([string[]]$Argument = @())
            $before = $env:PATH, $env:TMPDIR
            $env:PATH = "$work/bin$([System.IO.Path]::PathSeparator)$env:PATH"
            $env:TMPDIR = "$work/tmp"
            $env:GH_STANDIN = $work
            $env:GITHUB_STEP_SUMMARY = "$work/summary.md"
            Set-Content -Path "$work/calls.txt" -Value ''
            Push-Location -Path $repo
            try {
                $output = & ([System.Environment]::ProcessPath) -NoLogo -NoProfile -File "$repo/scripts/Find-Updates.ps1" @Argument 2>&1 | Out-String
                [pscustomobject]@{ Code = $LASTEXITCODE; Output = $output; Calls = (Get-Content -Path "$work/calls.txt" -Raw) }
            }
            finally {
                Pop-Location
                $env:PATH, $env:TMPDIR = $before
                Remove-Item -Path Env:GH_STANDIN, Env:GITHUB_STEP_SUMMARY
            }
        }
    }
    AfterEach { Remove-Item -Path $work -Recurse -Force }

    It 'opens one pull request for the newer app and starts its test' {
        $result = & $run
        $result.Code | Should -Be 0
        $result.Calls | Should -Match 'pr create --base main --head update/7zip --title 7-Zip 26\.05 to 26\.06'
        $result.Calls | Should -Match 'workflow run checks\.yml --ref update/7zip'
        $result.Output | Should -Match '\| Git \| 2\.55 \| up to date \|'

        git -C "$work/origin.git" branch --format '%(refname:short)' | Should -Be @('main', 'update/7zip')
        git -C "$work/origin.git" diff --name-only main update/7zip | Should -Be 'apps/7zip.json'
        $new = git -C "$work/origin.git" show update/7zip:apps/7zip.json | ConvertFrom-Json
        $new.version | Should -Be '26.06'
        $new.installed.version | Should -Be '26.06'
        $new.installer.url | Should -Be 'https://vendor.example/7zip/26.06/x64.exe'
        $new.installer.sha256 | Should -Be ('B' * 64)
        $new.installer.arguments | Should -Be '/S'
        git -C "$work/origin.git" log -1 --format='%an' update/7zip | Should -Be 'github-actions[bot]'
    }

    It 'opens nothing in a dry run, but says what it found' {
        $result = & $run -Argument '-DryRun'
        $result.Code | Should -Be 0
        $result.Output | Should -Match '\| 7-Zip \| 26\.05 \| 26\.06 is available \|'
        $result.Calls.Trim() | Should -BeNullOrEmpty
        git -C "$work/origin.git" branch --format '%(refname:short)' | Should -Be 'main'
    }

    It 'does nothing while that pull request is waiting' {
        Set-Content -Path "$work/prs.json" -Value '[{"number":7,"state":"OPEN","title":"7-Zip 26.05 to 26.06"}]'
        $result = & $run
        $result.Code | Should -Be 0
        $result.Output | Should -Match '26\.06 is waiting in pull request #7'
        $result.Calls | Should -Not -Match 'pr create|PATCH|workflow run'
    }

    It 'moves the open pull request on to a newer version' {
        Set-Content -Path "$work/prs.json" -Value '[{"number":7,"state":"OPEN","title":"7-Zip 26.05 to 26.055"}]'
        $result = & $run
        $result.Calls | Should -Match 'api --method PATCH repos/\{owner\}/\{repo\}/pulls/7 -f title=7-Zip 26\.05 to 26\.06'
        $result.Calls | Should -Match 'workflow run checks\.yml --ref update/7zip'
        $result.Calls | Should -Not -Match 'pr create'
    }

    It 'does not ask again about a version that was <State>, unless someone wants that' -TestCases @(
        @{ State = 'CLOSED'; Word = 'declined' }
        @{ State = 'MERGED'; Word = 'taken back' }
    ) {
        param($State, $Word)
        Set-Content -Path "$work/prs.json" -Value "[{`"number`":7,`"state`":`"$State`",`"title`":`"7-Zip 26.05 to 26.06`"}]"
        $result = & $run
        $result.Output | Should -Match "26\.06 was $Word \(#7\), so it is skipped"
        $result.Calls | Should -Not -Match 'pr create'
        (& $run -Argument '-App', '7zip').Calls | Should -Match 'pr create'
    }

    It 'ignores a pull request from someone''s copy of the repository, whatever it is called' {
        Set-Content -Path "$work/prs.json" -Value '[{"number":8,"state":"OPEN","title":"7-Zip 26.05 to 26.06","isCrossRepository":true},{"number":7,"state":"CLOSED","title":"7-Zip 26.05 to 26.06","isCrossRepository":true}]'
        $result = & $run
        $result.Calls | Should -Match 'pr list --head update/7zip .*isCrossRepository'
        $result.Calls | Should -Match 'pr create --base main --head update/7zip'
        $result.Calls | Should -Not -Match 'PATCH'
    }

    It 'reports a changed download address, and still handles the other apps' {
        Add-FakeWingetVersion -Path "$work/tmp/winget-pkgs" -Version '26.07' -Released '2026-11-02' -Url 'https://mirror.example/7z.exe'
        Add-FakeWingetVersion -Path "$work/tmp/winget-pkgs" -Key 'git' -Version '2.56' -Released '2026-11-02'
        $result = & $run
        $result.Code | Should -Be 1
        $result.Output | Should -Match '7-Zip: 26\.07 comes from another address'
        $result.Calls | Should -Match '--head update/git --title Git 2\.55 to 2\.56'
        Get-Content -Path "$work/summary.md" -Raw | Should -Match 'Needs a look'
    }
}

Describe 'Select-TestApp.ps1' {
    BeforeAll { $folder = New-TestAppFolder }
    AfterAll { Remove-Item -Path $folder -Recurse -Force }

    It 'picks the changed apps only: <Changed>' -TestCases @(
        @{ Changed = 'README.md'; Windows = '[]'; Mac = '[]' }
        @{ Changed = 'apps/7zip.json'; Windows = '["7zip"]'; Mac = '[]' }
        @{ Changed = 'apps/7zip.json apps/git.json apps/github-cli-mac.json docs/setup.md'; Windows = '["7zip","git"]'; Mac = '["github-cli-mac"]' }
        @{ Changed = 'apps/app.schema.json'; Windows = '[]'; Mac = '[]' }
    ) {
        param($Changed, $Windows, $Mac)
        & "$root/scripts/Select-TestApp.ps1" -Platform windows -ChangedFile ($Changed -split ' ') -Path $folder | Should -Be $Windows
        & "$root/scripts/Select-TestApp.ps1" -Platform mac -ChangedFile ($Changed -split ' ') -Path $folder | Should -Be $Mac
    }

    It 'picks every app of the platform when what runs there has changed: <Platform>' -TestCases @(
        @{ Platform = 'windows'; File = 'src/device/App.ps1'; Other = 'src/AppPipeline/Public/MacPackage.ps1'; All = '["7zip","git"]' }
        @{ Platform = 'mac'; File = 'src/AppPipeline/Public/MacPackage.ps1'; Other = 'src/device/App.ps1'; All = '["github-cli-mac"]' }
    ) {
        param($Platform, $File, $Other, $All)
        $select = @{ Platform = $Platform; Path = $folder }
        & "$root/scripts/Select-TestApp.ps1" @select -All | Should -Be $All
        & "$root/scripts/Select-TestApp.ps1" @select -ChangedFile $File | Should -Be $All
        & "$root/scripts/Select-TestApp.ps1" @select -ChangedFile $Other | Should -Be '[]'
        & "$root/scripts/Select-TestApp.ps1" @select | Should -Be '[]'
    }
}

Describe 'Deploy.ps1' {
    BeforeEach {
        $fake = New-FakeIntune
        $null = New-TestConfig
        $env:TEAMS_WEBHOOK_URL = 'https://teams.example/hook?sig=SECRET'
        $env:HEARTBEAT_URL = 'https://heartbeat.example/ping/1'
        $env:GITHUB_STEP_SUMMARY = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath "summary-$([guid]::NewGuid().ToString('N')).md"
        # Files as they are in apps/, with stand-ins for their installers.
        $folder = New-TestAppFolder
        foreach ($app in Get-AppDefinition -Path $folder) { $fake.Installers[$app.installer.url] = [System.Text.Encoding]::UTF8.GetBytes($app.name) }
    }
    AfterEach {
        Remove-Item -Path $folder -Recurse -Force
        Remove-Item -Path $env:GITHUB_STEP_SUMMARY -ErrorAction SilentlyContinue
        Remove-Item -Path Env:TEAMS_WEBHOOK_URL, Env:HEARTBEAT_URL, Env:GITHUB_STEP_SUMMARY
    }

    It 'deploys, tells Teams once, and says that it is alive' {
        Remove-Item -Path "$folder/*" -Exclude 'app.schema.json'
        Save-AppDefinition -App (New-TestApp) -Path $folder
        $output = & "$root/scripts/Deploy.ps1" -Path $folder | Out-String
        $output | Should -Match '\| 7-Zip 26\.06 \| New in Company Portal \| new app \|'
        Get-FakeState -Fake $fake | Should -HaveCount 2
        $null = & "$root/scripts/Deploy.ps1" -Path $folder
        $fake.Cards | Should -HaveCount 1
        $fake.Pings | Should -Be 2
    }

    It 'says that an app will be pushed, and not that it waits in Company Portal' {
        Remove-Item -Path "$folder/*" -Exclude 'app.schema.json'
        Save-AppDefinition -App (New-TestApp -Version '26.05' -Push) -Path $folder
        $first = & "$root/scripts/Deploy.ps1" -Path $folder | Out-String
        $first | Should -Match '\| 7-Zip 26\.05 \| New, will be pushed \| new app, to the pilot first \|'
        Set-FakeResult -Fake $fake -Name 'Update: 7-Zip 26.05' -Installed 2
        $fake.Now = $fake.Now.AddDays(3)
        & "$root/scripts/Deploy.ps1" -Path $folder | Out-String | Should -Match '\| 7-Zip 26\.05 \| Pushed \| to every laptop that doesn''t have it \|'
        Save-AppDefinition -App (New-TestApp -Version '26.06' -Push) -Path $folder
        $null = & "$root/scripts/Deploy.ps1" -Path $folder
        Set-FakeResult -Fake $fake -Name 'Update: 7-Zip 26.06' -Installed 2
        $fake.Now = $fake.Now.AddDays(4) # Monday
        & "$root/scripts/Deploy.ps1" -Path $folder | Out-String | Should -Match '\| 7-Zip 26\.0[56] \| New laptops get it \| 26\.06 has reached everyone \|'
    }

    It 'shows the plan for all apps in a dry run, changes nothing and tells nobody' {
        $before = $env:GITHUB_EVENT_NAME
        $env:GITHUB_EVENT_NAME = 'schedule'
        $output = & "$root/scripts/Deploy.ps1" -Path $folder -DryRun | Out-String
        $env:GITHUB_EVENT_NAME = $before
        $output | Should -Match 'Dry run'
        $output | Should -Match 'only show the plan until the repository variable LIVE is true'
        $output | Should -Match '\| 7-Zip [\d.]+ \| Pilot started \| approved in Git \|'
        Get-Content -Path $env:GITHUB_STEP_SUMMARY -Raw | Should -Match 'New in Company Portal'
        Get-FakeWrite -Fake $fake | Should -BeNullOrEmpty
        $fake.Cards | Should -HaveCount 0
        $fake.Pings | Should -Be 0
    }

    It 'fails and tells Teams when something went wrong' {
        # These installers aren't the approved files, so every app has to be refused.
        { & "$root/scripts/Deploy.ps1" -Path $folder } | Should -Throw -ExpectedMessage '*problem(s). Everything else was handled.'
        $fake.Apps.Count | Should -Be 0
        $fake.Cards | Should -HaveCount 1
        $fake.Cards[0].attachments[0].content.body[1].text | Should -Match "^Failed: .*isn't the approved file"
        $fake.Pings | Should -Be 0
    }

    It 'wants both an app and an action, and an app that exists' {
        { & "$root/scripts/Deploy.ps1" -Path $folder -App '7zip' } | Should -Throw -ExpectedMessage '*give both the app and the action*'
        { & "$root/scripts/Deploy.ps1" -Path $folder -Action 'promote' } | Should -Throw -ExpectedMessage '*give both the app and the action*'
        { & "$root/scripts/Deploy.ps1" -Path $folder -App 'chrome' -Action 'promote' } | Should -Throw -ExpectedMessage 'There is no apps/chrome.json.'
    }
}
