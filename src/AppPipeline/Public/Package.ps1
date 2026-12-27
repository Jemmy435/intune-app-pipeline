function ConvertTo-DeviceScript {
    <#
    .SYNOPSIS
    Builds one of the scripts that run on the laptops: the app's details, the shared functions, and one call.

    .PARAMETER Mode
    DetectVersion: is the approved version (or a newer one) there?   DetectAny: is the app there at all?
    Require: prints Installed or Missing, whatever the version.       Deploy: installs or uninstalls.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [object]$App,

        [Parameter(Mandatory)]
        [ValidateSet('DetectVersion', 'DetectAny', 'Require', 'Deploy')]
        [string]$Mode
    )

    $isMsi = $App.installer.type -in 'msi', 'wix'
    $arguments = $App.installer.arguments
    $detail = @(
        '$App = @{'
        "    Name               = $(ConvertTo-Literal $App.name)"
        "    Version            = $(ConvertTo-Literal $App.installed.version)"
        "    Installed          = $(ConvertTo-Literal $App.installed.name)"
        "    Type               = $(if ($isMsi) { "'msi'" } else { "'exe'" })"
        "    File               = $(if ($isMsi) { "'installer.msi'" } else { "'installer.exe'" })"
        "    Arguments          = $(ConvertTo-Literal $arguments)"
        "    UninstallArguments = $(ConvertTo-Literal ([string]$App.uninstall.arguments))"
        "    Processes          = @($((@($App.processes) | Where-Object { $_ } | ForEach-Object { ConvertTo-Literal $_ }) -join ', '))"
        "    WhenRunning        = $(if ($App.whenRunning -eq 'close') { "'close'" } else { "'wait'" })"
        "    Remove32Bit        = $(if ($App.remove32Bit) { '$true' } else { '$false' })"
        "    InUseCodes         = @($((@($App.inUseCodes) | Where-Object { $_ } | ForEach-Object { [int]$_ }) -join ', '))"
        '}'
    )

    $first, $last = switch ($Mode) {
        'DetectVersion' { '', "if ((Get-AppState -App `$App) -eq 'Current') { 'Installed'; exit 0 }`nexit 1" }
        'DetectAny' { '', "if ((Get-AppState -App `$App) -ne 'Missing') { 'Installed'; exit 0 }`nexit 1" }
        'Require' { '', "if ((Get-AppState -App `$App) -ne 'Missing') { 'Installed' } else { 'Missing' }" }
        'Deploy' {
            @(
                "param([ValidateSet('Install', 'Uninstall')][string]`$Action = 'Install')"
                ''
                '# Intune starts this in 32-bit PowerShell, which sees another part of the registry. Start again in 64-bit.'
                'if (-not [Environment]::Is64BitProcess -and [Environment]::Is64BitOperatingSystem) {'
                '    & "$env:SystemRoot\Sysnative\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath -Action $Action'
                '    exit $LASTEXITCODE'
                '}'
                ''
            ) -join "`n"
            "if (`$Action -eq 'Uninstall') { exit (Uninstall-App -App `$App) }`nexit (Install-App -App `$App -Folder `$PSScriptRoot)"
        }
    }

    $shared = Get-Content -Path (Join-Path -Path $PSScriptRoot -ChildPath '../../device/App.ps1') -Raw
    (@($first, ($detail -join "`n"), '', $shared, $last) -join "`n") -replace "`r?`n", "`r`n"
}

function Save-Installer {
    <#
    .SYNOPSIS
    Downloads the installer from the vendor and refuses it unless it is exactly the file that was approved.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object]$App,

        [Parameter(Mandatory)]
        [string]$Path
    )

    Save-PipelineFile -Uri $App.installer.url -Path $Path
    $hash = (Get-FileHash -Path $Path -Algorithm SHA256).Hash
    if ($hash -ne $App.installer.sha256) {
        Remove-Item -Path $Path -Force
        throw "$($App.name) $($App.version): the download isn't the approved file (SHA-256 $hash). The vendor may have replaced it. Wait for the next version, or check it by hand."
    }
}

function Export-PackageFolder {
    <#
    .SYNOPSIS
    Puts everything a Windows laptop gets into one folder: the installer and App.ps1.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object]$App,

        [Parameter(Mandatory)]
        [string]$Path
    )

    $null = New-Item -Path $Path -ItemType Directory -Force
    $name = if ($App.installer.type -in 'msi', 'wix') { 'installer.msi' } else { 'installer.exe' }
    Save-Installer -App $App -Path (Join-Path -Path $Path -ChildPath $name)
    [System.IO.File]::WriteAllBytes((Join-Path -Path $Path -ChildPath 'App.ps1'), (ConvertTo-ScriptByte -Text (ConvertTo-DeviceScript -App $App -Mode Deploy)))
}

