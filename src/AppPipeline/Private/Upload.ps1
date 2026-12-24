function Wait-FileState {
    <#
    .SYNOPSIS
    Waits until Intune has finished one step with an uploaded file: azureStorageUriRequest, azureStorageUriRenewal or commitFile.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$FilePath,

        [Parameter(Mandatory)]
        [string]$Step
    )

    for ($i = 0; $i -lt 120; $i++) {
        $file = Invoke-Graph -Method Get -Path $FilePath -Label 'Checking the upload'
        if ($file.uploadState -eq "${Step}Success") {
            return $file
        }
        if ($file.uploadState -ne "${Step}Pending") {
            throw "Intune refused the file: $($file.uploadState)."
        }
        & $script:Transport.Sleep 5
    }
    throw "Intune didn't finish the step $Step within 10 minutes."
}

function Wait-AppPublished {
    <#
    .SYNOPSIS
    Waits until Intune has published an app. Before that, it can't be assigned.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object]$Entry
    )

    for ($i = 0; $i -lt 120; $i++) {
        $app = Invoke-Graph -Method Get -Path (Get-EntryPath -Entry $Entry) -Label 'Checking the app'
        if ($app.publishingState -eq 'published') {
            return
        }
        & $script:Transport.Sleep 5
    }
    throw "Intune didn't publish the app within 10 minutes."
}

function Send-PackageFile {
    <#
    .SYNOPSIS
    Uploads the encrypted package in blocks of 8 MB to the address that Intune hands out, and renews that address in time.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object]$Package,

        [Parameter(Mandatory)]
        [string]$FilePath
    )

    $file = Wait-FileState -FilePath $FilePath -Step 'azureStorageUriRequest'
    $blocks = [System.Collections.Generic.List[string]]::new()
    $stream = [System.IO.File]::OpenRead($Package.Path)
    try {
        while ($stream.Position -lt $stream.Length) {
            $expires = $file.azureStorageUriExpirationDateTime
            if ($expires -and ([datetime]$expires).ToUniversalTime() -lt (& $script:Transport.Now).AddMinutes(5)) {
                $null = Invoke-Graph -Method Post -Path "$FilePath/renewUpload" -Label 'Renewing the upload address'
                $file = Wait-FileState -FilePath $FilePath -Step 'azureStorageUriRenewal'
            }
            $id = [Convert]::ToBase64String([System.Text.Encoding]::ASCII.GetBytes($blocks.Count.ToString('0000')))
            $block = [byte[]]::new([math]::Min(8MB, $stream.Length - $stream.Position))
            $stream.ReadExactly($block, 0, $block.Length)
            $null = Invoke-PipelineRequest -Method Put -Label 'Uploading a block' -Body $block -ContentType 'application/octet-stream' `
                -Uri "$($file.azureStorageUri)&comp=block&blockid=$([uri]::EscapeDataString($id))" -Headers @{ 'x-ms-blob-type' = 'BlockBlob' }
            $blocks.Add($id)
        }
    }
    finally {
        $stream.Dispose()
    }

    $list = '<?xml version="1.0" encoding="utf-8"?><BlockList>{0}</BlockList>' -f (($blocks | ForEach-Object { "<Latest>$_</Latest>" }) -join '')
    $null = Invoke-PipelineRequest -Method Put -Label 'Finishing the upload' -Body $list -ContentType 'text/plain' -Uri "$($file.azureStorageUri)&comp=blocklist"
}

function Remove-IntuneApp {
    <#
    .SYNOPSIS
    Deletes an entry in Intune. The program stays on the laptops: Intune only forgets the entry.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [object]$Entry
    )

    if ($PSCmdlet.ShouldProcess($Entry.Id, 'Delete the app entry in Intune')) {
        $null = Invoke-Graph -Method Delete -Path (Get-EntryPath -Entry $Entry) -Label 'Deleting an entry' -AllowStatus 404
    }
}

function Write-IntuneAssignment {
    # Gives an entry to the people and laptops that should have it in its ring, and to nobody else.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object]$Entry,

        [Parameter(Mandatory)]
        [object]$Target
    )

    $wanted = @(Get-WantedAssignment -Entry $Entry -Target $Target | Where-Object { $_ })
    $null = Invoke-Graph -Method Post -Path "$(Get-EntryPath -Entry $Entry)/assign" -Label 'Assigning the app' `
        -Body @{ mobileAppAssignments = @($wanted | ForEach-Object { ConvertTo-GraphAssignment -Text $_ -Platform $Entry.Platform }) }
}

function Write-IntuneNote {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object]$Entry
    )

    $null = Invoke-Graph -Method Patch -Path (Get-EntryPath -Entry $Entry) -Label 'Updating the notes' `
        -Body ([ordered]@{ '@odata.type' = "#$($script:GraphApp[$Entry.Platform].Type)"; notes = (ConvertTo-AppNote -Entry $Entry) })
}
