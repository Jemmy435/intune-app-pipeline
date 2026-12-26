function Send-Card {
    <#
    .SYNOPSIS
    Posts one card to Teams: a heading, some lines of text and a button.

    .PARAMETER Line
    One hashtable per line, with its text and, if needed, more settings of a TextBlock such as color.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Url,

        [Parameter(Mandatory)]
        [string]$Title,

        [Parameter(Mandatory)]
        [hashtable[]]$Line,

        [string]$Button = 'Details',

        [string]$ButtonUrl = ''
    )

    $blocks = @(@{ type = 'TextBlock'; text = $Title; size = 'Medium'; weight = 'Bolder' }) + @($Line | ForEach-Object { @{ type = 'TextBlock'; wrap = $true } + $_ })
    $card = @{ type = 'AdaptiveCard'; '$schema' = 'http://adaptivecards.io/schemas/adaptive-card.json'; version = '1.4'; body = $blocks }
    if ($ButtonUrl) {
        $card.actions = @(@{ type = 'Action.OpenUrl'; title = $Button; url = $ButtonUrl })
    }
    $message = @{ type = 'message'; attachments = @(@{ contentType = 'application/vnd.microsoft.card.adaptive'; content = $card }) }
    $null = Invoke-PipelineRequest -Method Post -Uri $Url -Label 'Posting to Teams' -Body ($message | ConvertTo-Json -Depth 10 -Compress)
}
