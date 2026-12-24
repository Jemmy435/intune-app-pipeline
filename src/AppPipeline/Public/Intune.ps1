function Get-ManagedApp {
    <#
    .SYNOPSIS
    The apps in Intune that this pipeline made, with their ring and who they are assigned to. All others are ignored.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('windows', 'mac')]
        [string]$Platform
    )

    $graph = $script:GraphApp[$Platform]
    foreach ($item in Get-GraphCollection -Path "$($graph.Path)?`$filter=isof('$($graph.Type)')" -Label 'Reading the apps in Intune') {
        foreach ($field in 'notes', 'publishingState') {
            if (-not $item.PSObject.Properties[$field]) {
                # Better to stop than to think that nothing exists yet and to create everything again.
                throw "Intune left out the field $field of '$($item.displayName)', so the pipeline can't tell what is there."
            }
        }
        $entry = ConvertFrom-AppNote -Text $item.notes
        if (-not $entry) {
            continue
        }
        # One by one: Microsoft has deprecated the list of apps with $expand=assignments.
        $assignments = Get-GraphCollection -Path "$($graph.Path)/$($item.id)/assignments" -Label 'Reading the assignments'
        $entry | Add-Member -NotePropertyMembers @{
            Id         = $item.id
            Platform   = $Platform
            Published  = $item.publishingState -ne 'notPublished'
            Assignment = @($assignments | Where-Object { $_ } | ForEach-Object { ConvertFrom-GraphAssignment -Assignment $_ })
        } -PassThru
    }
}

function ConvertTo-Win32App {
    <#
    .SYNOPSIS
    The app as Microsoft Graph wants it (win32LobApp, v1.0).

    .PARAMETER Kind
    install: the entry in Company Portal. update: an entry that only concerns laptops that already have the app.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object]$App,

        [Parameter(Mandatory)]
        [ValidateSet('install', 'update')]
        [string]$Kind,

        [Parameter(Mandatory)]
        [string]$Note
    )

    $rule = {
        param($Mode)
        [ordered]@{
            '@odata.type'         = '#microsoft.graph.win32LobAppPowerShellScriptRule'
            ruleType              = 'detection'
            enforceSignatureCheck = $false
            runAs32Bit            = $false
            scriptContent         = [Convert]::ToBase64String((ConvertTo-ScriptByte -Text (ConvertTo-DeviceScript -App $App -Mode $Mode)))
            operationType         = 'notConfigured'
            operator              = 'notConfigured'
        }
    }

    $rules = @(& $rule $(if ($Kind -eq 'update') { 'DetectVersion' } else { 'DetectAny' }))
    if ($Kind -eq 'update') {
        # "Is the app there?", and not "is it older?". Otherwise a laptop could change from installed to not applicable right
        # after a good update, and the pilot would lose the results it's waiting for. The detection rule looks at the version.
        $hasApp = & $rule 'Require'
        $hasApp.ruleType = 'requirement'
        $hasApp.displayName = 'The app is already installed'
        $hasApp.runAsAccount = 'system'
        $hasApp.operationType = 'string'
        $hasApp.operator = 'equal'
        $hasApp.comparisonValue = 'Installed'
        $rules += $hasApp
    }

    $command = 'powershell.exe -NoProfile -ExecutionPolicy Bypass -File App.ps1 -Action'
    [ordered]@{
        '@odata.type'                  = '#microsoft.graph.win32LobApp'
        displayName                    = if ($Kind -eq 'update') { "Update: $($App.name) $($App.version)" } else { $App.name }
        description                    = if ($Kind -eq 'update') { "Updates $($App.name) to $($App.version) where an older version is installed." } else { $App.description }
        publisher                      = $App.publisher
        owner                          = $App.owner
        informationUrl                 = if ($App.releaseNotes) { $App.releaseNotes } else { $null }
        notes                          = $Note
        fileName                       = 'IntunePackage.intunewin'
        setupFilePath                  = 'App.ps1'
        installCommandLine             = "$command Install"
        uninstallCommandLine           = "$command Uninstall"
        applicableArchitectures        = 'x64'
        minimumSupportedWindowsRelease = 'Windows11_23H2'
        installExperience              = [ordered]@{ runAsAccount = 'system'; deviceRestartBehavior = 'suppress' }
        returnCodes                    = @(
            [ordered]@{ returnCode = 0; type = 'success' }
            [ordered]@{ returnCode = 1707; type = 'success' }
            [ordered]@{ returnCode = 3010; type = 'softReboot' }
            [ordered]@{ returnCode = 1641; type = 'hardReboot' }
            [ordered]@{ returnCode = 1618; type = 'retry' }
        )
        rules                          = $rules
    }
}

function ConvertTo-MacApp {
    <#
    .SYNOPSIS
    The app as Microsoft Graph wants it for a Mac (macOSPkgApp, beta).

    .PARAMETER Kind
    install: the entry in Company Portal. update: the entry for the pilot.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object]$App,

        [Parameter(Mandatory)]
        [ValidateSet('install', 'update')]
        [string]$Kind,

        [Parameter(Mandatory)]
        [string]$Note
    )

    $script = ConvertTo-MacScript -App $App
    [ordered]@{
        '@odata.type'                   = '#microsoft.graph.macOSPkgApp'
        displayName                     = if ($Kind -eq 'update') { "Update: $($App.name) $($App.version)" } else { $App.name }
        description                     = if ($Kind -eq 'update') { "Brings $($App.name) $($App.version) to the pilot before everyone else." } else { $App.description }
        publisher                       = $App.publisher
        owner                           = $App.owner
        informationUrl                  = if ($App.releaseNotes) { $App.releaseNotes } else { $null }
        notes                           = $Note
        fileName                        = "$($App.Key).pkg"
        # How Intune knows whether the app is there. False means: another version than this one doesn't count.
        primaryBundleId                 = $App.installed.id
        primaryBundleVersion            = $App.installed.version
        includedApps                    = @([ordered]@{ '@odata.type' = '#microsoft.graph.macOSIncludedApp'; bundleId = $App.installed.id; bundleVersion = $App.installed.version })
        ignoreVersionDetection          = $false
        minimumSupportedOperatingSystem = @{ v15_0 = $true } # the oldest one that Intune supports
        preInstallScript                = if ($script) { @{ scriptContent = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($script)) } } else { $null }
    }
}

