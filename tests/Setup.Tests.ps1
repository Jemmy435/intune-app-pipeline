# The setup script, against an Entra ID and a GitHub that live in memory.

BeforeAll {
    $script = (Resolve-Path -Path (Join-Path -Path $PSScriptRoot -ChildPath '../scripts/Install-Pipeline.ps1')).Path

    # Functions win over programs and cmdlets with the same name, so the script calls these.
    function global:az { $global:LASTEXITCODE = 0; 'entra-token' }
    function global:Start-Sleep { param($Seconds) $global:Setup.Slept += $Seconds }

    function global:Invoke-RestMethod {
        param($Method, $Uri, $Headers, $Body, $ContentType)
        $null = $ContentType
        if ($Headers.Authorization -ne 'Bearer entra-token') { throw 'No token' }
        $path = $Uri -replace '^https://graph\.microsoft\.com/v1\.0'
        $data = if ($Body) { [System.Text.Encoding]::UTF8.GetString($Body) | ConvertFrom-Json }
        $entra = $global:Setup.Entra
        if ($Method -ne 'Get') { $global:Setup.Writes.Add("$Method $path") }
        if ($Method -ne 'Get' -and $global:Setup.NotYet -gt 0 -and $path -ne '/applications') {
            $global:Setup.NotYet--
            throw [Microsoft.PowerShell.Commands.HttpResponseException]::new('Not found yet', [System.Net.Http.HttpResponseMessage]::new(404))
        }
        $keep = { param($List) $data | Add-Member -NotePropertyName id -NotePropertyValue "id-$($global:Setup.Writes.Count)" -Force; $entra.$List += $data; $data }
        switch -Regex ("$Method $path") {
            '^Get /organization$' { return [pscustomobject]@{ value = @([pscustomobject]@{ id = 'tenant-1'; displayName = 'Contoso'; verifiedDomains = @([pscustomobject]@{ name = 'contoso.example'; isDefault = $true }) }) } }
            "^Get /servicePrincipals\?.*appId eq '00000003-" { return [pscustomobject]@{ value = @([pscustomobject]@{ id = 'graph-sp'; appId = '00000003-0000-0000-c000-000000000000'; appRoles = @([pscustomobject]@{ id = 'role-1'; value = 'DeviceManagementApps.ReadWrite.All' }) }) } }
            "^Get /servicePrincipals\?.*appId eq '(.+)'$" { $id = $Matches[1]; return [pscustomobject]@{ value = @($entra.Principals | Where-Object appId -eq $id) } }
            "^Get /applications\?.*displayName eq '(.+)'$" { $name = $Matches[1]; return [pscustomobject]@{ value = @($entra.Apps | Where-Object displayName -eq $name) } }
            "^Get /groups\?.*displayName eq '(.+)'$" { $name = $Matches[1]; return [pscustomobject]@{ value = @($entra.Groups | Where-Object displayName -eq $name) } }
            '^Get /groups/(.+)$' { return [pscustomobject]@{ id = $Matches[1]; displayName = 'Pilot laptops' } }
            '^Get /applications/[^/]+/federated' { return [pscustomobject]@{ value = @($entra.Trusts) } }
            '^Get /servicePrincipals/[^/]+/appRoleAssignments$' { return [pscustomobject]@{ value = @($entra.Grants) } }
            '^Post /applications$' { $data | Add-Member -NotePropertyName appId -NotePropertyValue 'client-1'; return & $keep 'Apps' }
            '^Post /servicePrincipals$' { return & $keep 'Principals' }
            '^Post /applications/[^/]+/federated' { return & $keep 'Trusts' }
            '^Patch /applications/[^/]+/federated' { $entra.Trusts[0].subject = $data.subject; return }
            '^Post /servicePrincipals/graph-sp/appRoleAssignedTo$' { return & $keep 'Grants' }
            '^Post /groups$' { return & $keep 'Groups' }
        }
        throw "The fake Entra doesn't know: $Method $path"
    }

    function global:gh {
        $body = "$input"
        $data = if ($body) { $body | ConvertFrom-Json }
        $path = $args[1] -replace '^repos/contoso/apps'
        $method = $args[3]
        $hub = $global:Setup.GitHub
        $global:LASTEXITCODE = 0
        if ($method -ne 'GET') { $global:Setup.Writes.Add("$method $path") }
        $answer = switch -Regex ("$method $path") {
            '^GET $' { $hub.Repo }
            '^GET /actions/oidc/customization/sub$' { @{ use_default = $true; sub_claim_prefix = $hub.Prefix } }
            '^GET /environments/production$' { if (-not $hub.Environment) { $global:LASTEXITCODE = 1; 'gh: Not Found (HTTP 404)' } else { @{ deployment_branch_policy = $hub.Environment } } }
            '^GET /environments/production/deployment-branch-policies$' { @{ branch_policies = @($hub.Branches) } }
            '^GET /rulesets$' { , @($hub.Rules) }
            '^GET /actions/permissions/workflow$' { $hub.Workflow }
            '^GET /actions/variables' { @{ variables = @($hub.Variables.Keys | ForEach-Object { @{ name = $_; value = $hub.Variables[$_] } }) } }
            '^GET /actions/secrets' { @{ secrets = @() } }
            '^PUT /environments/production$' { $hub.Environment = $data.deployment_branch_policy }
            '^POST /environments/production/deployment-branch-policies$' { $hub.Branches += @{ id = 9; name = $data.name } }
            '^DELETE /environments/production/deployment-branch-policies/(\d+)$' { $id = $Matches[1]; $hub.Branches = @($hub.Branches | Where-Object { $_.id -ne $id }) }
            '^POST /rulesets$' { $hub.Rules += $data }
            '^PUT /actions/permissions/workflow$' { $hub.Workflow = $data }
            '^POST /actions/variables$' { $hub.Variables[$data.name] = $data.value }
            '^PATCH /actions/variables/(.+)$' { $hub.Variables[$data.name] = $data.value }
            default { throw "The fake GitHub doesn't know: $method $path" }
        }
        if ($answer -is [string]) { return $answer }
        if ($null -ne $answer) { ConvertTo-Json -InputObject $answer -Depth 10 -Compress }
    }
}

