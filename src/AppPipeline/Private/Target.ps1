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
        [object]$Entry,

        [Parameter(Mandatory)]
        [object]$Target
    )

    if ($Entry.Kind -eq 'install' -and $Entry.Ring -eq 'portal') {
        # Company Portal is about people, so "all devices" isn't possible there.
        return @("available>$(if ($Target.Everyone -eq 'allDevices') { 'allUsers' } else { $Target.Everyone })")
    }
    switch ($Entry.Ring) {
        'pilot' { return @("required>$($Target.Pilot)") }
        'everyone' {
            if ($Entry.Platform -eq 'mac') {
                # On a Mac, "required" would also install the app for people who never wanted it. The others get the new version
                # from the entry in Company Portal: Intune updates every Mac that has the app from there.
                return @("required>$($Target.Pilot)")
            }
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
        [string]$Text,

        [Parameter(Mandatory)]
        [string]$Platform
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
        settings      = if ($Platform -eq 'windows') {
            [ordered]@{
                '@odata.type'                = '#microsoft.graph.win32LobAppAssignmentSettings'
                notifications                = if ($intent -eq 'required') { 'showReboot' } else { 'showAll' }
                deliveryOptimizationPriority = 'notConfigured'
            }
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
