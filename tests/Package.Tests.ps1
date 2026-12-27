# What a laptop gets: the scripts, the package around them, and its encryption.

BeforeAll {
    Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath '../src/AppPipeline/AppPipeline.psd1') -Force
    Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath 'FakeIntune.psm1') -Force
    $folder = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath "package-$([guid]::NewGuid().ToString('N'))"
    $null = New-Item -Path $folder -ItemType Directory
}

AfterAll {
    Remove-Item -Path $folder -Recurse -Force
}

Describe 'Downloads' {
    BeforeAll {
        function Get-Download {
            # Downloads the test app from a server that gives these answers, one after the other. Returns how often it was asked.
            param([object[]]$Answer)

            $server = @{ Asked = 0 }
            Register-PipelineTransport -Send { throw 'No request expected.' } -Download {
                param([string]$Uri, [string]$Path)
                $null = $Uri
                $now = $Answer[[math]::Min($server.Asked, $Answer.Count - 1)]
                $server.Asked++
                if ($now -is [int]) {
                    throw [Microsoft.PowerShell.Commands.HttpResponseException]::new("status $now", [System.Net.Http.HttpResponseMessage]::new($now))
                }
                [System.IO.File]::WriteAllBytes($Path, (Get-TestInstaller -Name $now -Version '26.06'))
                if ($now -eq 'half') { throw 'The response ended prematurely. (ResponseEnded)' }
            }.GetNewClosure()
            $ended = 'ok'
            try { Save-Installer -App (New-TestApp) -Path "$folder/download.exe" } catch { $ended = $_.Exception.Message }
            [pscustomobject]@{ Asked = $server.Asked; Ended = $ended }
        }
    }
    AfterAll { Initialize-PipelineTransport }

    It 'tries again when the server is busy, and when a download stops halfway' {
        $download = Get-Download -Answer 503, 'half', '7-Zip'
        $download.Ended | Should -Be 'ok'
        $download.Asked | Should -Be 3
    }

    It 'gives up after four times' {
        $download = Get-Download -Answer 503
        $download.Ended | Should -Be 'status 503'
        $download.Asked | Should -Be 4
    }

    It 'does not ask again for a file that is gone, or one that is not the approved file' {
        (Get-Download -Answer 404).Asked | Should -Be 1
        $download = Get-Download -Answer 'something else'
        $download.Asked | Should -Be 1
        $download.Ended | Should -Match "isn't the approved file"
    }
}

Describe 'Encryption' {
    It 'is the same as in Microsoft''s own packaging tool: one piece of code opens both' {
        # This package was made with the Microsoft Win32 Content Prep Tool 1.8.7.
        $theirs = Join-Path -Path $PSScriptRoot -ChildPath 'fixtures/microsoft-package'
        $info = ([xml](Get-Content -Path "$theirs/Detection.xml" -Raw)).ApplicationInfo.EncryptionInfo
        $keys = @{}
        foreach ($item in $info.ChildNodes) { $keys[$item.LocalName] = $item.InnerText }
        $files = Open-TestPackage -Bytes ([System.IO.File]::ReadAllBytes("$theirs/IntunePackage.intunewin")) -Key $keys
        [System.Text.Encoding]::UTF8.GetString($files['App.ps1']) | Should -Match '^Made by the Microsoft'

        [System.IO.File]::WriteAllText("$folder/plain.txt", 'x' * 1000)
        Compress-Archive -Path "$folder/plain.txt" -DestinationPath "$folder/plain.zip"
        $keys = Protect-PackageContent -Path "$folder/plain.zip" -Destination "$folder/plain.intunewin"
        $files = Open-TestPackage -Bytes ([System.IO.File]::ReadAllBytes("$folder/plain.intunewin")) -Key $keys
        $files['plain.txt'].Length | Should -Be 1000
        ($keys.Keys | Sort-Object) -join ' ' | Should -Be (($info.ChildNodes.LocalName | Sort-Object) -join ' ')
    }

    It 'uses new keys every time' {
        $first = Protect-PackageContent -Path "$folder/plain.zip" -Destination "$folder/a.intunewin"
        $second = Protect-PackageContent -Path "$folder/plain.zip" -Destination "$folder/b.intunewin"
        foreach ($name in 'encryptionKey', 'macKey', 'initializationVector') { $first[$name] -eq $second[$name] | Should -BeFalse }
        $first.fileDigest | Should -Be $second.fileDigest
    }
}

