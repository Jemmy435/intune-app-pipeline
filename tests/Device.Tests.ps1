# The script that runs on the laptops, with a made-up registry and made-up programs. Runs everywhere, and in the CI also in
# Windows PowerShell 5.1. The real registry and real programs come in tests/windows and scripts/Test-App.ps1.

BeforeAll {
    . (Join-Path -Path $PSScriptRoot -ChildPath '../src/device/App.ps1')

    # Stand-ins. $pc is the laptop: what's installed, what's running, and what was started.
    function Get-ChildItem { param($Path) $null = $Path; $pc.Registry }
    function Test-Path { param($Path) @($pc.Registry | Where-Object { $_.PSPath -eq $Path }).Count -gt 0 }
    function Start-Sleep { param($Seconds) $null = $Seconds; $pc.Sleeps++; if ($pc.OnSleep) { & $pc.OnSleep } }
    function Get-Process { param($Name) $pc.Running | Where-Object { $Name -contains $_.ProcessName } }
    function Stop-Process { param([switch]$Force) $null = $Force; $input | ForEach-Object { $pc.Closed += $_.ProcessName } }
    function Write-AppLog { param($Text) $pc.Log += $Text }
    function Invoke-Program {
        param($File, $Arguments)
        $pc.Started += "$File $Arguments".Trim()
        if ($pc.OnStart) { & $pc.OnStart }
        $pc.ExitCode
    }

    function New-Entry {
        param([string]$Name, [string]$Version, [string]$Id = 'TheApp', [hashtable]$More = @{})
        $value = @{ DisplayName = $Name; DisplayVersion = $Version }
        foreach ($key in $More.Keys) { $value[$key] = $More[$key] }
        $entry = New-Object -TypeName PSObject -Property @{ PSChildName = $Id; PSPath = "Registry::$Id"; Value = $value }
        $entry | Add-Member -MemberType ScriptMethod -Name GetValue -Value { param($Name) $this.Value[$Name] } -PassThru
    }
}

Describe 'Compare-AppVersion' {
    It '<Left> compared with <Right> is <Expected>' -TestCases @(
        @{ Left = '26.05'; Right = '26.06'; Expected = -1 }
        @{ Left = '26.10'; Right = '26.9'; Expected = 1 }
        @{ Left = '26.06'; Right = '26.06.00.0'; Expected = 0 }
        @{ Left = '2.56.1.windows.2'; Right = '2.56.1.2'; Expected = 0 }
        @{ Left = '8.9.9'; Right = '8.9.9.1'; Expected = -1 }
        @{ Left = ''; Right = '1.0'; Expected = -1 }
        @{ Left = '2026.12.21.123456789012'; Right = '2026.12.21.123456789013'; Expected = -1 }
    ) {
        param($Left, $Right, $Expected)
        Compare-AppVersion -Left $Left -Right $Right | Should -Be $Expected
    }
}

Describe 'What is installed' {
    BeforeEach {
        $pc = @{ Registry = @(); Running = @(); Closed = @(); Started = @(); Log = @(); Sleeps = 0; ExitCode = 0; OnStart = $null; OnSleep = $null }
        $app = @{ Name = 'The App'; Version = '2.0'; Installed = '^The App$' }
    }

    It 'is Missing when Windows does not list it, or only lists something else' {
        Get-AppState -App $app | Should -Be 'Missing'
        $pc.Registry = @((New-Entry -Name 'The App Helper' -Version '9'), (New-Entry -Name 'The App' -Version '1' -More @{ SystemComponent = 1 }), (New-Entry -Name $null -Version '9'))
        Get-AppState -App $app | Should -Be 'Missing'
    }

    It 'is Older, or Current from the approved version on' {
        $pc.Registry = @(New-Entry -Name 'The App' -Version '1.9')
        Get-AppState -App $app | Should -Be 'Older'
        $pc.Registry = @(New-Entry -Name 'The App' -Version '2.0')
        Get-AppState -App $app | Should -Be 'Current'
        $pc.Registry = @(New-Entry -Name 'The App' -Version '2.1')
        Get-AppState -App $app | Should -Be 'Current'
    }

    It 'is Older as long as one old copy is left' {
        $pc.Registry = @((New-Entry -Name 'The App' -Version '2.0'), (New-Entry -Name 'The App' -Version '1.0' -Id 'Second'))
        Get-AppState -App $app | Should -Be 'Older'
    }
}

