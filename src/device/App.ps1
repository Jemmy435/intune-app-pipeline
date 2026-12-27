# This part runs on the laptops: Windows PowerShell 5.1, as SYSTEM, started by Intune.
# ConvertTo-DeviceScript puts the app's details ($App) above it and one call below it. That way the detection rule, the
# "needs an update" rule and the installation all read the installed version in exactly the same way.

function Compare-AppVersion {
    # -1 when Left is older than Right, 0 when they are equal, 1 when it is newer. Missing parts count as 0.
    param([string]$Left, [string]$Right)

    $l = @([regex]::Matches($Left, '\d+') | ForEach-Object { [decimal]$_.Value })
    $r = @([regex]::Matches($Right, '\d+') | ForEach-Object { [decimal]$_.Value })
    for ($i = 0; $i -lt [Math]::Max($l.Count, $r.Count); $i++) {
        $a = [decimal]0
        $b = [decimal]0
        if ($i -lt $l.Count) { $a = $l[$i] }
        if ($i -lt $r.Count) { $b = $r[$i] }
        if ($a -lt $b) { return -1 }
        if ($a -gt $b) { return 1 }
    }
    0
}

function Get-InstalledApp {
    # Only copies installed for the whole laptop. SYSTEM can't update a copy in someone's own profile.
    param(
        [Parameter(Mandatory = $true)]$App,
        [string[]]$Key = @(
            'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'
            'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'
        )
    )

    foreach ($entry in Get-ChildItem -Path $Key -ErrorAction SilentlyContinue) {
        $name = [string]$entry.GetValue('DisplayName')
        if (-not $name -or $name -notmatch $App.Installed -or $entry.GetValue('SystemComponent') -eq 1) { continue }
        New-Object -TypeName PSObject -Property @{
            Name    = $name
            Version = [string]$entry.GetValue('DisplayVersion')
            Id      = $entry.PSChildName
            Path    = $entry.PSPath
            Is32Bit = $entry.PSPath -match '\bWOW6432Node\\'
            IsMsi   = $entry.GetValue('WindowsInstaller') -eq 1
            Quiet   = [string]$entry.GetValue('QuietUninstallString')
            Remove  = [string]$entry.GetValue('UninstallString')
        }
    }
}

function Get-AppState {
    # Missing: not installed. Older: at least one copy is older than the approved version. Current: up to date.
    param([Parameter(Mandatory = $true)]$App)

    $copies = @(Get-InstalledApp -App $App)
    if ($copies.Count -eq 0) { return 'Missing' }
    foreach ($copy in $copies) {
        if ((Compare-AppVersion -Left $copy.Version -Right $App.Version) -lt 0) { return 'Older' }
    }
    'Current'
}

function Write-AppLog {
    # Next to Intune's own logs, so "Collect diagnostics" picks it up.
    param([string]$Text)

    $folder = Join-Path -Path $env:ProgramData -ChildPath 'Microsoft\IntuneManagementExtension\Logs'
    if (-not (Test-Path -Path $folder)) { $folder = $env:TEMP }
    $file = Join-Path -Path $folder -ChildPath 'AppPipeline.log'
    if ((Test-Path -Path $file) -and (Get-Item -Path $file).Length -gt 1MB) { Move-Item -Path $file -Destination "$file.old" -Force }
    Add-Content -Path $file -Value ('{0:yyyy-MM-dd HH:mm:ss}  {1}' -f (Get-Date), $Text) -Encoding UTF8
}

function Invoke-Program {
    # Runs a program without a window and returns its exit code. 1460 is Windows' own code for "timed out".
    param([string]$File, [string]$Arguments, [int]$Minutes = 45)

    $start = @{ FilePath = $File; PassThru = $true; WindowStyle = 'Hidden' }
    if ($Arguments.Trim()) { $start.ArgumentList = $Arguments.Trim() }
    $process = Start-Process @start
    $null = $process.Handle # without this, Windows PowerShell 5.1 forgets the exit code
    if (-not $process.WaitForExit($Minutes * 60 * 1000)) {
        $process.Kill()
        return 1460
    }
    $process.ExitCode
}

