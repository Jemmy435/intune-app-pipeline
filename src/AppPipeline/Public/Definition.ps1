function Get-AppDefinition {
    <#
    .SYNOPSIS
    Reads the approved apps and refuses anything that doesn't fit the rules, so a typo never reaches a laptop.

    .PARAMETER Name
    Only these apps, by file name without .json. Leave it out for all of them.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [string[]]$Name
    )

    $schema = Join-Path -Path $Path -ChildPath 'app.schema.json'
    $files = @(Get-ChildItem -Path $Path -Filter '*.json' | Where-Object Name -ne 'app.schema.json' | Sort-Object -Property Name)
    foreach ($wanted in $Name) {
        if ($files.BaseName -notcontains $wanted) {
            throw "There is no apps/$wanted.json."
        }
    }

    $names = @{}
    foreach ($file in $files) {
        if ($Name -and $Name -notcontains $file.BaseName) {
            continue
        }
        if ($file.BaseName -cnotmatch '^[a-z0-9]+(-[a-z0-9]+)*$') {
            throw "apps/$($file.Name): use lowercase letters, digits and hyphens in the file name."
        }
        $text = Get-Content -Path $file.FullName -Raw
        $problems = $null
        if (-not (Test-Json -Json $text -SchemaFile $schema -ErrorAction SilentlyContinue -ErrorVariable problems)) {
            throw "apps/$($file.Name) doesn't fit app.schema.json: $(($problems | Select-Object -First 3) -join ' ')"
        }

        $app = $text | ConvertFrom-Json
        $installer = $app.installer
        if (-not $installer.url.StartsWith($installer.from, [StringComparison]::Ordinal)) {
            throw "apps/$($file.Name): installer.url doesn't start with installer.from."
        }
        if ($installer.from -match '^https://github\.com/' -and $installer.from -notmatch '^https://github\.com/[^/]+/[^/]+/releases/download/') {
            throw "apps/$($file.Name): anyone can publish on GitHub, so installer.from needs the owner, the repository and /releases/download/."
        }
        if ($app.platform -eq 'mac' -and -not $installer.url.Contains($app.version)) {
            throw "apps/$($file.Name): installer.url has to contain the version. The daily search finds the next package by changing it."
        }
        try {
            $null = [regex]::new([string]$app.installed.name)
        }
        catch {
            throw "apps/$($file.Name): installed.name isn't a valid regular expression."
        }
        if ($names[$app.name]) {
            throw "apps/$($file.Name) and apps/$($names[$app.name]) have the same name. Company Portal would show only one of them."
        }
        $names[$app.name] = $file.Name
        $app | Add-Member -NotePropertyName Key -NotePropertyValue $file.BaseName -PassThru
    }
}

function Save-AppDefinition {
    <#
    .SYNOPSIS
    Writes an app file, always in the same layout, so a pull request only shows what really changed.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object]$App,

        [Parameter(Mandatory)]
        [string]$Path
    )

    $json = $App | Select-Object -Property * -ExcludeProperty Key | ConvertTo-Json -Depth 5
    $file = Join-Path -Path $Path -ChildPath "$($App.Key).json"
    [System.IO.File]::WriteAllText($file, ($json -replace "`r`n", "`n") + "`n")
}

function Get-PipelineConfig {
    <#
    .SYNOPSIS
    Reads the limits from config.json and the groups from the environment (GitHub repository variables).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )

    $config = Get-Content -Path $Path -Raw | ConvertFrom-Json
    $config | Add-Member -NotePropertyName Target -NotePropertyValue ([pscustomobject]@{
            Pilot    = ConvertTo-Target -Value $env:PILOT_GROUP_ID -Name 'PILOT_GROUP_ID'
            Everyone = ConvertTo-Target -Value $env:EVERYONE_GROUP_ID -Name 'EVERYONE_GROUP_ID' -AllowAll
        }) -PassThru
}
