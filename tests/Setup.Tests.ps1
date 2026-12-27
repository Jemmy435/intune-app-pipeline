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
        $upgrade = 'gh: Upgrade to GitHub Pro or make this repository public to enable this feature. (HTTP 403)'
        $answer = switch -Regex ("$method $path") {
            '^GET $' { $hub.Repo }
            '^PATCH $' { foreach ($field in $data.PSObject.Properties) { $hub.Repo[$field.Name] = $field.Value } }
            '^GET /commits/main$' { @{ sha = $hub.Main } }
            '^GET /collaborators' { , @(@($hub.Writers | ForEach-Object { @{ login = $_; permissions = @{ pull = $true; push = $true; admin = $_ -eq 'jemmy' } } }) + @{ login = 'reader'; permissions = @{ pull = $true; push = $false; admin = $false } }) }
            '^\w+ /rulesets' { if ($hub.Refusal) { $global:LASTEXITCODE = 1; $hub.Refusal; break } elseif ($hub.IsFree -or ($hub.IsLate -and $method -eq 'POST')) { $global:LASTEXITCODE = 1; $upgrade; break } }
            '^GET /actions/oidc/customization/sub$' { @{ use_default = $true; sub_claim_prefix = $hub.Prefix } }
            '^GET /rulesets$' { , @($hub.Rules | ForEach-Object { $_ | Select-Object -Property id, name, target, enforcement }) } # without the rules themselves
            '^GET /rulesets/(\d+)$' { $id = $Matches[1]; $hub.Rules | Where-Object id -eq $id }
            '^GET /actions/permissions/workflow$' { $hub.Workflow }
            '^GET /actions/variables' { @{ variables = @($hub.Variables.Keys | ForEach-Object { @{ name = $_; value = $hub.Variables[$_] } }) } }
            '^GET /actions/secrets' { @{ secrets = @() } }
            '^POST /rulesets$' { $data | Add-Member -NotePropertyName id -NotePropertyValue ($hub.Rules.Count + 1); $hub.Rules += $data }
            '^PUT /rulesets/(\d+)$' { $rule = $hub.Rules | Where-Object id -eq $Matches[1]; foreach ($field in $data.PSObject.Properties) { $rule | Add-Member -NotePropertyName $field.Name -NotePropertyValue $field.Value -Force } }
            '^PUT /actions/permissions/workflow$' {
                if ($hub.IsForbidden) { $global:LASTEXITCODE = 1; 'gh: Pull request approvals are disabled for this organization (HTTP 409)' } else { $hub.Workflow = $data }
            }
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
                Repo        = @{ id = 456; name = 'apps'; full_name = 'contoso/apps'; owner = @{ login = 'contoso'; id = 123 }; default_branch = 'main'; visibility = 'private'; permissions = @{ admin = $true }; allow_squash_merge = $true; allow_merge_commit = $true; allow_rebase_merge = $true }
                Prefix      = 'repo:contoso@123/apps@456'
                Main        = 'a' * 40; IsFree = $false; IsLate = $false; IsForbidden = $false; Refusal = ''; Writers = @('jemmy')
                Rules       = @(); Variables = @{}
                Workflow    = @{ default_workflow_permissions = 'read'; can_approve_pull_request_reviews = $false }
            }
        }
    }

    It 'only shows the plan without -Apply' {
        $output = & $script -Repository 'contoso/apps' | Out-String
        $output | Should -Match 'Tenant      Contoso \(contoso\.example\)'
        @([regex]::Matches($output, '(?m)^  would ')).Count | Should -Be 13
        $output | Should -Match 'Nothing was changed'
        $global:Setup.Writes | Should -HaveCount 0
    }

    It 'sets up both sides, and has nothing left to do the second time' {
        $null = & $script -Repository 'contoso/apps' -Apply
        $entra = $global:Setup.Entra
        $hub = $global:Setup.GitHub
        $entra.Trusts[0].subject | Should -Be 'repo:contoso@123/apps@456:ref:refs/heads/main'
        $entra.Trusts[0].audiences | Should -Be 'api://AzureADTokenExchange'
        $entra.Grants[0].appRoleId | Should -Be 'role-1'
        $entra.Grants[0].principalId | Should -Be $entra.Principals[0].id
        $entra.Apps[0].PSObject.Properties.Name -match 'password|key' | Should -BeNullOrEmpty
        $hub.Repo.allow_squash_merge | Should -BeTrue
        $hub.Repo.allow_merge_commit, $hub.Repo.allow_rebase_merge | Should -Be $false, $false
        $hub.Rules | Should -HaveCount 1
        $hub.Rules[0].conditions.ref_name.include | Should -Be '~DEFAULT_BRANCH'
        $hub.Rules[0].rules.type | Should -Be 'deletion', 'non_fast_forward', 'pull_request', 'required_status_checks'
        $hub.Rules[0].rules[3].parameters.required_status_checks.context | Should -Be 'All checks'
        $hub.Variables.AZURE_CLIENT_ID | Should -Be 'client-1'
        $hub.Variables.PILOT_GROUP_ID | Should -Be $entra.Groups[0].id
        $hub.Variables.EVERYONE_GROUP_ID | Should -Be 'allDevices'
        $hub.Variables.APPROVED_COMMIT | Should -Be ('a' * 40)
        $hub.Workflow.can_approve_pull_request_reviews | Should -BeTrue

        # main moves on, but only a person may approve that.
        $hub.Main = 'b' * 40
        $global:Setup.Writes.Clear()
        $output = & $script -Repository 'contoso/apps' -Apply | Out-String
        $global:Setup.Writes | Should -HaveCount 0
        @([regex]::Matches($output, '(?m)^  ok ')).Count | Should -Be 13
        $output | Should -Match 'gh variable set LIVE'
        $hub.Variables.LIVE = 'true'
        & $script -Repository 'contoso/apps' -Apply | Out-String | Should -Not -Match 'gh variable set LIVE'
    }

    It 'does without the rule on GitHub Free, and says who can write' {
        $hub = $global:Setup.GitHub
        $hub.IsFree = $true
        $output = & $script -Repository 'contoso/apps' | Out-String
        $output | Should -Match 'contoso/apps \(private, GitHub Free\)'
        @([regex]::Matches($output, '(?m)^  would ')).Count | Should -Be 12
        $global:Setup.Writes | Should -HaveCount 0

        $output = & $script -Repository 'contoso/apps' -Apply | Out-String
        $output | Should -Match 'Only jemmy can write to this repository'
        $global:Setup.Entra.Trusts[0].subject | Should -Be 'repo:contoso@123/apps@456:ref:refs/heads/main'
        $global:Setup.Writes -match 'rulesets' | Should -BeNullOrEmpty
        $hub.Variables.APPROVED_COMMIT | Should -Be ('a' * 40)

        $global:Setup.Writes.Clear()
        $hub.Writers = @('jemmy', 'someone')
        & $script -Repository 'contoso/apps' -Apply | Out-String | Should -Match '2 people can change main directly: jemmy, someone\.'
        $global:Setup.Writes | Should -HaveCount 0
    }

    It 'goes on when GitHub only says at the end that the rule needs a paid plan' {
        $global:Setup.GitHub.IsLate = $true
        $output = & $script -Repository 'contoso/apps' -Apply | Out-String
        $output | Should -Match '(?m)^  open    Rule for main: .+\r?\n          GitHub Free can''t protect main'
        $global:Setup.GitHub.Variables.APPROVED_COMMIT | Should -Be ('a' * 40)
    }

    It 'adds the rule after an upgrade, and leaves the rest alone' {
        $hub = $global:Setup.GitHub
        $hub.IsFree = $true
        $null = & $script -Repository 'contoso/apps' -Apply
        $hub.IsFree = $false
        $global:Setup.Writes.Clear()
        $null = & $script -Repository 'contoso/apps' -Apply
        $global:Setup.Writes | Should -Be 'POST /rulesets'
        $hub.Rules[0].name | Should -Be 'Only tested pull requests'
    }

    It 'asks for a second person as soon as there is one, and does not take that away by itself' {
        $hub = $global:Setup.GitHub
        $null = & $script -Repository 'contoso/apps' -Apply
        # Added by the company
        $hub.Rules[0].rules += [pscustomobject]@{ type = 'required_signatures' }
        ($hub.Rules[0].rules | Where-Object type -eq 'pull_request').parameters.require_code_owner_review = $true
        $hub.Writers = @('jemmy', 'someone')

        $global:Setup.Writes.Clear()
        & $script -Repository 'contoso/apps' -RequiredReviews 1 | Out-String | Should -Match '(?m)^  would   Rule for main: .+ 1 approval\(s\)'
        $output = & $script -Repository 'contoso/apps' -RequiredReviews 1 -Apply | Out-String
        $global:Setup.Writes | Should -Be 'PUT /rulesets/1', 'POST /rulesets'
        $output | Should -Match 'jemmy can switch these rules off'
        $review = ($hub.Rules[0].rules | Where-Object type -eq 'pull_request').parameters
        $review.required_approving_review_count | Should -Be 1
        $review.require_last_push_approval | Should -BeTrue
        $review.require_code_owner_review | Should -BeTrue
        $hub.Rules[0].rules.type | Should -Be 'deletion', 'non_fast_forward', 'pull_request', 'required_status_checks', 'required_signatures'

        $global:Setup.Writes.Clear()
        & $script -Repository 'contoso/apps' -Apply | Out-String | Should -Match '(?m)^  ok      Rule for main: .+ 1 approval\(s\)'
        $global:Setup.Writes | Should -HaveCount 0
        $null = & $script -Repository 'contoso/apps' -RequiredReviews 0 -Apply
        $global:Setup.Writes | Should -Be 'PUT /rulesets/1'
    }

    It 'does not let one login play both people: only administrators change the workflows' {
        $null = & $script -Repository 'contoso/apps' -RequiredReviews 1 -Apply
        $rule = $global:Setup.GitHub.Rules | Where-Object target -eq 'push'
        $rule.rules.type | Should -Be 'file_path_restriction'
        $rule.rules.parameters.restricted_file_paths | Should -Contain '.github/workflows/**/*'
        $rule.bypass_actors | Should -HaveCount 1
        $rule.bypass_actors.actor_type, $rule.bypass_actors.actor_id | Should -Be 'RepositoryRole', 5

        $global:Setup.GitHub.Repo.visibility = 'public'
        $global:Setup.GitHub.Rules = @()
        & $script -Repository 'contoso/apps' -RequiredReviews 1 -Apply | Out-String | Should -Match 'Make the repository private'
        $global:Setup.GitHub.Rules.target | Should -Be 'branch'
    }

    It 'switches a rule on again when somebody switched it off' {
        $null = & $script -Repository 'contoso/apps' -RequiredReviews 1 -Apply
        foreach ($rule in $global:Setup.GitHub.Rules) { $rule.enforcement = 'disabled' }
        $global:Setup.Writes.Clear()
        $null = & $script -Repository 'contoso/apps' -Apply
        $global:Setup.Writes | Should -Be 'PUT /rulesets/1', 'PUT /rulesets/2'
        $global:Setup.GitHub.Rules.enforcement | Should -Be 'active', 'active'
    }

    It 'goes on and says who can help when the organization forbids pull requests by GitHub Actions' {
        $global:Setup.GitHub.IsForbidden = $true
        $output = & $script -Repository 'contoso/apps' -Apply | Out-String
        $output | Should -Match '(?m)^  open    The daily job may open pull requests\r?\n          contoso doesn''t allow this yet\. An owner of the organization can: '
        $global:Setup.GitHub.Variables.AZURE_CLIENT_ID | Should -Be 'client-1'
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
        $global:Setup.Entra.Trusts[0].subject | Should -Be 'repo:contoso@123/other@456:ref:refs/heads/main'
    }

    It 'can use a group that is already there' {
        $null = & $script -Repository 'contoso/apps' -PilotGroupId '77777777-7777-4777-8777-777777777777' -Apply
        $global:Setup.Entra.Groups | Should -HaveCount 0
        $global:Setup.GitHub.Variables.PILOT_GROUP_ID | Should -Be '77777777-7777-4777-8777-777777777777'
    }

    It 'can start with one group for everything, and only changes who everyone is when that is over' {
        $test = '77777777-7777-4777-8777-777777777777'
        $null = & $script -Repository 'contoso/apps' -PilotGroupId $test -Everyone $test -Apply
        $global:Setup.GitHub.Variables.PILOT_GROUP_ID | Should -Be $test
        $global:Setup.GitHub.Variables.EVERYONE_GROUP_ID | Should -Be $test

        $global:Setup.Writes.Clear()
        $null = & $script -Repository 'contoso/apps' -PilotGroupId $test -Apply
        $global:Setup.Writes | Should -Be 'PATCH /actions/variables/EVERYONE_GROUP_ID'
        $global:Setup.GitHub.Variables.EVERYONE_GROUP_ID | Should -Be 'allDevices'
    }

    It 'stops when something is not clear: <What>' -TestCases @(
        @{ What = 'two apps with the same name'; Change = { $global:Setup.Entra.Apps = @([pscustomobject]@{ displayName = 'intune-app-pipeline' }, [pscustomobject]@{ displayName = 'intune-app-pipeline' }) }; Message = 'Entra has 2 applications*' }
        @{ What = 'no administrator'; Change = { $global:Setup.GitHub.Repo.permissions.admin = $false }; Message = 'You aren''t an administrator*' }
        @{ What = 'another default branch'; Change = { $global:Setup.GitHub.Repo.default_branch = 'master' }; Message = '*The workflows expect main.' }
        @{ What = 'reviews on GitHub Free'; Change = { $global:Setup.GitHub.IsFree = $true }; Options = @{ RequiredReviews = 1 }; Message = 'GitHub Free can''t demand reviews*' }
        @{ What = 'GitHub says no for another reason'; Change = { $global:Setup.GitHub.Refusal = 'gh: Resource not accessible by personal access token (HTTP 403)' }; Message = 'GitHub refused GET /rulesets: gh: Resource not accessible*' }
    ) {
        param($Change, $Message, $Options = @{})
        & $Change
        { & $script -Repository 'contoso/apps' -Apply @Options } | Should -Throw -ExpectedMessage $Message
        $global:Setup.Writes | Should -HaveCount 0
    }
}
