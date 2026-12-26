<#
.SYNOPSIS
Which apps have to be tested on a clean machine for a change, as a JSON list for the test matrix.

.PARAMETER Platform
windows or mac: each has machines of its own.

.PARAMETER ChangedFile
The files that changed, as git lists them.

.PARAMETER All
Every app, whatever changed.

.PARAMETER Path
The folder with the approved apps.
#>
[CmdletBinding()]
[OutputType([string])]
param(
    [Parameter(Mandatory)]
    [ValidateSet('windows', 'mac')]
    [string]$Platform,

    [AllowEmptyCollection()]
    [string[]]$ChangedFile = @(),

    [switch]$All,

    [string]$Path = (Join-Path -Path $PSScriptRoot -ChildPath '../apps')
)

# A change to what runs on the laptops, or to the test itself, concerns every app of that platform.
$shared = @{
    windows = '^(src/device/|src/AppPipeline/Public/Package\.ps1$|src/AppPipeline/Private/Script\.ps1$|scripts/Test-App\.ps1$)'
    mac     = '^(src/AppPipeline/Public/(Mac)?Package\.ps1$|scripts/Test-MacApp\.ps1$)'
}
$apps = Get-ChildItem -Path $Path -Filter '*.json' | Sort-Object -Property Name |
    Where-Object { (Get-Content -Path $_.FullName -Raw | ConvertFrom-Json).platform -eq $Platform }
if (-not $All -and -not @($ChangedFile -match $shared[$Platform])) {
    $apps = $apps | Where-Object { $ChangedFile -contains "apps/$($_.Name)" }
}
ConvertTo-Json -InputObject @($apps.BaseName | Where-Object { $_ }) -Compress
