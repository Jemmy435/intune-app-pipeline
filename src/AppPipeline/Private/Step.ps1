function Invoke-DeploymentStep {
    <#
    .SYNOPSIS
    Carries out one step of a plan.

    .DESCRIPTION
    The note is always written before the assignment. If a run is cut off in between, the next one sees an assignment that
    doesn't fit the note and finishes the job, in the right direction: a stopped rollout stays stopped.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object]$Step,

        [Parameter(Mandatory)]
        [object]$App,

        [AllowNull()]
        [object]$Package,

        [Parameter(Mandatory)]
        [object]$Config,

        [Parameter(Mandatory)]
        [datetime]$Now
    )

    $entry = $Step.Entry
    switch ($Step.Action) {
        'Remove' {
            Remove-IntuneApp -Id $entry.Id
        }
        { $_ -in 'StartPilot', 'AddToPortal', 'RefreshPortal' } {
            $kind = if ($Step.Action -eq 'StartPilot') { 'update' } else { 'install' }
            $new = [pscustomobject]@{
                Id = if ($entry) { $entry.Id } else { '' }
                App = $App.Key; Kind = $kind; Version = $App.version
                Build = Get-AppBuildId -App $App -WithPortalText:($kind -eq 'install')
                Ring = if ($kind -eq 'update') { 'pilot' } else { 'portal' }
                Since = $Now; Asked = $null
            }
            $body = ConvertTo-Win32App -App $App -Kind $kind -Note (ConvertTo-AppNote -Entry $new)
            $id = Publish-IntuneApp -Body $body -Package $Package -Id $new.Id
            if (-not $entry) {
                Write-IntuneAssignment -Id $id -Wanted (Get-WantedAssignment -Kind $kind -Ring $new.Ring -Target $Config.Target)
            }
        }
        { $_ -in 'Promote', 'Stop' } {
            $entry.Ring = if ($Step.Action -eq 'Promote') { 'everyone' } else { 'stopped' }
            $entry.Since = $Now
            $entry.Asked = $null
            Write-IntuneNote -Entry $entry
            Write-IntuneAssignment -Id $entry.Id -Wanted (Get-WantedAssignment -Kind $entry.Kind -Ring $entry.Ring -Target $Config.Target)
        }
        'Ask' {
            $entry.Asked = $Now
            Write-IntuneNote -Entry $entry
        }
        'Assign' {
            Write-IntuneAssignment -Id $entry.Id -Wanted (Get-WantedAssignment -Kind $entry.Kind -Ring $entry.Ring -Target $Config.Target)
        }
    }
}
