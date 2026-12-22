function Get-GraphToken {
    <#
    .SYNOPSIS
    Signs in to Microsoft Graph with the proof of identity that GitHub gives this job (OIDC). No secret is stored.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    $now = & $script:Transport.Now
    if ($script:GraphToken -and $script:GraphToken.ExpiresOn -gt $now.AddMinutes(5)) {
        return $script:GraphToken.Value
    }
    foreach ($name in 'AZURE_TENANT_ID', 'AZURE_CLIENT_ID', 'ACTIONS_ID_TOKEN_REQUEST_URL', 'ACTIONS_ID_TOKEN_REQUEST_TOKEN') {
        if (-not [Environment]::GetEnvironmentVariable($name)) {
            throw "$name is empty. This has to run in the deploy workflow, after the setup in docs/setup.md."
        }
    }

    $proof = Invoke-PipelineRequest -Method Get -Label 'GitHub proof of identity' `
        -Uri "$env:ACTIONS_ID_TOKEN_REQUEST_URL&audience=api%3A%2F%2FAzureADTokenExchange" `
        -Headers @{ Authorization = "bearer $env:ACTIONS_ID_TOKEN_REQUEST_TOKEN" }

    $form = [ordered]@{
        client_id             = $env:AZURE_CLIENT_ID
        scope                 = 'https://graph.microsoft.com/.default'
        grant_type            = 'client_credentials'
        client_assertion_type = 'urn:ietf:params:oauth:client-assertion-type:jwt-bearer'
        client_assertion      = $proof.Body.value
    }
    $body = ($form.Keys | ForEach-Object { '{0}={1}' -f $_, [uri]::EscapeDataString($form[$_]) }) -join '&'
    $answer = Invoke-PipelineRequest -Method Post -Label 'Entra sign-in' -Body $body -ContentType 'application/x-www-form-urlencoded' `
        -Uri "https://login.microsoftonline.com/$env:AZURE_TENANT_ID/oauth2/v2.0/token"

    $script:GraphToken = @{ Value = $answer.Body.access_token; ExpiresOn = $now.AddSeconds([int]$answer.Body.expires_in) }
    $script:GraphToken.Value
}

function Invoke-Graph {
    <#
    .SYNOPSIS
    Calls Microsoft Graph v1.0 and returns the body of the answer.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('Get', 'Post', 'Patch', 'Delete')]
        [string]$Method,

        [Parameter(Mandatory)]
        [string]$Path,

        [Parameter(Mandatory)]
        [string]$Label,

        [AllowNull()]
        [object]$Body,

        [int[]]$AllowStatus = @()
    )

    $request = @{
        Method      = $Method
        Uri         = if ($Path -match '^https://graph\.microsoft\.com/') { $Path } else { "https://graph.microsoft.com/v1.0$Path" }
        Label       = $Label
        Headers     = @{ Authorization = "Bearer $(Get-GraphToken)" }
        AllowStatus = $AllowStatus
    }
    if ($null -ne $Body) {
        $request.Body = [System.Text.Encoding]::UTF8.GetBytes(($Body | ConvertTo-Json -Depth 10 -Compress))
    }
    (Invoke-PipelineRequest @request).Body
}

function Get-GraphCollection {
    <#
    .SYNOPSIS
    Reads all pages of a list.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [Parameter(Mandatory)]
        [string]$Label
    )

    $next = $Path
    while ($next) {
        $page = Invoke-Graph -Method Get -Path $next -Label $Label
        $page.value
        $next = $page.'@odata.nextLink'
    }
}
