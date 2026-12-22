function ConvertFrom-ReportZip {
    # Intune hands out reports as a zip with one CSV file.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [byte[]]$Bytes
    )

    $zip = [System.IO.Compression.ZipArchive]::new([System.IO.MemoryStream]::new($Bytes))
    try {
        foreach ($entry in $zip.Entries | Where-Object Name -like '*.csv') {
            $reader = [System.IO.StreamReader]::new($entry.Open())
            try { $reader.ReadToEnd() | ConvertFrom-Csv } finally { $reader.Dispose() }
        }
    }
    finally {
        $zip.Dispose()
    }
}

function ConvertTo-InstallState {
    <#
    .SYNOPSIS
    One line of the install report as Installed, Failed, Busy, Pending, NotApplicable or Unknown.

    .DESCRIPTION
    InstallState holds Microsoft Graph's resultantAppState as a number. (AppInstallState holds the same as a text such as S1.)
    A number that isn't known here is an error: better no decision than one based on a guess.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object]$Row
    )

    $state = switch ([string]$Row.InstallState) {
        '1' { 'Installed' }
        '2' { 'Failed' }
        '3' { 'Pending' } # not installed (yet)
        '5' { 'Pending' }
        '-1' { 'NotApplicable' }
        { $_ -in '4', '99' } { 'Unknown' }
        default { throw "Intune's install report has a state that the pipeline doesn't know: '$($Row.InstallState)'." }
    }

    # Exit code 1618, also shown as the Windows error 0x80070652: the app was open. Not a failure, Intune tries again.
    $number = [long]0
    $isNumber = [long]::TryParse([string]$Row.ErrorCode, [ref]$number)
    if ($state -eq 'Failed' -and $isNumber -and $number -in 1618, -2147023278, 2147944018) {
        $state = 'Busy'
    }
    [pscustomobject]@{ Name = $state; Code = if ($isNumber) { '0x{0:X8}' -f ($number -band 0xFFFFFFFFL) } else { 'no code' } }
}