Describe 'Install-App' {
    BeforeEach {
        $pc = @{ Registry = @(); Running = @(); Closed = @(); Started = @(); Log = @(); Sleeps = 0; ExitCode = 0; OnStart = $null; OnSleep = $null }
        $pc.OnStart = { $pc.Registry = @(New-Entry -Name 'The App' -Version '2.0') }
        $app = @{
            Name = 'The App'; Version = '2.0'; Installed = '^The App$'; Type = 'exe'; File = 'installer.exe'; Arguments = '/S'
            Processes = @('theapp', 'helper'); WhenRunning = 'wait'; InUseCodes = @(5)
        }
        $folder = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath 'package'
    }

    It 'runs the installer with its switches' {
        Install-App -App $app -Folder $folder | Should -Be 0
        $pc.Started | Should -Be "$(Join-Path -Path $folder -ChildPath 'installer.exe') /S"
        $pc.Log[0] | Should -Be 'The App 2.0: the installer ended with 0'
    }

    It 'runs an MSI with msiexec' {
        $app.Type = 'msi'
        $app.File = 'installer.msi'
        $app.Arguments = '/qn /norestart'
        Install-App -App $app -Folder $folder | Should -Be 0
        $pc.Started[0] | Should -Match 'msiexec\.exe /i ".+installer\.msi" /qn /norestart$'
    }

    It 'waits while the app is open, without starting anything' {
        $pc.Running = @(New-Object -TypeName PSObject -Property @{ ProcessName = 'helper' })
        Install-App -App $app -Folder $folder | Should -Be 1618
        $pc.Started | Should -HaveCount 0
        $pc.Log[0] | Should -Match 'helper is open, trying again later'
    }

    It 'closes the app first when the app file says so' {
        $pc.Running = @(New-Object -TypeName PSObject -Property @{ ProcessName = 'theapp' })
        $app.WhenRunning = 'close'
        Install-App -App $app -Folder $folder | Should -Be 0
        $pc.Closed | Should -Be 'theapp'
    }

    It 'passes on that a restart is needed' {
        $pc.ExitCode = 3010
        Install-App -App $app -Folder $folder | Should -Be 3010
    }

    It 'turns the installer''s own "the app is open" into "try again later"' {
        $pc.ExitCode = 5
        $pc.OnStart = $null
        Install-App -App $app -Folder $folder | Should -Be 1618
    }

    It 'passes on a failure' {
        $pc.ExitCode = 1625
        $pc.OnStart = $null
        Install-App -App $app -Folder $folder | Should -Be 1625
    }

    It 'removes a 32-bit copy first when the app file says so, and leaves a 64-bit one to the installer' {
        $app.Remove32Bit = $true
        $app.UninstallArguments = '/S'
        $pc.Registry = @(
            New-Entry -Name 'The App' -Version '1.0' -Id 'Uninstall\new' -More @{ UninstallString = 'C:\App\uninstall.exe' }
            New-Entry -Name 'The App' -Version '1.0' -Id 'WOW6432Node\Uninstall\old' -More @{ UninstallString = 'C:\App32\uninstall.exe' }
        )
        $pc.OnStart = { $pc.Registry = if ($pc.Started.Count -eq 1) { @($pc.Registry[0]) } else { @(New-Entry -Name 'The App' -Version '2.0') } }
        Install-App -App $app -Folder $folder | Should -Be 0
        $pc.Started | Should -Be @('C:\App32\uninstall.exe  /S', "$(Join-Path -Path $folder -ChildPath 'installer.exe') /S")
    }

    It 'installs nothing when the 32-bit copy does not go away' {
        $app.Remove32Bit = $true
        $pc.Registry = @(New-Entry -Name 'The App' -Version '1.0' -Id 'WOW6432Node\Uninstall\old' -More @{ UninstallString = 'C:\App32\uninstall.exe' })
        $pc.OnStart = $null
        Install-App -App $app -Folder $folder | Should -Be 1603
        $pc.Started | Should -HaveCount 1
        $pc.Log[-1] | Should -Match "the 32-bit copy couldn't be removed"
    }

    It 'does not believe an installer that changed nothing' {
        $pc.OnStart = $null
        Install-App -App $app -Folder $folder | Should -Be 1603
        $pc.Registry = @(New-Entry -Name 'The App' -Version '1.0')
        Install-App -App $app -Folder $folder | Should -Be 1603
        $pc.Log[-1] | Should -Match "the new version isn't there"
    }
}

