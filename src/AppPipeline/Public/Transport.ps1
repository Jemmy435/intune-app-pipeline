function Initialize-PipelineTransport {
    <#
    .SYNOPSIS
    Connects the real HTTP client, downloads and clock, and forgets any token.
    #>
    [CmdletBinding()]
    param()

    $script:Transport = @{
        Send     = { param([hashtable]$Request) Invoke-PipelineHttp -Request $Request }
        Download = { param([string]$Uri, [string]$Path) Invoke-WebRequest -Uri $Uri -OutFile $Path -MaximumRetryCount 3 -RetryIntervalSec 5 -TimeoutSec 900 }
        Sleep    = { param([int]$Seconds) Start-Sleep -Seconds $Seconds }
        Now      = { [datetime]::UtcNow }
    }
    $script:GraphToken = $null
}

function Register-PipelineTransport {
    <#
    .SYNOPSIS
    Swaps the HTTP client, downloads and clock for test doubles, so tests never touch a real tenant.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [scriptblock]$Send,

        [scriptblock]$Download = { throw 'No download expected.' },

        [scriptblock]$Now = { [datetime]::UtcNow }
    )

    $script:Transport = @{ Send = $Send; Download = $Download; Sleep = { param([int]$Seconds) $null = $Seconds }; Now = $Now }
    $script:GraphToken = $null
}

function Invoke-PipelineRequest {
    <#
    .SYNOPSIS
    Sends a request, and tries again after throttling, time-outs and 5xx errors.

    .DESCRIPTION
    Errors name the request by its Label, never by its address, because the Teams and upload addresses are secrets.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('Get', 'Post', 'Put', 'Patch', 'Delete')]
        [string]$Method,

        [Parameter(Mandatory)]
        [string]$Uri,

        [Parameter(Mandatory)]
        [string]$Label,

        [hashtable]$Headers = @{},

        [AllowNull()]
        [object]$Body,

        [string]$ContentType = 'application/json',

        [ValidateRange(1, 10)]
        [int]$MaxAttempts = 5,

        [int[]]$AllowStatus = @()
    )

    for ($attempt = 1; ; $attempt++) {
        $request = @{ Method = $Method; Uri = $Uri; Headers = $Headers; Body = $Body; ContentType = $ContentType }
        $response = & $script:Transport.Send $request
        $status = [int]$response.StatusCode
        if (($status -ge 200 -and $status -lt 300) -or $AllowStatus -contains $status) {
            return $response
        }

        $reason = Get-ErrorText -Body $response.Body
        if ((Get-HeaderValue -Headers $response.Headers -Name 'x-msft-approval-code') -or $reason -match 'x-msft-approval') {
            throw 'Multi Admin Approval protects apps in this tenant, so Intune refuses changes from the pipeline. Add the pipeline''s app registration to the Exclusions of that access policy (docs/setup.md). The pull request is already the second approval.'
        }

        # GitHub throttles with 403, and then says when to come back.
        $isThrottled = $status -eq 429 -or ($status -eq 403 -and (Get-HeaderValue -Headers $response.Headers -Name 'Retry-After'))
        $canRetry = $isThrottled -or $status -in 0, 408 -or ($status -ge 500 -and $status -le 504)
        if (-not $canRetry -or $attempt -ge $MaxAttempts) {
            $detail = if ($status -eq 0) { 'no answer' } else { "HTTP $status" }
            if ($reason) {
                $detail += ", $reason"
            }
            throw "$Label failed after $attempt attempt(s): $detail"
        }
        & $script:Transport.Sleep (Get-RetryDelay -Response $response -Attempt $attempt)
    }
}
