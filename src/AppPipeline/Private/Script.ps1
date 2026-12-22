function ConvertTo-Literal {
    # A text as a PowerShell literal: 'it''s'. Nothing in an app file can break out of the quotes.
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowNull()]
        [AllowEmptyString()]
        [string]$Text
    )

    if ($Text -match '[\x00-\x1f\u2018-\u201b]') {
        throw "Control characters and curly quotes aren't allowed in app files."
    }
    "'{0}'" -f $Text.Replace("'", "''")
}

function ConvertTo-ScriptByte {
    # UTF-8 with a byte order mark: without it, Windows PowerShell 5.1 misreads letters such as e-acute.
    [CmdletBinding()]
    [OutputType([byte[]])]
    param(
        [Parameter(Mandatory)]
        [string]$Text
    )

    [byte[]]$bytes = [System.Text.Encoding]::UTF8.GetPreamble() + [System.Text.Encoding]::UTF8.GetBytes($Text)
    , $bytes
}
