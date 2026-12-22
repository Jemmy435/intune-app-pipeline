function ConvertTo-Target {
    <#
    .SYNOPSIS
    Checks a group ID from the settings. For everyone, "allDevices" and "allUsers" work too.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowNull()]
        [AllowEmptyString()]
        [string]$Value,

        [Parameter(Mandatory)]
        [string]$Name,

        [switch]$AllowAll
    )

    $id = [guid]::Empty
    if ($AllowAll -and $Value -in 'allDevices', 'allUsers') {
        return $Value
    }
    if (-not [guid]::TryParse($Value, [ref]$id)) {
        throw "$Name has to be the ID of an Entra group$(if ($AllowAll) { ', allDevices or allUsers' })."
    }
    "group:$id"
}

function Get-WantedAssignment {
    <#
    .SYNOPSIS
    Who should get an entry in its current ring, as short texts such as "required>group:<id>".
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)]
        [string]$Kind,

        [Parameter(Mandatory)]
        [string]$Ring,

        [Parameter(Mandatory)]
        [object]$Target
    )

    if ($Kind -eq 'install') {
        # Company Portal is about people, so "all devices" isn't possible there.
        return @("available>$(if ($Target.Everyone -eq 'allDevices') { 'allUsers' } else { $Target.Everyone })")
    }
    switch ($Ring) {
        'pilot' { return @("required>$($Target.Pilot)") }
        'everyone' {
            if ($Target.Everyone -like 'group:*' -and $Target.Everyone -ne $Target.Pilot) {
                return @("required>$($Target.Pilot)", "required>$($Target.Everyone)")
            }
            return @("required>$($Target.Everyone)")
        }
    }
    @()
}

function ConvertTo-GraphAssignment {
    # "required>group:<id>" as Microsoft Graph wants it.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Text
    )

    $intent, $who = $Text -split '>', 2
    $target = switch -Regex ($who) {
        '^group:(.+)$' { [ordered]@{ '@odata.type' = '#microsoft.graph.groupAssignmentTarget'; groupId = $Matches[1] } }
        '^allDevices$' { [ordered]@{ '@odata.type' = '#microsoft.graph.allDevicesAssignmentTarget' } }
        '^allUsers$' { [ordered]@{ '@odata.type' = '#microsoft.graph.allLicensedUsersAssignmentTarget' } }
    }
    [ordered]@{
        '@odata.type' = '#microsoft.graph.mobileAppAssignment'
        intent        = $intent
        target        = $target
        settings      = [ordered]@{
            '@odata.type'                = '#microsoft.graph.win32LobAppAssignmentSettings'
            notifications                = if ($intent -eq 'required') { 'showReboot' } else { 'showAll' }
            deliveryOptimizationPriority = 'notConfigured'
        }
    }
}

function ConvertFrom-GraphAssignment {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [object]$Assignment
    )

    $who = switch -Regex ($Assignment.target.'@odata.type') {
        'groupAssignmentTarget$' { "group:$($Assignment.target.groupId)" }
        'allDevicesAssignmentTarget$' { 'allDevices' }
        'allLicensedUsersAssignmentTarget$' { 'allUsers' }
        default { "other:$_" }
    }
    '{0}>{1}' -f $Assignment.intent, $who
}
