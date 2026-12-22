function Invoke-PipelineHttp {
    <#
    .SYNOPSIS
    Sends one HTTP request and returns the status, headers and body without throwing on HTTP errors.

    .DESCRIPTION
    JSON comes back as an object, files come back as bytes and everything else as text.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [hashtable]$Request
    )

    $params = @{
        Method             = $Request.Method
        Uri                = $Request.Uri
        Headers            = $Request.Headers
        SkipHttpErrorCheck = $true
        TimeoutSec         = 300
    }
    if ($null -ne $Request.Body) {
        $params.Body = $Request.Body
        $params.ContentType = $Request.ContentType
    }

    try {
        $response = Invoke-WebRequest @params
    }
    catch {
        # DNS failures, time-outs and refused connections land here. Status 0 tells the caller it may retry.
        return [pscustomobject]@{ StatusCode = 0; Headers = @{}; Body = $null }
    }

    $body = $response.Content
    if ($body -is [string] -and $body.Trim() -and "$($response.Headers['Content-Type'])" -match 'json') {
        $body = $body | ConvertFrom-Json -Depth 20
    }
    [pscustomobject]@{ StatusCode = [int]$response.StatusCode; Headers = $response.Headers; Body = $body }
}

function Get-HeaderValue {
    <#
    .SYNOPSIS
    Reads one response header by name, case-insensitively, from any dictionary shape.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowNull()]
        [object]$Headers,

        [Parameter(Mandatory)]
        [string]$Name
    )

    if ($null -eq $Headers) {
        return $null
    }
    foreach ($key in @($Headers.Keys)) {
        if ($key -eq $Name) {
            return [string](@($Headers[$key])[0])
        }
    }
    $null
}

function Get-RetryDelay {
    <#
    .SYNOPSIS
    Seconds to wait before the next attempt: Retry-After when the server sends it, otherwise longer each time.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory)]
        [object]$Response,

        [Parameter(Mandatory)]
        [int]$Attempt
    )

    $seconds = 0
    $retryAfter = Get-HeaderValue -Headers $Response.Headers -Name 'Retry-After'
    if ($retryAfter -and [int]::TryParse($retryAfter, [ref]$seconds)) {
        return [int][math]::Min([math]::Max($seconds, 1), 120)
    }
    [int][math]::Min([math]::Pow(2, $Attempt), 60)
}

function Get-ErrorText {
    <#
    .SYNOPSIS
    A short reason from an error response: the service's error code and the start of its message.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowNull()]
        [object]$Body
    )

    if ($null -eq $Body -or $Body -is [string] -or $Body -is [byte[]]) {
        return ''
    }
    $detail = $Body.PSObject.Properties['error']
    if (-not $detail) {
        return ''
    }
    if ($detail.Value -is [string]) {
        # Entra's sign-in endpoint: { "error": "invalid_client", "error_description": "AADSTS70021: ..." }
        $text = '{0}: {1}' -f $detail.Value, $Body.error_description
    }
    else {
        $text = '{0}: {1}' -f $detail.Value.code, $detail.Value.message
    }
    $text = ($text -replace '\s+', ' ').Trim(' ', ':')
    if ($text.Length -gt 300) {
        $text = $text.Substring(0, 300) + '...'
    }
    $text
}