Describe 'Scripts for the laptops' {
    It 'is valid PowerShell in every mode: <Mode>' -TestCases @(@{ Mode = 'DetectVersion' }, @{ Mode = 'DetectAny' }, @{ Mode = 'Require' }, @{ Mode = 'Deploy' }) {
        param($Mode)
        foreach ($app in Get-AppDefinition -Path (Join-Path -Path $PSScriptRoot -ChildPath '../apps') | Where-Object platform -eq 'windows') {
            $errors = $null
            $text = ConvertTo-DeviceScript -App $app -Mode $Mode
            $null = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$null, [ref]$errors)
            $errors | Should -BeNullOrEmpty
            $text -replace "`r`n" | Should -Not -Match '[\r\n]'
        }
    }

    It 'keeps values from the app file inside their quotes' {
        $app = New-TestApp -Name "Bob's `$(calc) `"App`"" -Arguments "/D='x'; Remove-Item C:\"
        $tree = [System.Management.Automation.Language.Parser]::ParseInput((ConvertTo-DeviceScript -App $app -Mode Deploy), [ref]$null, [ref]$null)
        $values = $tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true).Value
        $values -ccontains $app.name | Should -BeTrue
        $values -ccontains $app.installer.arguments | Should -BeTrue
        $tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'calc' }, $true) | Should -BeNullOrEmpty
    }

    It 'passes on what the app file says, as values and not as code' {
        $app = New-TestApp
        $app | Add-Member -NotePropertyMembers @{ processes = @('one', 'two'); inUseCodes = @(5, 7); whenRunning = 'close'; remove32Bit = $true } -Force
        $read = {
            $tree = [System.Management.Automation.Language.Parser]::ParseInput((ConvertTo-DeviceScript -App $app -Mode Deploy), [ref]$null, [ref]$null)
            $tree.Find({ param($node) $node -is [System.Management.Automation.Language.HashtableAst] }, $true).SafeGetValue()
        }
        $detail = & $read
        $detail.Processes | Should -Be @('one', 'two')
        $detail.InUseCodes | Should -Be @(5, 7)
        $detail.WhenRunning | Should -Be 'close'
        $detail.Remove32Bit | Should -BeTrue
        $app.remove32Bit = $false
        (& $read).Remove32Bit | Should -BeFalse
    }

    It 'refuses characters that PowerShell could read as a closing quote' {
        { ConvertTo-DeviceScript -App (New-TestApp -Name "A$([char]0x2019)B") -Mode Deploy } | Should -Throw -ExpectedMessage '*curly quotes*'
        { ConvertTo-DeviceScript -App (New-TestApp -Arguments "/S`n/X") -Mode Deploy } | Should -Throw -ExpectedMessage '*Control characters*'
    }
}

Describe 'The fingerprint of a package' {
    It 'changes with everything that reaches a laptop, and with nothing else' {
        $before = Get-AppBuildId -App (New-TestApp)
        Get-AppBuildId -App (New-TestApp) | Should -Be $before
        Get-AppBuildId -App (New-TestApp -Arguments '/S /L') | Should -Not -Be $before
        Get-AppBuildId -App (New-TestApp -Version '26.07') | Should -Not -Be $before
        $app = New-TestApp
        $app.description = 'Another text'
        Get-AppBuildId -App $app | Should -Be $before
        Get-AppBuildId -App $app -WithPortalText | Should -Not -Be (Get-AppBuildId -App (New-TestApp) -WithPortalText)
    }
}

Describe 'Teams card' {
    BeforeEach { $fake = New-FakeIntune }

    It 'puts what needs a person first, in red' {
        $entry = [pscustomobject]@{ Version = '26.06' }
        Send-TeamsCard -Url 'https://teams.example/hook?sig=SECRET' -RunUrl 'https://github.example/run/1' -Report ([pscustomobject]@{
                Steps    = @(
                    [pscustomobject]@{ App = 'git'; Title = 'Git 2.56'; Action = 'StartPilot'; Entry = $null; Reason = 'approved in Git' }
                    [pscustomobject]@{ App = '7zip'; Title = '7-Zip 26.06'; Action = 'Stop'; Entry = $entry; Reason = '1 laptop failed (0x80070643), 2 laptops up to date' }
                    [pscustomobject]@{ App = 'gh'; Title = 'GitHub CLI 2.1'; Action = 'Wait'; Entry = $entry; Reason = 'day 1 of 3' }
                )
                Problems = @('Notepad++: the download failed')
            })
        $card = $fake.Cards[0].attachments[0].content
        $card.body.text | Should -Be @(
            'App updates'
            '**7-Zip 26.06** was stopped: 1 laptop failed (0x80070643), 2 laptops up to date.'
            'Failed: Notepad++: the download failed'
            '**Git 2.56** is going to the pilot.'
        )
        @($card.body | Where-Object color).Count | Should -Be 2
        $card.body[1].color | Should -Be 'Attention'
        $card.actions[0].url | Should -Be 'https://github.example/run/1'
    }

    It 'says who gets an app that every laptop should have' {
        $step = { param($Action, $Ring, $Reason) [pscustomobject]@{ App = '7zip'; Title = '7-Zip 26.06'; Action = $Action; Entry = $null; Reason = $Reason; Ring = $Ring } }
        Send-TeamsCard -Url 'https://teams.example/hook' -Report ([pscustomobject]@{
                Steps    = @(
                    & $step 'AddToPortal' 'portal' 'new app'
                    & $step 'AddToPortal' 'pilot' 'new app'
                    & $step 'AddToPortal' 'everyone' 'new app'
                    & $step 'RefreshPortal' 'portal' '26.06 has reached everyone'
                    & $step 'RefreshPortal' 'everyone' '26.06 has reached everyone'
                    & $step 'Push' 'everyone' 'to every laptop that doesn''t have it'
                    & $step 'Offer' 'portal' 'the app file doesn''t say push any more'
                )
                Problems = @()
            })
        $fake.Cards[0].attachments[0].content.body.text | Select-Object -Skip 1 | Should -Be @(
            '**7-Zip 26.06** is new in Company Portal.'
            '**7-Zip 26.06** is new. The pilot gets it first, then every laptop.'
            '**7-Zip 26.06** is new. Every laptop that doesn''t have it gets it.'
            '**7-Zip 26.06** is now the version in Company Portal.'
            '**7-Zip 26.06** is now the version that new laptops get.'
            '**7-Zip 26.06** is now pushed: to every laptop that doesn''t have it.'
            '**7-Zip 26.06** is no longer pushed. People find it in Company Portal.'
        )
    }

    It 'stays quiet when nothing happened' {
        Send-TeamsCard -Url 'https://teams.example/hook' -Report ([pscustomobject]@{
                Steps = @([pscustomobject]@{ App = 'git'; Title = 'Git 2.56'; Action = 'Done'; Entry = $null; Reason = 'finished' }); Problems = @()
            })
        $fake.Cards | Should -HaveCount 0
    }
}
