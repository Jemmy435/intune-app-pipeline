# The laptop script with the real registry and real programs, in Windows PowerShell 5.1. Changes the machine it runs on.
# A copy of cmd.exe plays the installer: what it does and how it ends is written in a small batch file.

BeforeAll {
    $root = (Resolve-Path -Path (Join-Path -Path $PSScriptRoot -ChildPath '..\..')).Path
    . "$root\src\device\App.ps1"
    $folder = Join-Path -Path $env:TEMP -ChildPath 'app pipeline test'
    $uninstall = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\AppPipelineTest'
    $uninstall32 = 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\AppPipelineTest'

    function Set-Installer {
        # Writes what the installer does: which version it registers, and its exit code.
        param([string]$Version = '', [int]$Code = 0)
        $lines = @('@echo off')
        if ($Version) {
            $key = 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\AppPipelineTest'
            $lines += "reg add $key /v DisplayName /d `"Pipeline Test App`" /f"
            $lines += "reg add $key /v DisplayVersion /d $Version /f"
        }
        Set-Content -Path "$folder\install.cmd" -Value ($lines + "exit $Code") -Encoding Ascii
    }

    function Add-Copy {
        param([string]$Key, [string]$Version, [hashtable]$More = @{})
        $null = New-Item -Path $Key -Force
        Set-ItemProperty -Path $Key -Name 'DisplayName' -Value 'Pipeline Test App'
        Set-ItemProperty -Path $Key -Name 'DisplayVersion' -Value $Version
        foreach ($name in $More.Keys) { Set-ItemProperty -Path $Key -Name $name -Value $More[$name] }
    }
}

AfterAll {
    Remove-Item -Path $folder -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'On a real Windows' {
    BeforeEach {
        Remove-Item -Path $folder, $uninstall, $uninstall32 -Recurse -Force -ErrorAction SilentlyContinue
        $null = New-Item -Path $folder -ItemType Directory
        Copy-Item -Path "$env:SystemRoot\System32\cmd.exe" -Destination "$folder\installer.exe"
        $app = @{
            Name = 'Pipeline Test App'; Version = '2.0'; Installed = '^Pipeline Test App$'; Type = 'exe'; File = 'installer.exe'
            Arguments = "/c `"`"$folder\install.cmd`"`""; UninstallArguments = ''; Processes = @('pipelinetestapp'); WhenRunning = 'wait'; InUseCodes = @(5)
        }
    }
    AfterEach { Remove-Item -Path $uninstall, $uninstall32 -Recurse -Force -ErrorAction SilentlyContinue }

    It 'runs in Windows PowerShell 5.1, 64-bit' {
        $PSVersionTable.PSVersion.Major | Should -Be 5
        [Environment]::Is64BitProcess | Should -BeTrue
    }

    It 'reads 64-bit and 32-bit copies from the registry' {
        Get-AppState -App $app | Should -Be 'Missing'
        Add-Copy -Key $uninstall -Version '2.0'
        Get-AppState -App $app | Should -Be 'Current'
        Add-Copy -Key $uninstall32 -Version '1.0'
        Get-AppState -App $app | Should -Be 'Older'
        @(Get-InstalledApp -App $app | Where-Object { $_.Is32Bit }).Version | Should -Be '1.0'
        Set-ItemProperty -Path $uninstall32 -Name 'SystemComponent' -Value 1
        Get-AppState -App $app | Should -Be 'Current'
    }

    It 'installs, and passes on the exit code of a real program: <Code> becomes <Expected>' -TestCases @(
        @{ Code = 0; Expected = 0 }
        @{ Code = 3010; Expected = 3010 }
        @{ Code = 5; Expected = 1618 }
        @{ Code = 1625; Expected = 1625 }
    ) {
        param($Code, $Expected)
        Set-Installer -Version '2.0' -Code $Code
        Install-App -App $app -Folder $folder | Should -Be $Expected
        Get-AppState -App $app | Should -Be 'Current'
    }

    It 'notices when an installer changed nothing' {
        Set-Installer
        Install-App -App $app -Folder $folder | Should -Be 1603
    }

    It 'waits for an open app, or closes it' {
        Set-Installer -Version '2.0'
        Copy-Item -Path "$env:SystemRoot\System32\cmd.exe" -Destination "$folder\pipelinetestapp.exe"
        $open = Start-Process -FilePath "$folder\pipelinetestapp.exe" -ArgumentList '/k' -PassThru -WindowStyle Hidden
        try {
            Install-App -App $app -Folder $folder | Should -Be 1618
            Get-AppState -App $app | Should -Be 'Missing'
            $app.WhenRunning = 'close'
            Install-App -App $app -Folder $folder | Should -Be 0
            $open.WaitForExit(5000) | Should -BeTrue
        }
        finally {
            if (-not $open.HasExited) { $open.Kill() }
        }
    }

    It 'gives up on an installer that never ends' {
        Invoke-Program -File "$folder\installer.exe" -Arguments '/k' -Minutes 0 | Should -Be 1460
    }

    It 'uninstalls with the command that the installer left in the registry' {
        Set-Content -Path "$folder\remove.cmd" -Value '@reg delete HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\AppPipelineTest /f' -Encoding Ascii
        Add-Copy -Key $uninstall -Version '1.0' -More @{ UninstallString = "`"$folder\installer.exe`" /c `"`"$folder\remove.cmd`"`"" }
        Uninstall-App -App $app | Should -Be 0
        Get-AppState -App $app | Should -Be 'Missing'
    }

    It 'leaves 32-bit PowerShell, where Intune starts it, and returns the exit code' {
        Set-Installer -Version '26.05' -Code 3010
        $build = @(
            "Import-Module '$root\src\AppPipeline\AppPipeline.psd1'"
            "`$app = Get-AppDefinition -Path '$root\apps' -Name '7zip'"
            "`$app.installed.name = '^Pipeline Test App`$'; `$app.installed.version = '26.05'; `$app.processes = @('nothing')"
            "`$app.installer.arguments = '$($app.Arguments)'"
            "[System.IO.File]::WriteAllText('$folder\App.ps1', (ConvertTo-DeviceScript -App `$app -Mode Deploy), [System.Text.UTF8Encoding]::new(`$true))"
        ) -join '; '
        pwsh -NoProfile -EncodedCommand ([Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($build)))
        $powershell32 = "$env:SystemRoot\SysWOW64\WindowsPowerShell\v1.0\powershell.exe"
        & $powershell32 -NoProfile -ExecutionPolicy Bypass -File "$folder\App.ps1" -Action Install
        $LASTEXITCODE | Should -Be 3010
        # A 32-bit process would have written to the 32-bit part of the registry.
        Test-Path -Path $uninstall | Should -BeTrue
        Test-Path -Path $uninstall32 | Should -BeFalse
    }
}
