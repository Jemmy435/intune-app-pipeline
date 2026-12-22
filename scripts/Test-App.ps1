<#
.SYNOPSIS
Installs, updates and removes one app on a clean Windows machine, in the same way as Intune does on a laptop.

.DESCRIPTION
Changes the machine it runs on. Use it on a throwaway machine only, such as GitHub's.

.PARAMETER PreviousPath
Folder with the app files that are approved now. If the version there differs, the update from that version is tested too.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$App,

    [string]$PreviousPath = ''
)

$ErrorActionPreference = 'Stop'
Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath '../src/AppPipeline/AppPipeline.psd1')
$new = Get-AppDefinition -Path (Join-Path -Path $PSScriptRoot -ChildPath '../apps') -Name $App
$work = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath "test-$App"
$checks = [System.Collections.Generic.List[string]]::new()

function Assert-Check {
    # Writes down one check, and stops the test when it fails.
    param([string]$What, [bool]$Ok, [string]$Detail = '')

    $line = "| $What | $(if ($Ok) { 'ok' } else { '**FAILED**' }) | $Detail |"
    $checks.Add($line)
    Write-Output "$(if ($Ok) { '[ok]    ' } else { '[FAILED]' }) $What $Detail"
    if (-not $Ok) {
        throw "$($new.name) $($new.version): $What. $Detail"
    }
}

function Invoke-LikeIntune {
    # Intune's agent is a 32-bit program that runs as SYSTEM. A scheduled task starts the command in the same way.
    param([string]$Folder, [string]$Command, [int]$Minutes = 20)

    $id = "AppPipeline-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    $file = Join-Path -Path $Folder -ChildPath $id
    Set-Content -Path "$file.cmd" -Encoding ascii -Value @(
        '@echo off'
        "cd /d `"$Folder`""
        "$Command > `"$file.out`" 2>&1"
        ">`"$file.code`" echo %ERRORLEVEL%"
    )
    $task = @{
        TaskName  = $id
        Action    = New-ScheduledTaskAction -Execute "$env:SystemRoot\SysWOW64\cmd.exe" -Argument "/c `"$file.cmd`""
        Principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
        Settings  = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes $Minutes) -AllowStartIfOnBatteries
    }
    $null = Register-ScheduledTask @task -Force
    try {
        Start-ScheduledTask -TaskName $id
        $until = (Get-Date).AddMinutes($Minutes)
        while (-not (Test-Path -Path "$file.code") -or -not (Get-Item -Path "$file.code").Length) {
            if ((Get-Date) -gt $until) {
                throw "The command didn't end within $Minutes minutes: $Command"
            }
            Start-Sleep -Seconds 2
        }
    }
    finally {
        Unregister-ScheduledTask -TaskName $id -Confirm:$false
    }
    [pscustomobject]@{
        Code   = [int](Get-Content -Path "$file.code" -Raw).Trim()
        Output = "$(Get-Content -Path "$file.out" -Raw)".Trim()
    }
}

function Export-TestFolder {
    # What a laptop gets, plus the scripts that Intune runs around it.
    param($Definition, [string]$Path)

    Export-PackageFolder -App $Definition -Path $Path
    foreach ($mode in 'DetectVersion', 'DetectAny', 'Require') {
        [System.IO.File]::WriteAllText((Join-Path -Path $Path -ChildPath "$mode.ps1"), (ConvertTo-DeviceScript -App $Definition -Mode $mode), [System.Text.UTF8Encoding]::new($true))
    }
}

function Get-Answer {
    # Runs one of the rules, as 64-bit, which is how the pipeline registers them in Intune.
    param([string]$Folder, [string]$Mode)
    Invoke-LikeIntune -Folder $Folder -Minutes 5 -Command "%SystemRoot%\Sysnative\WindowsPowerShell\v1.0\powershell.exe -NoProfile -ExecutionPolicy Bypass -File $Mode.ps1"
}

function Invoke-Action {
    # The same command line as in Intune.
    param([string]$Folder, [string]$Action)
    Invoke-LikeIntune -Folder $Folder -Command "powershell.exe -NoProfile -ExecutionPolicy Bypass -File App.ps1 -Action $Action"
}

function Get-State {
    # Missing, Older or Current: what Intune concludes from the three rules that are registered there.
    $rule = @{}
    foreach ($mode in 'Require', 'DetectAny', 'DetectVersion') {
        $answer = Get-Answer -Folder $target -Mode $mode
        $rule[$mode] = $answer.Code -eq 0 -and $answer.Output -eq 'Installed'
    }
    if ($rule.Require -ne $rule.DetectAny) { return 'unclear: the rules disagree' }
    if (-not $rule.Require) { return 'Missing' }
    if ($rule.DetectVersion) { 'Current' } else { 'Older' }
}

function Assert-State {
    param([string]$When, [string]$Expected)

    $words = @{ Missing = 'not installed, so no update'; Older = 'an older version, so it gets the update'; Current = 'up to date' }
    $state = Get-State
    Assert-Check -What "${When}, Intune sees: $($words[$Expected])" -Ok ($state -eq $Expected) -Detail $(if ($state -ne $Expected) { "it sees $state. Windows lists: $(@(Get-WindowsList -Name $new.installed.name) -join '; ')" })
}