function Protect-PackageContent {
    <#
    .SYNOPSIS
    Encrypts a package the way Intune wants it, and returns the keys that Intune needs to open it.

    .DESCRIPTION
    Same format as Microsoft's own sample (microsoft/mggraph-intune-samples, function EncryptFile): AES-256-CBC, then
    HMAC-SHA256 over the IV and the encrypted bytes. The file holds the HMAC, the IV and the encrypted bytes, in that order.
    The CI also opens a package made by Microsoft's packaging tool, to prove that both formats are the same.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [Parameter(Mandatory)]
        [string]$Destination
    )

    $aes = [System.Security.Cryptography.Aes]::Create()
    $aes.KeySize = 256
    $macKey = [System.Security.Cryptography.RandomNumberGenerator]::GetBytes(32)
    $source = $target = $crypto = $hmac = $null
    try {
        $source = [System.IO.File]::OpenRead($Path)
        $target = [System.IO.File]::Open($Destination, 'Create', 'ReadWrite')
        $target.Write([byte[]]::new(32), 0, 32)
        $target.Write($aes.IV, 0, 16)
        $crypto = [System.Security.Cryptography.CryptoStream]::new($target, $aes.CreateEncryptor(), 'Write', $true)
        $source.CopyTo($crypto)
        $crypto.FlushFinalBlock()

        $hmac = [System.Security.Cryptography.HMACSHA256]::new($macKey)
        $null = $target.Seek(32, 'Begin')
        $mac = $hmac.ComputeHash($target)
        $null = $target.Seek(0, 'Begin')
        $target.Write($mac, 0, 32)

        [ordered]@{
            encryptionKey        = [Convert]::ToBase64String($aes.Key)
            macKey               = [Convert]::ToBase64String($macKey)
            initializationVector = [Convert]::ToBase64String($aes.IV)
            mac                  = [Convert]::ToBase64String($mac)
            profileIdentifier    = 'ProfileVersion1'
            fileDigest           = [Convert]::ToBase64String([Convert]::FromHexString((Get-FileHash -Path $Path -Algorithm SHA256).Hash))
            fileDigestAlgorithm  = 'SHA256'
        }
    }
    finally {
        foreach ($item in $crypto, $target, $source, $hmac, $aes) {
            if ($item) { $item.Dispose() }
        }
    }
}

function Build-AppPackage {
    <#
    .SYNOPSIS
    Downloads, checks and encrypts one app, ready to upload.

    .DESCRIPTION
    For Windows, Intune wants a zip with the installer and its script. For a Mac it wants the package as it is.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object]$App,

        [Parameter(Mandatory)]
        [string]$WorkFolder
    )

    $folder = Join-Path -Path $WorkFolder -ChildPath $App.Key
    $plain = "$folder.plain"
    $encrypted = "$folder.encrypted"
    Remove-Item -Path $folder, $plain, $encrypted -Recurse -Force -ErrorAction SilentlyContinue

    if ($App.platform -eq 'mac') {
        Save-Installer -App $App -Path $plain
    }
    else {
        Export-PackageFolder -App $App -Path $folder
        [System.IO.Compression.ZipFile]::CreateFromDirectory($folder, $plain)
        Remove-Item -Path $folder -Recurse -Force
    }
    $keys = Protect-PackageContent -Path $plain -Destination $encrypted
    $package = [pscustomobject]@{
        Path          = $encrypted
        Size          = (Get-Item -Path $plain).Length
        EncryptedSize = (Get-Item -Path $encrypted).Length
        Encryption    = $keys
    }
    Remove-Item -Path $plain -Force
    $package
}

function Get-AppBuildId {
    <#
    .SYNOPSIS
    A short fingerprint of what reaches the laptops. It changes when the installer, a switch or a script changes.

    .PARAMETER WithPortalText
    Also covers the texts people see in Company Portal.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [object]$App,

        [switch]$WithPortalText
    )

    $script = if ($App.platform -eq 'mac') { ConvertTo-MacScript -App $App } else { ConvertTo-DeviceScript -App $App -Mode Deploy }
    $parts = @($App.installer.sha256, $script)
    if ($WithPortalText) {
        $parts += $App.name, $App.publisher, $App.owner, $App.description, $App.releaseNotes
    }
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($parts -join "`n")
    [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($bytes)).Substring(0, 12).ToLowerInvariant()
}