function Publish-IntuneApp {
    <#
    .SYNOPSIS
    Creates an app in Intune with its content, or replaces the content of an existing one.

    .DESCRIPTION
    The same steps as Microsoft's sample: create the app, ask for an upload address, upload in blocks, hand over the keys,
    and make the new content the current one. A half-finished new app is removed again.

    .PARAMETER Entry
    What the pipeline knows about it. Without an Id it's a new one, and then the Id is filled in here.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object]$Entry,

        [Parameter(Mandatory)]
        [System.Collections.IDictionary]$Body,

        [Parameter(Mandatory)]
        [object]$Package
    )

    $graph = $script:GraphApp[$Entry.Platform]
    $isNew = -not $Entry.Id
    if ($isNew) {
        $Entry.Id = (Invoke-Graph -Method Post -Path $graph.Path -Body $Body -Label 'Creating the app').id
    }
    try {
        $path = Get-EntryPath -Entry $Entry
        $contents = "$path/$($graph.Type)/contentVersions"
        $version = (Invoke-Graph -Method Post -Path $contents -Body @{} -Label 'Creating a content version').id
        $file = Invoke-Graph -Method Post -Path "$contents/$version/files" -Label 'Announcing the file' -Body ([ordered]@{
                '@odata.type' = '#microsoft.graph.mobileAppContentFile'
                name          = $Body.fileName
                size          = $Package.Size
                sizeEncrypted = $Package.EncryptedSize
                manifest      = $null
                isDependency  = $false
            })
        $filePath = "$contents/$version/files/$($file.id)"
        Send-PackageFile -Package $Package -FilePath $filePath
        & $script:Transport.Sleep 5 # as in Microsoft's sample
        $null = Invoke-Graph -Method Post -Path "$filePath/commit" -Body @{ fileEncryptionInfo = $Package.Encryption } -Label 'Handing over the keys'
        $null = Wait-FileState -FilePath $filePath -Step 'commitFile'

        # For an existing app this also replaces its texts and rules, in the same call, so they always match the content.
        $change = if ($isNew) { [ordered]@{ '@odata.type' = $Body.'@odata.type' } } else { $Body }
        $change.committedContentVersion = [string]$version
        $null = Invoke-Graph -Method Patch -Path $path -Body $change -Label 'Switching to the new content'
        Wait-AppPublished -Entry $Entry
    }
    catch {
        if ($isNew) {
            try { Remove-IntuneApp -Entry $Entry } catch { Write-Warning "A half-finished app stayed behind in Intune ($($Entry.Id)). The next run removes it." }
        }
        throw
    }
}

function Get-InstallResult {
    <#
    .SYNOPSIS
    Counts laptops by result for one app. Names of laptops and people stay in Intune.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Id
    )

    $job = Invoke-Graph -Method Post -Path '/deviceManagement/reports/exportJobs' -Label 'Asking for the install report' -Body ([ordered]@{
            reportName       = 'DeviceInstallStatusByApp'
            filter           = "(ApplicationId eq '$Id')"
            select           = @('DeviceId', 'InstallState', 'ErrorCode')
            format           = 'csv'
            localizationType = 'localizedValuesAsAdditionalColumn'
        })
    for ($i = 0; $job.status -notin 'completed', 'failed'; $i++) {
        if ($i -ge 60) {
            throw 'The install report took longer than 5 minutes.'
        }
        & $script:Transport.Sleep 5
        $job = Invoke-Graph -Method Get -Path "/deviceManagement/reports/exportJobs('$($job.id)')" -Label 'Waiting for the install report'
    }
    if ($job.status -eq 'failed') {
        throw 'Intune could not make the install report.'
    }

    $result = [pscustomobject]@{ Installed = 0; Failed = 0; Busy = 0; Pending = 0; NotApplicable = 0; Unknown = 0; ErrorCode = @() }
    $rows = @(ConvertFrom-ReportZip -Bytes (Invoke-PipelineRequest -Method Get -Uri $job.url -Label 'Downloading the install report').Body)
    $codes = [System.Collections.Generic.List[string]]::new()
    foreach ($device in $rows | Group-Object -Property DeviceId) {
        # With assignments to people, a laptop can be listed once per person. The worst result counts.
        $states = @($device.Group | ForEach-Object { ConvertTo-InstallState -Row $_ })
        $state = foreach ($candidate in 'Failed', 'Busy', 'Pending', 'Installed', 'NotApplicable', 'Unknown') {
            if ($states.Name -contains $candidate) { $candidate; break }
        }
        $result.$state++
        if ($state -eq 'Failed') {
            $codes.Add(($states | Where-Object Name -eq 'Failed' | Select-Object -First 1).Code)
        }
    }
    $result.ErrorCode = @($codes | Sort-Object -Unique)
    $result
}
