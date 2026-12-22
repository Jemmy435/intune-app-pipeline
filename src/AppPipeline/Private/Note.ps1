# What the pipeline knows about an app in Intune is written in that app's Notes field, so there's no database.

function ConvertTo-AppNote {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [object]$Entry
    )

    $data = [ordered]@{
        app = $Entry.App; kind = $Entry.Kind; version = $Entry.Version; build = $Entry.Build
        ring = $Entry.Ring; since = $Entry.Since.ToString('yyyy-MM-ddTHH:mm:ssZ', [cultureinfo]::InvariantCulture)
    }
    if ($Entry.Asked) {
        $data.asked = $Entry.Asked.ToString('yyyy-MM-ddTHH:mm:ssZ', [cultureinfo]::InvariantCulture)
    }
    "Managed by intune-app-pipeline. Changes made here by hand are undone.`n" + ($data | ConvertTo-Json -Compress)
}

function ConvertFrom-AppNote {
    # $null when the pipeline didn't make this app, so it never touches anyone else's.
    [CmdletBinding()]
    param(
        [AllowNull()]
        [AllowEmptyString()]
        [string]$Text
    )

    if ($Text -notmatch '(?s)^Managed by intune-app-pipeline\..*?(\{.*\})\s*$') {
        return $null
    }
    try {
        $data = $Matches[1] | ConvertFrom-Json
        [pscustomobject]@{
            App = $data.app; Kind = $data.kind; Version = $data.version; Build = $data.build; Ring = $data.ring
            Since = ([datetime]$data.since).ToUniversalTime()
            Asked = if ($data.asked) { ([datetime]$data.asked).ToUniversalTime() } else { $null }
        }
    }
    catch {
        $null
    }
}
