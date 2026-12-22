# Loads the private helpers first, then the public functions, then connects the real HTTP client.
foreach ($folder in @('Private', 'Public')) {
    $path = Join-Path -Path $PSScriptRoot -ChildPath $folder
    foreach ($file in Get-ChildItem -Path $path -Filter '*.ps1' | Sort-Object -Property Name) {
        . $file.FullName
    }
}

Initialize-PipelineTransport
