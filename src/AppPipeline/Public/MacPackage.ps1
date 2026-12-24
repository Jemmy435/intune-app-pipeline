function Read-MacPackage {
    <#
    .SYNOPSIS
    What a Mac package (.pkg) says about itself: the IDs and versions of what is in it, and who signed it.

    .DESCRIPTION
    Works on any system, so finding a new version doesn't need a Mac. A .pkg is a xar archive: a header, a compressed table
    of contents in XML, and the files behind it. The signature is only read here. The test on a real Mac checks it.

    .OUTPUTS
    An object with Parts (each with Id and Version) and Signer, which is empty when the package isn't signed.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )

    $inflate = {
        param([byte[]]$Bytes)
        $plain = [System.IO.MemoryStream]::new()
        $zlib = [System.IO.Compression.ZLibStream]::new([System.IO.MemoryStream]::new($Bytes), [System.IO.Compression.CompressionMode]::Decompress)
        try { $zlib.CopyTo($plain) } finally { $zlib.Dispose() }
        [System.Text.Encoding]::UTF8.GetString($plain.ToArray())
    }

    $stream = [System.IO.File]::OpenRead($Path)
    try {
        $header = [byte[]]::new(28)
        if ($stream.Read($header, 0, 28) -ne 28 -or [System.Text.Encoding]::ASCII.GetString($header, 0, 4) -cne 'xar!') {
            throw "This isn't a Mac package (.pkg)."
        }
        # How long the header and the table are. The highest byte comes first.
        $start = [Convert]::ToInt64([Convert]::ToHexString($header, 4, 2), 16)
        $table = [byte[]]::new([Convert]::ToInt64([Convert]::ToHexString($header, 8, 8), 16))
        $null = $stream.Seek($start, 'Begin')
        $stream.ReadExactly($table, 0, $table.Length)
        $contents = [xml](& $inflate $table)

        $parts = foreach ($file in $contents.SelectNodes("//file[name='PackageInfo']")) {
            $bytes = [byte[]]::new([long]$file.data.length)
            $null = $stream.Seek($start + $table.Length + [long]$file.data.offset, 'Begin')
            $stream.ReadExactly($bytes, 0, $bytes.Length)
            $info = [xml]$(if ($file.data.encoding.style -match 'gzip') { & $inflate $bytes } else { [System.Text.Encoding]::UTF8.GetString($bytes) })
            [pscustomobject]@{ Id = $info.DocumentElement.identifier; Version = $info.DocumentElement.version }
            foreach ($app in $info.SelectNodes('//bundle[@id and @CFBundleShortVersionString]')) {
                [pscustomobject]@{ Id = $app.id; Version = $app.CFBundleShortVersionString }
            }
        }
    }
    finally {
        $stream.Dispose()
    }

    # The signer's own certificate is the first one.
    $signer = ''
    $certificate = $contents.SelectSingleNode("//*[local-name()='X509Certificate']")
    if ($certificate) {
        $certificate = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new([Convert]::FromBase64String($certificate.InnerText))
        $signer = $certificate.GetNameInfo('SimpleName', $false) -replace '^Developer ID Installer: '
    }
    [pscustomobject]@{ Parts = @($parts); Signer = $signer }
}

function ConvertTo-MacScript {
    <#
    .SYNOPSIS
    The script that Intune runs on a Mac before it installs the package. Nothing when the app doesn't need one.

    .DESCRIPTION
    If the script ends with an error, Intune leaves the Mac alone and tries again at the next check-in.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [object]$App
    )

    $names = @($App.processes | Where-Object { $_ } | ForEach-Object { "'{0}'" -f $_.Replace("'", "'\''") })
    if ($names) {
        @(
            '#!/bin/zsh'
            '# The update waits while the app is open.'
            "for name in $($names -join ' '); do"
            '    if /usr/bin/pgrep -xq -- "$name"; then'
            '        echo "$name is open."'
            '        exit 1'
            '    fi'
            'done'
            ''
        ) -join "`n"
    }
}
