@{
    RootModule        = 'AppPipeline.psm1'
    ModuleVersion     = '1.0.0'
    GUID              = '6b0f7c52-6f0b-4b39-9f5a-2f9c5d8e41a7'
    Author            = 'Jemmy'
    Description       = 'Keeps Windows apps in Microsoft Intune up to date: find, test, approve, pilot, then everyone.'
    PowerShellVersion = '7.4'
    FunctionsToExport = @(
        'Build-AppPackage'
        'Compare-AppVersion'
        'ConvertTo-DeviceScript'
        'ConvertTo-Win32App'
        'Edit-AppVersion'
        'Export-PackageFolder'
        'Find-AppUpdate'
        'Get-AppBuildId'
        'Get-AppDefinition'
        'Get-DeploymentPlan'
        'Get-InstallResult'
        'Get-ManagedApp'
        'Get-PipelineConfig'
        'Get-RingDecision'
        'Get-WingetVersion'
        'Initialize-PipelineTransport'
        'Initialize-WingetCopy'
        'Invoke-Deployment'
        'Invoke-PipelineRequest'
        'Protect-PackageContent'
        'Publish-IntuneApp'
        'Register-PipelineTransport'
        'Save-AppDefinition'
        'Save-Installer'
        'Select-WingetInstaller'
        'Send-TeamsCard'
    )
    CmdletsToExport   = @()
    VariablesToExport = @()
    AliasesToExport   = @()
}
