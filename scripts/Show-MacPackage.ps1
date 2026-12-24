<#
.SYNOPSIS
Prints what a new app file for a Mac needs: the package's hash, signer, IDs and versions. Works on any system.

.EXAMPLE
./scripts/Show-MacPackage.ps1 https://github.com/cli/cli/releases/download/v2.108.0/gh_2.108.0_macOS_universal.pkg
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [uri]$Url
)

$ErrorActionPreference = 'Stop'
Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath '../src/AppPipeline/AppPipeline.psd1')
$file = New-TemporaryFile
try {
    Invoke-WebRequest -Uri $Url -OutFile $file
    $package = Read-MacPackage -Path $file
    Write-Output "installer.sha256    $((Get-FileHash -Path $file -Algorithm SHA256).Hash)"
    Write-Output "installer.signedBy  $(if ($package.Signer) { $package.Signer } else { 'null (not signed)' })"
    foreach ($part in $package.Parts) {
        Write-Output "installed           $($part.Id)  $($part.Version)"
    }
}
finally {
    Remove-Item -Path $file
}