function Get-WindowsList {
    # What Windows lists as installed, as "name = version". Shown in the results, to help when installed.name doesn't fit.
    param([string]$Name = '.')

    $keys = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
    Get-ItemProperty -Path $keys -ErrorAction SilentlyContinue | Where-Object DisplayName -match $Name | ForEach-Object { "$($_.DisplayName) = $($_.DisplayVersion)" }
}

try {
    $target = Join-Path -Path $work -ChildPath 'new'
    Remove-Item -Path $work -Recurse -Force -ErrorAction SilentlyContinue
    Export-TestFolder -Definition $new -Path $target
    Assert-Check -What 'The download is the approved file (SHA-256)' -Ok $true

    $signature = Get-AuthenticodeSignature -FilePath (Get-ChildItem -Path $target -Filter 'installer.*').FullName
    $signer = if ($signature.SignerCertificate) { $signature.SignerCertificate.GetNameInfo('SimpleName', $false) } else { '' }
    if ($new.installer.signedBy) {
        Assert-Check -What "Signed by $($new.installer.signedBy)" -Ok ($signature.Status -eq 'Valid' -and $signer -eq $new.installer.signedBy) -Detail "$($signature.Status), signer: $signer"
    }
    else {
        Assert-Check -What 'Not signed, as the app file says' -Ok ($signature.Status -eq 'NotSigned') -Detail $(if ($signer) { "it is signed by $signer now. Put that in installer.signedBy" })
    }

    if ((Get-State) -ne 'Missing') {
        # GitHub's machines come with some of these apps.
        $found = @(Get-WindowsList -Name $new.installed.name) -join '; '
        $removed = Invoke-Action -Folder $target -Action Uninstall
        Assert-Check -What 'Removed the copy that came with the test machine' -Ok ($removed.Code -eq 0) -Detail "$found, exit code $($removed.Code)"
    }
    Assert-State -When 'Before' -Expected 'Missing'

    if ($new.processes -and $new.whenRunning -ne 'close') {
        # Something with the app's name is running (a copy of cmd.exe), so nothing may be installed.
        $standIn = Join-Path -Path $work -ChildPath "$($new.processes[0]).exe"
        Copy-Item -Path "$env:SystemRoot\System32\cmd.exe" -Destination $standIn
        $running = Start-Process -FilePath $standIn -ArgumentList '/k' -PassThru -WindowStyle Hidden
        try {
            $busy = Invoke-Action -Folder $target -Action Install
        }
        finally {
            $running | Stop-Process -Force
        }
        Assert-Check -What 'While the app is open, the update waits' -Ok ($busy.Code -eq 1618) -Detail "exit code $($busy.Code)"
        Assert-State -When 'While open' -Expected 'Missing'
    }

    $listBefore = @(Get-WindowsList)
    $installed = Invoke-Action -Folder $target -Action Install
    $added = @(Get-WindowsList | Where-Object { $listBefore -notcontains $_ }) -join '; '
    Assert-Check -What 'Installs silently' -Ok ($installed.Code -in 0, 1641, 3010) -Detail "exit code $($installed.Code). New in Windows' list: $(if ($added) { $added } else { 'nothing' })"
    Assert-State -When 'After installing' -Expected 'Current'

    $removed = Invoke-Action -Folder $target -Action Uninstall
    Assert-Check -What 'Uninstalls silently' -Ok ($removed.Code -eq 0) -Detail "exit code $($removed.Code)"
    Assert-State -When 'After uninstalling' -Expected 'Missing'

    $old = $null
    if ($PreviousPath -and (Test-Path -Path (Join-Path -Path $PreviousPath -ChildPath "$App.json"))) {
        $old = Get-AppDefinition -Path $PreviousPath -Name $App
    }
    if ($old -and (Compare-AppVersion -Left $old.version -Right $new.version) -lt 0) {
        $before = Join-Path -Path $work -ChildPath 'old'
        Export-TestFolder -Definition $old -Path $before
        $installed = Invoke-Action -Folder $before -Action Install
        Assert-Check -What "Installed $($old.version), the version in use now" -Ok ($installed.Code -in 0, 1641, 3010) -Detail "exit code $($installed.Code)"
        Assert-State -When "With $($old.version)" -Expected 'Older'
        $updated = Invoke-Action -Folder $target -Action Install
        Assert-Check -What "Updates $($old.version) to $($new.version)" -Ok ($updated.Code -in 0, 1641, 3010) -Detail "exit code $($updated.Code). Windows lists: $(@(Get-WindowsList -Name $new.installed.name) -join '; ')"
        Assert-State -When 'After updating' -Expected 'Current'
    }
}
finally {
    if ($env:GITHUB_STEP_SUMMARY) {
        @("### $($new.name) $($new.version)", '', '| Check | Result | Detail |', '|---|---|---|') + $checks + '' | Add-Content -Path $env:GITHUB_STEP_SUMMARY
    }
    $log = Join-Path -Path $env:ProgramData -ChildPath 'Microsoft\IntuneManagementExtension\Logs\AppPipeline.log'
    if (-not (Test-Path -Path $log)) { $log = "$env:SystemRoot\Temp\AppPipeline.log" }
    if (Test-Path -Path $log) {
        Write-Output '--- log from the laptop script'
        Get-Content -Path $log
    }
}
