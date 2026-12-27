# An Intune that lives in memory and answers the pipeline's HTTP calls, so weeks of rollouts can be tested without a tenant.
# It is strict where the real one is: every request body has to fit Microsoft's Graph schema (fixtures/graph-schema.json), every
# uploaded package is opened with the keys that came with it, and Mac packages only exist in the beta version of Graph.

$script:Schema = Get-Content -Path (Join-Path -Path $PSScriptRoot -ChildPath 'fixtures/graph-schema.json') -Raw | ConvertFrom-Json -AsHashtable
$script:PilotGroup = '11111111-1111-4111-8111-111111111111'

#region Test data

function New-TestApp {
    # An app as Get-AppDefinition returns it. The installer's content names its app and version, so tests can see what arrived.
    param([string]$Key = '7zip', [string]$Name = '7-Zip', [string]$Version = '26.06', [string]$Arguments = '/S', [switch]$Push)

    $hash = [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData((Get-TestInstaller -Name $Name -Version $Version)))
    $app = [pscustomobject]@{
        Key         = $Key
        platform    = 'windows'
        name        = $Name
        publisher   = "The makers of $Name"
        owner       = 'IT'
        description = "Everything $Name does."
        winget      = "$Key.$Key"
        version     = $Version
        installer   = [pscustomobject]@{
            type = 'exe'; from = "https://vendor.example/$Key/"; url = "https://vendor.example/$Key/$Version/$([uri]::EscapeDataString($Name)).exe"
            sha256 = $hash; signedBy = $null; arguments = $Arguments
        }
        installed   = [pscustomobject]@{ name = "^$([regex]::Escape($Name))"; version = $Version }
        uninstall   = [pscustomobject]@{ arguments = '/S' }
        processes   = @($Key)
    }
    if ($Push) { $app | Add-Member -NotePropertyName push -NotePropertyValue $true }
    $app
}

function Get-TestInstaller {
    param([string]$Name, [string]$Version)
    , [System.Text.Encoding]::UTF8.GetBytes("$Name $Version")
}

function New-TestMacApp {
    # The same for a Mac. Its installer is a real package with the ID example.<key>.
    param([string]$Key = 'gh-mac', [string]$Name = 'GitHub CLI for Mac', [string]$Version = '2.108.0', [string[]]$Process = @())

    [pscustomobject]@{
        Key          = $Key
        platform     = 'mac'
        name         = $Name
        publisher    = "The makers of $Name"
        owner        = 'IT'
        description  = "Everything $Name does."
        homebrew     = "formula/$Key"
        version      = $Version
        installer    = [pscustomobject]@{
            type = 'pkg'; from = "https://vendor.example/$Key/"; url = "https://vendor.example/$Key/$Version/example.$Key.pkg"
            sha256 = [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData((New-TestMacPackage -Id "example.$Key" -Version $Version))); signedBy = $null
        }
        installed    = [pscustomobject]@{ id = "example.$Key"; version = $Version }
        processes    = $Process
        releaseNotes = "https://vendor.example/$Key/notes/$Version"
    }
}