function Install-App {
    # Returns the exit code for Intune. 1618 means "busy, try again later", so nobody loses open work.
    param([Parameter(Mandatory = $true)]$App, [Parameter(Mandatory = $true)][string]$Folder)

    if ($App.Processes) {
        $running = @(Get-Process -Name $App.Processes -ErrorAction SilentlyContinue)
        if ($running.Count -and $App.WhenRunning -eq 'close') {
            Write-AppLog -Text "$($App.Name) $($App.Version): closing $($running[0].ProcessName)"
            $running | Stop-Process -Force -ErrorAction SilentlyContinue
        }
        elseif ($running.Count) {
            Write-AppLog -Text "$($App.Name) $($App.Version): $($running[0].ProcessName) is open, trying again later"
            return 1618
        }
    }

    if ($App.Remove32Bit) {
        # Some 64-bit installers leave a 32-bit copy where it is, so the old version would stay next to the new one.
        $old = @(Get-InstalledApp -App $App | Where-Object { $_.Is32Bit })
        foreach ($copy in $old) { $null = Invoke-Uninstaller -App $App -Copy $copy }
        if ($old.Count -and @(Get-InstalledApp -App $App | Where-Object { $_.Is32Bit }).Count) {
            Write-AppLog -Text "$($App.Name) $($App.Version): the 32-bit copy couldn't be removed"
            return 1603
        }
    }

    $file = Join-Path -Path $Folder -ChildPath $App.File
    if ($App.Type -eq 'msi') {
        $code = Invoke-Program -File "$env:SystemRoot\System32\msiexec.exe" -Arguments "/i `"$file`" $($App.Arguments)"
    }
    else {
        $code = Invoke-Program -File $file -Arguments $App.Arguments
    }

    if ($App.InUseCodes -contains $code) { $code = 1618 }
    if (@(0, 1641, 3010) -contains $code -and (Get-AppState -App $App) -ne 'Current') {
        # The installer says it worked, but Windows still shows no copy or an older one.
        Write-AppLog -Text "$($App.Name) $($App.Version): the installer ended with $code, but the new version isn't there"
        return 1603
    }
    Write-AppLog -Text "$($App.Name) $($App.Version): the installer ended with $code"
    $code
}

function Invoke-Uninstaller {
    # Starts the uninstaller of one copy, and waits until Windows forgets it. $false when there is none to start.
    param([Parameter(Mandatory = $true)]$App, [Parameter(Mandatory = $true)]$Copy)

    if ($Copy.IsMsi) {
        $code = Invoke-Program -File "$env:SystemRoot\System32\msiexec.exe" -Arguments "/x $($Copy.Id) /qn /norestart"
    }
    else {
        # "C:\Program Files\App\uninstall.exe" /S  or  C:\Program Files\App\uninstall.exe
        # Switches from the app file win. Without them, the installer's own quiet command is used, if it left one.
        $command = $Copy.Remove
        if (-not $App.UninstallArguments -and $Copy.Quiet) { $command = $Copy.Quiet }
        if ($command -notmatch '^\s*(?:"([^"]+)"|(.+?\.exe))\s*(.*)$') {
            Write-AppLog -Text "$($Copy.Name): no uninstall command"
            return $false
        }
        $code = Invoke-Program -File ('{0}{1}' -f $Matches[1], $Matches[2]) -Arguments ('{0} {1}' -f $Matches[3], $App.UninstallArguments)
    }
    Write-AppLog -Text "$($Copy.Name) $($Copy.Version): the uninstaller ended with $code"

    # Some uninstallers hand over to a copy of themselves and end at once, so wait until Windows forgets the app.
    for ($i = 0; $i -lt 60 -and (Test-Path -Path $Copy.Path); $i++) { Start-Sleep -Seconds 5 }
    $true
}

function Uninstall-App {
    param([Parameter(Mandatory = $true)]$App)

    foreach ($copy in @(Get-InstalledApp -App $App)) {
        if (-not (Invoke-Uninstaller -App $App -Copy $copy)) { return 1603 }
    }
    if (@(Get-InstalledApp -App $App).Count) { return 1603 }
    0
}
