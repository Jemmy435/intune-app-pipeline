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
            Remove-IntuneApp -Entry $entry
        }
        { $_ -in 'StartPilot', 'AddToPortal', 'RefreshPortal' } {
            $kind = if ($Step.Action -eq 'StartPilot') { 'update' } else { 'install' }
            $new = [pscustomobject]@{
                Id = if ($entry) { $entry.Id } else { '' }
                Platform = $App.platform; App = $App.Key; Kind = $kind; Version = $App.version
                Build = Get-AppBuildId -App $App -WithPortalText:($kind -eq 'install')
                Ring = if ($kind -eq 'update') { 'pilot' } else { $Step.Ring }
                Since = $Now; Asked = $null
            }
            $content = @{ App = $App; Kind = $kind; Note = ConvertTo-AppNote -Entry $new }
            $body = if ($App.platform -eq 'mac') { ConvertTo-MacApp @content } else { ConvertTo-Win32App @content }
            Publish-IntuneApp -Entry $new -Body $body -Package $Package
            if (-not $entry -or $entry.Ring -ne $new.Ring) {
                Write-IntuneAssignment -Entry $new -Target $Config.Target
            }
        }
        { $_ -in 'Push', 'Offer' } {
            $entry.Ring = $Step.Ring
            $entry.Since = $Now
            Write-IntuneNote -Entry $entry
            Write-IntuneAssignment -Entry $entry -Target $Config.Target
        }
        { $_ -in 'Promote', 'Stop' } {
            $entry.Ring = if ($Step.Action -eq 'Promote') { 'everyone' } else { 'stopped' }
            $entry.Since = $Now
            $entry.Asked = $null
            Write-IntuneNote -Entry $entry
            Write-IntuneAssignment -Entry $entry -Target $Config.Target
        }
        'Ask' {
            $entry.Asked = $Now
            Write-IntuneNote -Entry $entry
        }
        'Assign' {
            Write-IntuneAssignment -Entry $entry -Target $Config.Target
        }
    }
}