function New-TestMacPackage {
    # The smallest .pkg that says who it is: a xar archive with one PackageInfo, and a certificate if someone signed it.
    param([string]$Id, [string]$Version, [string]$App = '', [string]$SignedBy = '')

    $deflate = {
        param([string]$Text)
        $stream = [System.IO.MemoryStream]::new()
        $zlib = [System.IO.Compression.ZLibStream]::new($stream, [System.IO.Compression.CompressionLevel]::Optimal, $true)
        $zlib.Write([System.Text.Encoding]::UTF8.GetBytes($Text))
        $zlib.Dispose()
        , $stream.ToArray()
    }
    $highFirst = { param([byte[]]$Bytes) [Array]::Reverse($Bytes); , $Bytes }

    $info = & $deflate "<pkg-info identifier=`"$Id`" version=`"$Version`">$App</pkg-info>"
    $signature = ''
    if ($SignedBy) {
        $key = [System.Security.Cryptography.RSA]::Create(2048)
        $request = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new("CN=`"Developer ID Installer: $SignedBy`"", $key, 'SHA256', [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
        $certificate = $request.CreateSelfSigned([DateTimeOffset]::Now, [DateTimeOffset]::Now.AddDays(1)).Export('Cert')
        $signature = "<signature style=`"RSA`"><KeyInfo xmlns=`"http://www.w3.org/2000/09/xmldsig#`"><X509Data><X509Certificate>`n$([Convert]::ToBase64String($certificate, 'InsertLineBreaks'))`n</X509Certificate></X509Data></KeyInfo></signature>"
    }
    $contents = @"
<?xml version="1.0" encoding="UTF-8"?>
<xar><toc>$signature
 <file id="1"><name>Distribution</name><data><length>9</length><offset>0</offset><encoding style="application/octet-stream"/></data></file>
 <file id="2"><name>app.pkg</name><file id="3"><name>PackageInfo</name>
  <data><length>$($info.Length)</length><offset>9</offset><encoding style="application/x-gzip"/></data></file></file>
</toc></xar>
"@
    $table = & $deflate $contents
    $package = [System.IO.MemoryStream]::new()
    foreach ($part in @(
            , [System.Text.Encoding]::ASCII.GetBytes('xar!')
            , (& $highFirst ([BitConverter]::GetBytes([uint16]28)))
            , (& $highFirst ([BitConverter]::GetBytes([uint16]1)))
            , (& $highFirst ([BitConverter]::GetBytes([uint64]$table.Length)))
            , (& $highFirst ([BitConverter]::GetBytes([uint64][System.Text.Encoding]::UTF8.GetByteCount($contents))))
            , [byte[]]::new(4)
            , $table
            , [System.Text.Encoding]::ASCII.GetBytes('<script/>')
            , $info
        )) {
        $package.Write($part)
    }
    , $package.ToArray()
}

function Read-TestMacPackage {
    # What the pipeline's reader sees in a package that's in memory.
    param([byte[]]$Bytes)

    $file = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath "$([guid]::NewGuid().ToString('N')).pkg"
    try {
        [System.IO.File]::WriteAllBytes($file, $Bytes)
        Read-MacPackage -Path $file
    }
    finally {
        Remove-Item -Path $file -Force -ErrorAction SilentlyContinue
    }
}

function New-TestAppFolder {
    # A folder with test apps in place of apps/. Every company approves other apps, so no test may count on the ones there.
    param([string[]]$Key = @('7zip', 'git', 'github-cli-mac'))

    $folder = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath "apps-$([guid]::NewGuid().ToString('N'))"
    $null = New-Item -Path $folder -ItemType Directory
    Copy-Item -Path (Join-Path -Path $PSScriptRoot -ChildPath '../apps/app.schema.json') -Destination $folder
    foreach ($name in $Key) { Copy-Item -Path (Join-Path -Path $PSScriptRoot -ChildPath "fixtures/apps/$name.json") -Destination $folder }
    $folder
}

function New-TestConfig {
    param([string]$Everyone = 'allDevices')

    $env:PILOT_GROUP_ID = $script:PilotGroup
    $env:EVERYONE_GROUP_ID = $Everyone
    Get-PipelineConfig -Path (Join-Path -Path $PSScriptRoot -ChildPath 'fixtures/config.json')
}

#endregion

#region Checks

function Get-SchemaProblem {
    # What doesn't fit Microsoft's schema, in words. Nothing means it fits.
    param([AllowNull()]$Value, [string]$Type, [string]$At = $Type)

    if ($null -eq $Value) { return }
    if ($Type -match '^Collection\((.+)\)$') {
        $inner = $Matches[1]
        if ($Value -isnot [array]) { return "$At isn't a list" }
        for ($i = 0; $i -lt $Value.Count; $i++) { Get-SchemaProblem -Value $Value[$i] -Type $inner -At "$At[$i]" }
        return
    }
    switch -Regex ($Type) {
        '^Edm\.String$' { if ($Value -isnot [string]) { "$At isn't text" }; return }
        '^Edm\.Boolean$' { if ($Value -isnot [bool]) { "$At isn't true or false" }; return }
        '^Edm\.Int(32|64)$' { if ($Value -isnot [long] -and $Value -isnot [int]) { "$At isn't a whole number" }; return }
        '^Edm\.Binary$' { try { $null = [Convert]::FromBase64String($Value) } catch { "$At isn't base64" }; return }
        '^Edm\.' { return "$At has the type $Type, which this check doesn't know" }
    }

    $name = $Type -replace '^graph\.'
    $definition = $script:Schema.types[$name]
    if (-not $definition) { return "$At has the unknown type $Type" }
    if ($definition.ContainsKey('values')) {
        if ($definition['values'] -cnotcontains $Value) { "$At is '$Value', not one of: $($definition['values'] -join ', ')" }
        return
    }
    if ($Value -isnot [System.Collections.IDictionary]) { return "$At isn't an object" }

    # The body may name a more exact type, such as a group as the target of an assignment.
    if ($Value['@odata.type']) {
        $exact = $Value['@odata.type'] -replace '^#microsoft\.graph\.'
        $parent = $exact
        while ($parent -and $parent -ne $name) { $parent = $script:Schema.types[$parent].base }
        if (-not $parent) { return "$At is a $exact, which isn't a $name" }
        $name = $exact
    }
    $known = @{}
    for ($part = $name; $part; $part = $script:Schema.types[$part].base) {
        foreach ($property in $script:Schema.types[$part].properties.GetEnumerator()) { $known[$property.Key] = $property.Value }
    }
    foreach ($key in $Value.Keys) {
        if ($key -eq '@odata.type') { continue }
        if (-not $known.ContainsKey($key)) { "$At.$key doesn't exist on $name"; continue }
        Get-SchemaProblem -Value $Value[$key] -Type $known[$key] -At "$At.$key"
    }
}

function Open-TestPackage {
    # Opens an encrypted package with its keys, as Intune does, and returns the files in it. Written apart from the pipeline's code.
    param([byte[]]$Bytes, [System.Collections.IDictionary]$Key, [switch]$ForMac)

    $macInFile, $iv = $Bytes[0..31], $Bytes[32..47]
    $body = [byte[]]::new($Bytes.Length - 48)
    [Array]::Copy($Bytes, 48, $body, 0, $body.Length)
    $hmac = [System.Security.Cryptography.HMACSHA256]::new([Convert]::FromBase64String($Key.macKey))
    $mac = [Convert]::ToBase64String($hmac.ComputeHash($Bytes, 32, $Bytes.Length - 32))
    if ($mac -ne $Key.mac -or $mac -ne [Convert]::ToBase64String($macInFile)) { throw 'The HMAC is wrong.' }
    if ([Convert]::ToBase64String($iv) -ne $Key.initializationVector) { throw 'The IV is wrong.' }
    $aes = [System.Security.Cryptography.Aes]::Create()
    $aes.Key = [Convert]::FromBase64String($Key.encryptionKey)
    $plain = $aes.DecryptCbc($body, [byte[]]$iv, 'PKCS7')
    if ([Convert]::ToBase64String([System.Security.Cryptography.SHA256]::HashData($plain)) -ne $Key.fileDigest) { throw 'The digest is wrong.' }
    if ($Key.profileIdentifier -ne 'ProfileVersion1' -or $Key.fileDigestAlgorithm -ne 'SHA256') { throw 'The profile is unknown.' }

    $files = @{ '(size)' = $plain.Length }
    if ($ForMac) {
        $files['installer.pkg'] = $plain
        return $files
    }
    $zip = [System.IO.Compression.ZipArchive]::new([System.IO.MemoryStream]::new($plain))
    foreach ($entry in $zip.Entries) {
        $copy = [System.IO.MemoryStream]::new()
        $stream = $entry.Open()
        $stream.CopyTo($copy)
        $stream.Dispose()
        $files[$entry.FullName] = $copy.ToArray()
    }
    $files
}

#endregion

#region The fake

function New-FakeIntune {
    # Starts on Monday 21 December 2026 at 08:00 in Singapore, and connects the pipeline to this fake.
    $fake = [pscustomobject]@{
        Now             = [datetime]::new(2026, 12, 21, 0, 0, 0, [DateTimeKind]::Utc)
        Apps            = [ordered]@{}
        Files           = @{}
        Jobs            = @{}
        Results         = @{}
        Installers      = @{}
        Tokens          = @{}
        Requests        = [System.Collections.Generic.List[string]]::new()
        Downloads       = [System.Collections.Generic.List[string]]::new()
        Cards           = [System.Collections.Generic.List[object]]::new()
        Problems        = [System.Collections.Generic.List[string]]::new()
        Faults          = [System.Collections.Generic.List[hashtable]]::new()
        Pulls           = @{}
        OpenPulls       = [System.Collections.Generic.List[object]]::new()
        Homebrew        = @{}
        MinutesPerBlock = 0
        IsCut           = $false
        Count           = 0
        Pings           = 0
    }
    $env:AZURE_TENANT_ID = '22222222-2222-4222-8222-222222222222'
    $env:AZURE_CLIENT_ID = '33333333-3333-4333-8333-333333333333'
    $env:ACTIONS_ID_TOKEN_REQUEST_URL = 'https://github.example/token?api-version=2'
    $env:ACTIONS_ID_TOKEN_REQUEST_TOKEN = 'github-request-token'
    Register-PipelineTransport -Send { param([hashtable]$Request) Invoke-FakeIntune -Fake $fake -Request $Request }.GetNewClosure() `
        -Download { param([string]$Uri, [string]$Path) Save-FakeInstaller -Fake $fake -Uri $Uri -Path $Path }.GetNewClosure() `
        -Now { $fake.Now }.GetNewClosure()
    $fake
}

function New-FakePull {
    # A pull request. Checks holds how each run of 'All checks' ended.
    param([int]$Number, [string]$MergedBy = 'User', [string[]]$Checks = @('SUCCESS'), [string]$Base = 'main', [bool]$Merged = $true, [string]$CheckedBy = 'github-actions')

    # Any other app with access to the repository gets a suite too, and may never use it.
    $suites = @(@{ status = 'QUEUED'; app = @{ slug = 'some-other-app' }; checkRuns = @{ nodes = @() } })
    $suites += foreach ($check in $Checks) {
        # 'All checks' waits for the other jobs, so GitHub doesn't know it before they are done.
        $isRunning = $check -eq 'RUNNING'
        @{
            status = $(if ($isRunning) { 'IN_PROGRESS' } else { 'COMPLETED' }); app = @{ slug = $CheckedBy }
            checkRuns = @{ nodes = @(if (-not $isRunning) { @{ conclusion = $check } }) }
        }
    }
    @{
        number = $Number; merged = $Merged; baseRefName = $Base; mergedBy = @{ __typename = $MergedBy }
        headRefOid = [guid]::NewGuid().ToString('N') + '00000000'; Suites = $suites
    }
}

function Add-FakeOpenPull {
    # An open pull request of the daily job. Checks as in New-FakePull; Opened and Changed are days before now.
    param($Fake, [string]$App = '7zip', [string]$Title = '7-Zip 26.05 to 26.06', [string[]]$Checks = @('SUCCESS'), [double]$Opened = 0, [double]$Changed = $Opened, [string]$Branch = "update/$App", [bool]$IsFork = $false)

    $number = $Fake.OpenPulls.Count + 1
    $Fake.OpenPulls.Add((New-FakePull $number -Checks $Checks -Merged $false) + @{
            title = $Title; url = "https://github.com/contoso/apps/pull/$number"; headRefName = $Branch; isCrossRepository = $IsFork
            createdAt = $Fake.Now.AddDays(-$Opened).ToString('yyyy-MM-ddTHH:mm:ssZ')
            commits = @{ nodes = @(@{ commit = @{ committedDate = $Fake.Now.AddDays(-$Changed).ToString('yyyy-MM-ddTHH:mm:ssZ') } }) }
        })
}

function Get-FakeGitHubAnswer {
    # What GitHub's GraphQL API says about the repository contoso/apps. A pull request comes without its suites, because
    # they belong to its last commit.
    param($Fake, [string]$Query)

    function Hide-Suite { process { $pull = $_.Clone(); $pull.Remove('Suites'); $pull } }

    $commits = [regex]::Matches($Query, '(c\d+): object\(oid: "([0-9a-f]{40})"\)')
    if ($Query -match 'checkSuites' -and ($Query -match 'PullRequests' -or $commits.Count -gt 25)) {
        return @{ data = @{ repository = $null }; errors = @(@{ message = 'Resource limits for this query exceeded.' }) }
    }
    $repository = @{}
    if ($Query -cmatch 'pullRequests\(states: OPEN, baseRefName: "main"') {
        $repository.pullRequests = @{ nodes = @($Fake.OpenPulls | Hide-Suite) }
    }
    foreach ($commit in $commits) {
        $id = $commit.Groups[2].Value
        $repository[$commit.Groups[1].Value] = if ($Query -match 'checkSuites') {
            $suites = (@($Fake.Pulls.Values | ForEach-Object { $_ }) + $Fake.OpenPulls | Where-Object { $_.headRefOid -eq $id } | Select-Object -First 1).Suites
            # GitHub accepts a name as a filter for the suites, but then it doesn't find any.
            @{ checkSuites = @{ nodes = @(if ($Query -notmatch 'checkSuites\([^)]*checkName') { $suites }) } }
        }
        else {
            @{ associatedPullRequests = @{ nodes = @($Fake.Pulls[$id] | Where-Object { $_ } | Hide-Suite) } }
        }
    }
    @{ data = @{ repository = $repository } }
}

function Save-FakeInstaller {
    param($Fake, [string]$Uri, [string]$Path)

    if ($Fake.IsCut) { throw 'The job was cut off.' }
    $Fake.Downloads.Add($Uri)
    $bytes = $Fake.Installers[$Uri]
    if (-not $bytes -and $Uri -match '^https://vendor\.example/[^/]+/([^/]+)/(.+)\.(exe|pkg)$') {
        $bytes = if ($Matches[3] -eq 'pkg') { New-TestMacPackage -Id $Matches[2] -Version $Matches[1] } else { Get-TestInstaller -Name ([uri]::UnescapeDataString($Matches[2])) -Version $Matches[1] }
    }
    if (-not $bytes) { throw 'Response status code does not indicate success: 404 (Not Found).' }
    [System.IO.File]::WriteAllBytes($Path, $bytes)
}

function Add-FakeHomebrewVersion {
    # A commit in Homebrew's history. The newest one comes first, as on GitHub.
    param($Fake, [string]$File = 'homebrew-core/Formula/g/gh-mac.rb', [string]$Title, [string]$Date)

    $commit = @{ commit = @{ message = $Title; committer = @{ name = 'BrewTestBot'; date = $Date } } }
    $Fake.Homebrew[$File] = @($commit) + @($Fake.Homebrew[$File] | Where-Object { $_ })
}

function New-Answer {
    param([int]$Status, $Body = $null, [hashtable]$Headers = @{})
    if ($Body -is [System.Collections.IDictionary] -or $Body -is [array]) { $Body = ConvertTo-Json -InputObject $Body -Depth 20 | ConvertFrom-Json -Depth 20 }
    [pscustomobject]@{ StatusCode = $Status; Headers = $Headers; Body = $Body }
}

function New-Refusal {
    param([int]$Status, [string]$Message)
    New-Answer -Status $Status -Body @{ error = @{ code = 'BadRequest'; message = $Message } }
}

function Invoke-FakeIntune {
    param($Fake, [hashtable]$Request)

    if ($Fake.IsCut) { throw 'The job was cut off.' }
    $isBeta = $Request.Uri -match '^https://graph\.microsoft\.com/beta/'
    $call = '{0} {1}' -f $Request.Method.ToUpperInvariant(), ($Request.Uri -replace '^https://graph\.microsoft\.com/(v1\.0|beta)')
    $Fake.Requests.Add("$call$(if ($isBeta) { ' (beta)' })")
    foreach ($fault in $Fake.Faults | Where-Object { $_.Times -gt 0 -and $call -match $_.On }) {
        if ($fault.Skip) { $fault.Skip--; continue }
        $fault.Times--
        if ($fault.Cut) {
            $Fake.IsCut = $true
            throw 'The job was cut off.'
        }
        return New-Answer -Status $fault.Status -Body $fault.Body -Headers $(if ($fault.Headers) { $fault.Headers } else { @{} })
    }

    switch -Regex ($call) {
        # Sign-in
        '^GET https://github\.example/token\?api-version=2&audience=api%3A%2F%2FAzureADTokenExchange$' {
            if ($Request.Headers.Authorization -cne 'bearer github-request-token') { return New-Refusal 401 'no' }
            return New-Answer 200 @{ value = 'proof+from/github=' }
        }
        '^POST https://login\.microsoftonline\.com/22222222-2222-4222-8222-222222222222/oauth2/v2\.0/token$' {
            $form = @{}
            foreach ($pair in $Request.Body -split '&') { $name, $value = $pair -split '=', 2; $form[$name] = [uri]::UnescapeDataString($value) }
            if ($form.client_assertion -cne 'proof+from/github=' -or $form.client_id -ne $env:AZURE_CLIENT_ID -or $form.scope -ne 'https://graph.microsoft.com/.default') {
                return New-Answer 400 @{ error = 'invalid_client'; error_description = 'AADSTS700213: No matching federated identity record found.' }
            }
            $token = "graph-token-$($Fake.Tokens.Count + 1)"
            $Fake.Tokens[$token] = $Fake.Now.AddSeconds(3599)
            return New-Answer 200 @{ access_token = $token; expires_in = 3599 }
        }
        # GitHub: the open pull requests, or the pull request that each commit came from
        '^POST https://api\.github\.com/graphql$' {
            if ($Request.Headers.Authorization -cne 'Bearer github-token') { return New-Answer 401 }
            $question = $Request.Body | ConvertFrom-Json
            if ("$($question.variables.owner)/$($question.variables.name)" -ne 'contoso/apps') { return New-Answer 200 @{ data = @{ repository = $null } } }
            return New-Answer 200 (Get-FakeGitHubAnswer -Fake $Fake -Query $question.query)
        }
        # GitHub: the history of one file at Homebrew
        '^GET https://api\.github\.com/repos/Homebrew/([\w-]+)/commits\?per_page=50&path=(.+)$' {
            if ($env:GH_TOKEN -and $Request.Headers.Authorization -cne "Bearer $env:GH_TOKEN") { return New-Answer 401 }
            return New-Answer 200 @($Fake.Homebrew["$($Matches[1])/$([uri]::UnescapeDataString($Matches[2]))"] | Where-Object { $_ } | Select-Object -First 50)
        }
        # Teams
        '^POST https://teams\.example/' {
            $Fake.Cards.Add(($Request.Body | ConvertFrom-Json -Depth 20))
            return New-Answer 202
        }
        '^GET https://heartbeat\.example/' {
            $Fake.Pings++
            return New-Answer 200
        }
        # Azure storage, where packages are uploaded
        '^PUT https://store\.example/([^?]+)\?sig=SECRET-\d+&comp=(block|blocklist)(?:&blockid=(.+))?$' {
            $file = $Fake.Files[$Matches[1]]
            if ($file.Expires -lt $Fake.Now) { return New-Answer 403 }
            if ($Matches[2] -eq 'block') {
                if ($Request.Body.Length -gt 100MB) { return New-Answer 413 }
                $file.Blocks[[uri]::UnescapeDataString($Matches[3])] = $Request.Body
                $Fake.Now = $Fake.Now.AddMinutes($Fake.MinutesPerBlock)
                return New-Answer 201
            }
            $content = [System.IO.MemoryStream]::new()
            foreach ($id in ([xml]$Request.Body).BlockList.Latest) { $content.Write($file.Blocks[$id], 0, $file.Blocks[$id].Length) }
            $file.Content = $content.ToArray()
            return New-Answer 201
        }
        '^GET https://reports\.example/(.+)\?sig=SECRET-REPORT$' {
            return [pscustomobject]@{ StatusCode = 200; Headers = @{}; Body = (Get-FakeReport -Fake $Fake -Job $Fake.Jobs[$Matches[1]]) }
        }
        '^\S+ /device' {
            $token = $Request.Headers.Authorization -replace '^Bearer '
            if (-not $Fake.Tokens[$token] -or $Fake.Tokens[$token] -lt $Fake.Now) { return New-Refusal 401 'The token has expired.' }
            $body = if ($Request.Body) { [System.Text.Encoding]::UTF8.GetString($Request.Body) | ConvertFrom-Json -Depth 20 -AsHashtable -NoEnumerate }
            return Invoke-FakeGraph -Fake $Fake -Call $call -Body $body -IsBeta $isBeta
        }
    }
    throw "The fake doesn't know this call: $call"
}

function Invoke-FakeGraph {
    param($Fake, [string]$Call, $Body, [bool]$IsBeta)

    $check = {
        param($Value, $Type, $At)
        foreach ($problem in Get-SchemaProblem -Value $Value -Type $Type -At $At) { $Fake.Problems.Add($problem) }
    }
    $fields = {
        param($Allowed)
        foreach ($key in $Body.Keys | Where-Object { $Allowed.Keys -notcontains $_ }) { $Fake.Problems.Add("$Call doesn't know $key") }
        foreach ($key in $Allowed.Keys) { & $check $Body[$key] $Allowed[$key] $key }
    }
    foreach ($item in $Fake.Apps.Values | Where-Object { $_.State -eq 'processing' -and $_.ReadyAt -le $Fake.Now }) { $item.State = 'published' }
    $app = $null
    if ($Call -match '^\S+ /deviceAppManagement/mobileApps/([^/?]+)') {
        $app = $Fake.Apps[$Matches[1]]
        if (-not $app) { return New-Refusal 404 'The app does not exist.' }
    }
    # Mac packages only exist in beta. For Windows, the pipeline has no reason to use it.
    $type = if ($app) { $app.Body['@odata.type'] } elseif ($Body) { $Body['@odata.type'] } elseif ($Call -match "isof\('([^']+)'\)") { "#$($Matches[1])" }
    $onMac = $type -eq '#microsoft.graph.macOSPkgApp'
    if ($onMac -and -not $IsBeta) { return New-Refusal 400 'Resource not found for the segment macOSPkgApp.' }
    if ($IsBeta -and -not $onMac) { $Fake.Problems.Add("$Call uses beta without need") }

    switch -Regex ($Call) {
        '^GET (/deviceAppManagement/mobileApps\?\$filter=isof\(''microsoft\.graph\.(?:win32LobApp|macOSPkgApp)''\))(?:&\$skiptoken=(\d+))?$' {
            # Two at a time, to make the pipeline follow the pages.
            $list, $skip = $Matches[1], [int]$Matches[2]
            $found = @($Fake.Apps.Values | Where-Object { $_.Body['@odata.type'] -eq $type })
            $page = @{ value = @($found | Select-Object -Skip $skip -First 2 | ForEach-Object {
                        $item = @{ id = $_.Id; publishingState = $_.State }
                        foreach ($key in $_.Body.Keys) { $item[$key] = $_.Body[$key] }
                        $item
                    })
            }
            if ($found.Count -gt $skip + 2) {
                $page['@odata.nextLink'] = "https://graph.microsoft.com/$(if ($IsBeta) { 'beta' } else { 'v1.0' })$list&`$skiptoken=$($skip + 2)"
            }
            return New-Answer 200 $page
        }
        '^GET /deviceAppManagement/mobileApps/[^/]+/assignments$' {
            return New-Answer 200 @{ value = @($app.Assignments) }
        }
        '^GET /deviceAppManagement/mobileApps/[^/]+$' {
            # The first look after an upload says processing. A minute later it's published in any case.
            $state = $app.State
            if ($state -eq 'processing') { $app.State = 'published' }
            return New-Answer 200 @{ id = $app.Id; publishingState = $state }
        }
        '^POST /deviceAppManagement/mobileApps$' {
            & $check $Body 'graph.mobileApp' 'app'
            return New-Answer 201 @{ id = (Add-FakeApp -Fake $Fake -Body $Body).Id }
        }
        '^PATCH /deviceAppManagement/mobileApps/[^/]+$' {
            & $check $Body 'graph.mobileApp' 'app'
            if (-not $Body['@odata.type']) { return New-Refusal 400 'The type is missing.' }
            if ($Body.committedContentVersion) {
                $file = $Fake.Files.Values | Where-Object { $_.App -eq $app.Id -and $_.Version -eq $Body.committedContentVersion }
                if ($file.State -ne 'commitFileSuccess') { return New-Refusal 400 'This content version has no committed file.' }
                $app.Content = $file.Opened
                $app.State = 'processing'
                $app.ReadyAt = $Fake.Now.AddMinutes(1)
            }
            foreach ($key in $Body.Keys) { $app.Body[$key] = $Body[$key] }
            if ($onMac -and $Body.committedContentVersion) {
                # Intune looks for this ID and version on the Mac. If they aren't in the package, it never sees the app as installed.
                $parts = (Read-TestMacPackage -Bytes $app.Content['installer.pkg']).Parts | ForEach-Object { "$($_.Id) $($_.Version)" }
                if ($app.Body.includedApps.bundleId -notcontains $app.Body.primaryBundleId) { $Fake.Problems.Add('The first ID has to be one of the included apps') }
                foreach ($item in @(@{ bundleId = $app.Body.primaryBundleId; bundleVersion = $app.Body.primaryBundleVersion }) + $app.Body.includedApps) {
                    if ($parts -notcontains "$($item.bundleId) $($item.bundleVersion)") { $Fake.Problems.Add("$($item.bundleId) $($item.bundleVersion) isn't in the package") }
                }
            }
            return New-Answer 200 @{ id = $app.Id }
        }
        '^DELETE /deviceAppManagement/mobileApps/[^/]+$' {
            $Fake.Apps.Remove($app.Id)
            return New-Answer 204
        }
        '^POST /deviceAppManagement/mobileApps/[^/]+/assign$' {
            & $fields $script:Schema.actions.assign
            if ($app.State -ne 'published') { return New-Refusal 400 'The app is not published yet.' }
            foreach ($item in $Body.mobileAppAssignments) {
                if ($item.intent -eq 'available' -and $item.target['@odata.type'] -match 'allDevices') { return New-Refusal 400 'Available is for people, not for devices.' }
                if ($onMac -and $item.settings) { return New-Refusal 400 'These settings are for Windows.' }
            }
            $app.Assignments = @($Body.mobileAppAssignments)
            return New-Answer 200
        }
        '^POST /deviceAppManagement/mobileApps/[^/]+/(microsoft\.graph\.\w+)/contentVersions$' {
            if ("#$($Matches[1])" -cne $type) { return New-Refusal 400 'The app has another type.' }
            if ($Body.Count) { $Fake.Problems.Add('A content version has no fields.') }
            $app.Versions++
            return New-Answer 201 @{ id = "$($app.Versions)" }
        }
        '^POST .*/contentVersions/(\d+)/files$' {
            $version = $Matches[1]
            & $check $Body 'graph.mobileAppContentFile' 'file'
            $Fake.Count++
            $id = "file-$($Fake.Count)"
            $Fake.Files[$id] = [pscustomobject]@{
                Id = $id; App = $app.Id; Version = $version; Body = $Body; State = 'azureStorageUriRequestPending'; Polls = 0; Key = 1
                Expires = $Fake.Now.AddHours(1); Blocks = @{}; Content = $null; Opened = $null; Error = ''
            }
            return New-Answer 201 @{ id = $id; uploadState = 'azureStorageUriRequestPending' }
        }
        '^GET .*/files/([^/]+)$' {
            # Every step takes Intune a moment: the first look says pending.
            $file = $Fake.Files[$Matches[1]]
            if ($file.State -like '*Pending' -and $file.Polls++ -ge 1) {
                $file.State = $file.State -replace 'Pending$', $(if ($file.Error) { 'Failed' } else { 'Success' })
                $file.Polls = 0
            }
            return New-Answer 200 @{
                id = $file.Id; uploadState = $file.State; azureStorageUri = "https://store.example/$($file.Id)?sig=SECRET-$($file.Key)"
                azureStorageUriExpirationDateTime = $file.Expires.ToString('yyyy-MM-ddTHH:mm:ssZ')
            }
        }
        '^POST .*/files/([^/]+)/renewUpload$' {
            $file = $Fake.Files[$Matches[1]]
            $file.State = 'azureStorageUriRenewalPending'
            $file.Expires = $Fake.Now.AddHours(1)
            $file.Key++
            return New-Answer 204
        }
        '^POST .*/files/([^/]+)/commit$' {
            $file = $Fake.Files[$Matches[1]]
            & $fields $script:Schema.actions.commit
            $file.State = 'commitFilePending'
            try {
                $file.Opened = Open-TestPackage -Bytes $file.Content -Key $Body.fileEncryptionInfo -ForMac:$onMac
                if ($file.Body.size -ne $file.Opened['(size)'] -or $file.Body.sizeEncrypted -ne $file.Content.Length) { throw 'The announced sizes are wrong.' }
            }
            catch {
                $file.Error = $_.Exception.Message
                $Fake.Problems.Add("Upload refused: $($file.Error)")
            }
            return New-Answer 200
        }
        '^POST /deviceManagement/reports/exportJobs$' {
            & $check $Body 'graph.deviceManagementExportJob' 'report'
            if ($Body.reportName -ne 'DeviceInstallStatusByApp' -or $Body.filter -notmatch "^\(ApplicationId eq '([^']+)'\)$") { return New-Refusal 400 'The filter is wrong.' }
            $application = $Matches[1]
            $columns = 'AppInstallState', 'AppInstallStateDetails', 'ApplicationId', 'AppVersion', 'AssignmentFilterIdsExist', 'DeviceId', 'DeviceName', 'ErrorCode',
            'HexErrorCode', 'InstallState', 'InstallStateDetail', 'LastModifiedDateTime', 'Platform', 'UserId', 'UserName', 'UserPrincipalName'
            if ($Body.select | Where-Object { $columns -cnotcontains $_ }) { return New-Refusal 400 'The report has no such column.' }
            $Fake.Count++
            $id = "DeviceInstallStatusByApp_$($Fake.Count)"
            $Fake.Jobs[$id] = [pscustomobject]@{ App = $application; Select = $Body.select; Polls = 0 }
            return New-Answer 201 @{ id = $id; status = 'notStarted'; url = $null }
        }
        "^GET /deviceManagement/reports/exportJobs\('([^']+)'\)$" {
            $isDone = $Fake.Jobs[$Matches[1]].Polls++ -ge 1
            return New-Answer 200 @{
                id = $Matches[1]; status = if ($isDone) { 'completed' } else { 'inProgress' }
                url = if ($isDone) { "https://reports.example/$($Matches[1])?sig=SECRET-REPORT" } else { $null }
            }
        }
    }
    throw "The fake Graph doesn't know this call: $Call"
}

function Get-FakeReport {
    # The report as Intune hands it out: a zip with one CSV file.
    param($Fake, $Job)

    $rows = foreach ($row in $Fake.Results[$Fake.Apps[$Job.App].Body.displayName]) {
        $line = [ordered]@{}
        foreach ($column in $Job.Select) { $line[$column] = if ($column -eq 'AppInstallState') { "S$($row.InstallState)" } else { $row[$column] } }
        [pscustomobject]$line
    }
    $text = if ($rows) { ($rows | ConvertTo-Csv) -join "`r`n" } else { ($Job.Select | ForEach-Object { "`"$_`"" }) -join ',' }
    $stream = [System.IO.MemoryStream]::new()
    $zip = [System.IO.Compression.ZipArchive]::new($stream, 'Create', $true)
    $writer = [System.IO.StreamWriter]::new($zip.CreateEntry('report.csv').Open(), [System.Text.UTF8Encoding]::new($true))
    $writer.Write($text)
    $writer.Dispose()
    $zip.Dispose()
    , $stream.ToArray()
}

function Add-FakeApp {
    # An app that exists in Intune. Without the pipeline's note, it is someone else's.
    param($Fake, [System.Collections.IDictionary]$Body, [string]$State = 'notPublished', [object[]]$Assignment = @())

    $Fake.Count++
    $id = '00000000-0000-4000-8000-{0:000000000000}' -f $Fake.Count
    $Fake.Apps[$id] = [pscustomobject]@{ Id = $id; Body = $Body; State = $State; Assignments = $Assignment; Versions = 0; Content = $null; ReadyAt = $null }
    $Fake.Apps[$id]
}

function Set-FakeResult {
    # What the laptops report for one entry, by its display name.
    param($Fake, [string]$Name, [int]$Installed = 0, [int]$Failed = 0, [int]$Busy = 0, [int]$Pending = 0, [int]$NotApplicable = 0, [long]$ErrorCode = -2147023293, [long]$BusyCode = -2147023278)

    $number = 0
    $Fake.Results[$Name] = @(
        foreach ($group in @($Installed, 1, 0), @($Failed, 2, $ErrorCode), @($Busy, 2, $BusyCode), @($Pending, 5, 0), @($NotApplicable, -1, 0)) {
            for ($i = 0; $i -lt $group[0]; $i++) {
                # Intune lists a laptop once for the system, and once more for a person who uses it.
                $number++
                @{ DeviceId = "laptop-$number"; InstallState = $group[1]; ErrorCode = $group[2]; UserId = '00000000-0000-0000-0000-000000000000' }
                if ($number % 2) { @{ DeviceId = "laptop-$number"; InstallState = $group[1]; ErrorCode = $group[2]; UserId = "person-$number" } }
            }
        }
    )
}

#endregion

#region What tests look at

function Get-FakeState {
    # One line per app in Intune: its name, the version that's really in its package, and who gets it.
    param($Fake)

    foreach ($app in $Fake.Apps.Values | Sort-Object -Property { $_.Body.displayName }, Id) {
        $content = if (-not $app.Content) { 'nothing' }
        elseif ($app.Content['installer.pkg']) { (Read-TestMacPackage -Bytes $app.Content['installer.pkg']).Parts | Select-Object -First 1 | ForEach-Object { "$($_.Id) $($_.Version)" } }
        else { [System.Text.Encoding]::UTF8.GetString($app.Content['installer.exe']) }
        $who = foreach ($assignment in $app.Assignments) {
            $target = switch ($assignment.target['@odata.type']) {
                '#microsoft.graph.allDevicesAssignmentTarget' { 'all devices' }
                '#microsoft.graph.allLicensedUsersAssignmentTarget' { 'all users' }
                default { if ($assignment.target.groupId -eq $script:PilotGroup) { 'pilot' } else { $assignment.target.groupId } }
            }
            "$($assignment.intent) for $target"
        }
        '{0} | {1} | {2}' -f $app.Body.displayName, $content, $(if ($who) { $who -join ' + ' } else { 'nobody' })
    }
}

function Get-FakeWrite {
    # Every call that changes something in Intune.
    param($Fake)
    @($Fake.Requests | Where-Object { $_ -match '^(POST|PUT|PATCH|DELETE) ' -and $_ -notmatch 'login\.microsoftonline\.com|/exportJobs$|teams\.example|api\.github\.com' })
}

function Invoke-TestRun {
    # One run of the deploy job.
    param($Fake, [object[]]$App, $Config = (New-TestConfig), [switch]$DryRun, [string]$ManualApp = '', [string]$ManualAction = '')

    $Fake.Requests.Clear()
    $Fake.Downloads.Clear()
    $folder = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath "fake-intune-$([guid]::NewGuid().ToString('N'))"
    try {
        Invoke-Deployment -App $App -Config $Config -WorkFolder $folder -DryRun:$DryRun -ManualApp $ManualApp -ManualAction $ManualAction
    }
    finally {
        $Fake.IsCut = $false
        Remove-Item -Path $folder -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Format-TestStep {
    # The steps of a run as short texts, such as "Promote 7-Zip 26.06".
    param($Report)
    foreach ($step in $Report.Steps) { "$($step.Action) $($step.Title)" }
}

#endregion

Export-ModuleMember -Function *