AfterAll {
    foreach ($name in 'az', 'gh', 'Invoke-RestMethod', 'Start-Sleep') { Remove-Item -Path "Function:\$name" -ErrorAction SilentlyContinue }
}

Describe 'Install-Pipeline.ps1' {
    BeforeEach {
        $global:Setup = @{
            Writes = [System.Collections.Generic.List[string]]::new(); Slept = 0; NotYet = 0
            Entra  = @{ Apps = @(); Principals = @(); Trusts = @(); Grants = @(); Groups = @() }
            GitHub = @{
                Repo        = @{ id = 456; name = 'apps'; full_name = 'contoso/apps'; owner = @{ login = 'contoso'; id = 123 }; default_branch = 'main'; visibility = 'private'; permissions = @{ admin = $true } }
                Prefix      = 'repo:contoso@123/apps@456'
                Environment = $null; Branches = @(); Rules = @(); Variables = @{}
                Workflow    = @{ default_workflow_permissions = 'read'; can_approve_pull_request_reviews = $false }
            }
        }
    }

    It 'only shows the plan without -Apply' {
        $output = & $script -Repository 'contoso/apps' | Out-String
        $output | Should -Match 'Tenant      Contoso \(contoso\.example\)'
        @([regex]::Matches($output, '(?m)^  would ')).Count | Should -Be 12
        $output | Should -Match 'Nothing was changed'
        $global:Setup.Writes | Should -HaveCount 0
    }

    It 'sets up both sides, and has nothing left to do the second time' {
        $null = & $script -Repository 'contoso/apps' -Apply
        $entra = $global:Setup.Entra
        $hub = $global:Setup.GitHub
        $entra.Trusts[0].subject | Should -Be 'repo:contoso@123/apps@456:environment:production'
        $entra.Trusts[0].audiences | Should -Be 'api://AzureADTokenExchange'
        $entra.Grants[0].appRoleId | Should -Be 'role-1'
        $entra.Grants[0].principalId | Should -Be $entra.Principals[0].id
        $entra.Apps[0].PSObject.Properties.Name -match 'password|key' | Should -BeNullOrEmpty
        $hub.Branches.name | Should -Be 'main'
        $hub.Variables.AZURE_CLIENT_ID | Should -Be 'client-1'
        $hub.Variables.PILOT_GROUP_ID | Should -Be $entra.Groups[0].id
        $hub.Variables.EVERYONE_GROUP_ID | Should -Be 'allDevices'
        $hub.Workflow.can_approve_pull_request_reviews | Should -BeTrue

        $global:Setup.Writes.Clear()
        $output = & $script -Repository 'contoso/apps' -Apply | Out-String
        $global:Setup.Writes | Should -HaveCount 0
        @([regex]::Matches($output, '(?m)^  ok ')).Count | Should -Be 12
        $output | Should -Match 'gh variable set LIVE'
        $hub.Variables.LIVE = 'true'
        & $script -Repository 'contoso/apps' -Apply | Out-String | Should -Not -Match 'gh variable set LIVE'
    }

    It 'tries again while Entra does not know the new app everywhere yet' {
        $global:Setup.NotYet = 2
        $null = & $script -Repository 'contoso/apps' -Apply
        $global:Setup.Entra.Principals | Should -HaveCount 1
        $global:Setup.Slept | Should -Be 20
    }

    It 'corrects the trust when the repository got another name' {
        $null = & $script -Repository 'contoso/apps' -Apply
        $global:Setup.GitHub.Prefix = 'repo:contoso@123/other@456'
        $global:Setup.Writes.Clear()
        $null = & $script -Repository 'contoso/apps' -Apply
        $global:Setup.Writes | Should -HaveCount 1
        $global:Setup.Entra.Trusts[0].subject | Should -Be 'repo:contoso@123/other@456:environment:production'
    }

    It 'closes an environment that other branches could use' {
        $global:Setup.GitHub.Environment = @{ protected_branches = $false; custom_branch_policies = $true }
        $global:Setup.GitHub.Branches = @(@{ id = 1; name = '*' })
        $null = & $script -Repository 'contoso/apps' -Apply
        $global:Setup.GitHub.Branches.name | Should -Be 'main'
    }

    It 'can use a group that is already there' {
        $null = & $script -Repository 'contoso/apps' -PilotGroupId '77777777-7777-4777-8777-777777777777' -Apply
        $global:Setup.Entra.Groups | Should -HaveCount 0
        $global:Setup.GitHub.Variables.PILOT_GROUP_ID | Should -Be '77777777-7777-4777-8777-777777777777'
    }

    It 'stops when something is not clear: <What>' -TestCases @(
        @{ What = 'two apps with the same name'; Change = { $global:Setup.Entra.Apps = @([pscustomobject]@{ displayName = 'intune-app-pipeline' }, [pscustomobject]@{ displayName = 'intune-app-pipeline' }) }; Message = 'Entra has 2 applications*' }
        @{ What = 'no administrator'; Change = { $global:Setup.GitHub.Repo.permissions.admin = $false }; Message = 'You aren''t an administrator*' }
        @{ What = 'another default branch'; Change = { $global:Setup.GitHub.Repo.default_branch = 'master' }; Message = '*The workflows expect main.' }
    ) {
        param($Change, $Message)
        & $Change
        { & $script -Repository 'contoso/apps' -Apply } | Should -Throw -ExpectedMessage $Message
        $global:Setup.Writes | Should -HaveCount 0
    }
}