Describe 'Uninstall-App' {
    BeforeEach {
        $pc = @{ Registry = @(); Running = @(); Closed = @(); Started = @(); Log = @(); Sleeps = 0; ExitCode = 0; OnStart = $null; OnSleep = $null }
        $pc.OnStart = { $pc.Registry = @() }
        $app = @{ Name = 'The App'; Version = '2.0'; Installed = '^The App$'; UninstallArguments = '/S' }
    }

    It 'has nothing to do when the app is not there' {
        Uninstall-App -App $app | Should -Be 0
        $pc.Started | Should -HaveCount 0
    }

    It 'removes an MSI by its product code' {
        $pc.Registry = @(New-Entry -Name 'The App' -Version '1.0' -Id '{C0DE}' -More @{ WindowsInstaller = 1; UninstallString = 'MsiExec.exe /I{C0DE}' })
        Uninstall-App -App $app | Should -Be 0
        $pc.Started[0] | Should -Match 'msiexec\.exe /x \{C0DE\} /qn /norestart$'
    }

    It 'understands how installers write their uninstall command: <Command>' -TestCases @(
        @{ Command = '"C:\Program Files\App\uninstall.exe"'; Quiet = ''; Switches = '/S'; Expected = 'C:\Program Files\App\uninstall.exe  /S' }
        @{ Command = 'C:\Program Files\App\uninstall.exe'; Quiet = ''; Switches = '/S'; Expected = 'C:\Program Files\App\uninstall.exe  /S' }
        @{ Command = 'C:\App\uninstall.exe /all'; Quiet = 'C:\App\uninstall.exe /SILENT'; Switches = '/S'; Expected = 'C:\App\uninstall.exe /all /S' }
        @{ Command = '"C:\App\uninstall.exe"'; Quiet = '"C:\App\uninstall.exe" /SILENT'; Switches = ''; Expected = 'C:\App\uninstall.exe /SILENT' }
    ) {
        param($Command, $Quiet, $Switches, $Expected)
        $app.UninstallArguments = $Switches
        $pc.Registry = @(New-Entry -Name 'The App' -Version '1.0' -More @{ UninstallString = $Command; QuietUninstallString = $Quiet })
        Uninstall-App -App $app | Should -Be 0
        $pc.Started[0] | Should -Be $Expected
    }

    It 'waits for an uninstaller that goes on in the background' {
        $pc.Registry = @(New-Entry -Name 'The App' -Version '1.0' -More @{ UninstallString = 'C:\App\uninstall.exe' })
        $pc.OnStart = $null
        $pc.OnSleep = { if ($pc.Sleeps -eq 3) { $pc.Registry = @() } }
        Uninstall-App -App $app | Should -Be 0
        $pc.Sleeps | Should -Be 3
    }

    It 'fails when the app is still there afterwards, or has no uninstall command' {
        $pc.Registry = @(New-Entry -Name 'The App' -Version '1.0' -More @{ UninstallString = 'C:\App\uninstall.exe' })
        $pc.OnStart = $null
        Uninstall-App -App $app | Should -Be 1603
        $pc.Registry = @(New-Entry -Name 'The App' -Version '1.0')
        Uninstall-App -App $app | Should -Be 1603
        $pc.Log[-1] | Should -Match 'no uninstall command'
    }
}
