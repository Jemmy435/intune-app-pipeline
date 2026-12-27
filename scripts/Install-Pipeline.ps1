#Requires -Version 7.4

<#
.SYNOPSIS
Sets up both sides of the pipeline, Entra ID and GitHub. Without -Apply it only shows what it would do.

.DESCRIPTION
Safe to run again: it only creates or changes what doesn't fit yet.

Entra ID: an app registration without any secret, which trusts only the main branch of this repository; its permission to
manage apps in Intune; and a group for the pilot laptops.
GitHub: a rule that main only changes through a tested pull request; permission for the daily job to open pull requests; and
the variables that the deploy job reads.

GitHub Free has no rules for private repositories. The script notices that and says who can write to main instead. The deploy
job refuses what didn't come through a tested pull request, with or without the rule. After an upgrade, run the script again
to add it.

Sign in first with "az login --allow-no-subscriptions" (Global Administrator, or Privileged Role Administrator together with
Application Administrator and Groups Administrator) and "gh auth login" (administrator of the repository).

.PARAMETER Repository
The repository on GitHub, as owner/name.

.PARAMETER PilotGroupId
The ID of an existing Entra group for the pilot. Without it, the group "Intune apps - pilot" is created.

.PARAMETER Everyone
Who gets an update after the pilot: the ID of an Entra group, allDevices or allUsers.

.PARAMETER RequiredReviews
How many people have to approve a pull request. Nobody can approve what they changed themselves, so with 1 it takes two people
to change anything, and one to accept an update that the daily job found. Use it as soon as there are two of you. Then only
administrators can change the workflows. Leave it out in later runs, and the number stays as it is. Needs GitHub Team.

.PARAMETER Apply
Make the changes.

.EXAMPLE
./scripts/Install-Pipeline.ps1 -Repository contoso/intune-app-pipeline
Shows the plan.

.EXAMPLE
./scripts/Install-Pipeline.ps1 -Repository contoso/intune-app-pipeline -Apply
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidatePattern('^[\w.-]+/[\w.-]+$')]
    [string]$Repository,

    [guid]$PilotGroupId = [guid]::Empty,

    [ValidatePattern('^(allDevices|allUsers|[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12})$')]
    [string]$Everyone = 'allDevices',

    [ValidateRange(0, 6)]
    [int]$RequiredReviews = 0,

    [switch]$Apply
)

$ErrorActionPreference = 'Stop'
$appName = 'intune-app-pipeline'
$groupName = 'Intune apps - pilot'
$permission = 'DeviceManagementApps.ReadWrite.All'
$ruleName = 'Only tested pull requests'
$guardName = 'Only administrators change the workflows'
$noRule = 'GitHub Free can''t protect main in a private repository. The deploy job checks each change itself.'

function Write-Step {
    # One line per setting, and the change itself when it's needed and -Apply is given. If the change returns a text, it's
    # the reason why it couldn't be made.
    param([string]$What, [bool]$IsDone, [scriptblock]$Do)

    if ($IsDone) {
        Write-Output "  ok      $What"
    }
    elseif (-not $Apply) {
        Write-Output "  would   $What"
    }
    else {
        $reason = & $Do
        Write-Output "  $(if ($reason) { 'open' } else { 'done' })    $What"
        if ($reason) {
            Write-Output "          $reason"
        }
    }
}

function Invoke-Entra {
    param([string]$Method, [string]$Path, [object]$Body)

    $request = @{ Method = $Method; Uri = "https://graph.microsoft.com/v1.0$Path"; Headers = @{ Authorization = "Bearer $token" } }
    if ($Body) {
        $request.Body = [System.Text.Encoding]::UTF8.GetBytes(($Body | ConvertTo-Json -Depth 10))
        $request.ContentType = 'application/json'
    }
    for ($attempt = 1; ; $attempt++) {
        try {
            return Invoke-RestMethod @request
        }
        catch {
            # A new app isn't known everywhere in Entra at once, so the steps right after it may need a second try.
            $status = [int]$_.Exception.Response.StatusCode
            if ($Method -eq 'Get' -or $status -notin 400, 404 -or $attempt -ge 6) {
                throw "Entra refused $Method $($Path -replace '\?.*'): $($_.Exception.Message) $($_.ErrorDetails.Message)"
            }
            Start-Sleep -Seconds 10
        }
    }
}

function Find-Entra {
    # The object with this name. More than one is a reason to stop, because the wrong one could be changed.
    param([string]$Type, [string]$Name)

    $found = @((Invoke-Entra -Method Get -Path "/$($Type)?`$filter=displayName eq '$($Name.Replace("'", "''"))'").value)
    if ($found.Count -gt 1) {
        throw "Entra has $($found.Count) $Type with the name '$Name'. Remove or rename the others first."
    }
    $found | Select-Object -First 1
}

function Invoke-GitHub {
    # Returns $null when something doesn't exist yet.
    param([string]$Method, [string]$Path, [object]$Body)

    $arguments = @('api', "repos/$Repository$Path", '--method', $Method)
    $output = if ($Body) { $Body | ConvertTo-Json -Depth 10 | gh @arguments --input - 2>&1 } else { gh @arguments 2>&1 }
    $text = ($output | ForEach-Object { "$_" }) -join "`n"
    if ($LASTEXITCODE) {
        if ($Method -eq 'GET' -and $text -match 'HTTP 404') {
            return $null
        }
        throw "GitHub refused $Method $(if ($Path) { $Path } else { $Repository }): $text"
    }
    if ($text.Trim()) {
        $text | ConvertFrom-Json
    }
}

function Test-NeedsUpgrade {
    # GitHub Free refuses everything about rules in a private repository, even the question which ones there are.
    param([object]$Problem)

    "$Problem" -match 'HTTP 403' -and "$Problem" -match 'Upgrade to GitHub'
}

function Get-Rule {
    # A rule with everything in it. The list only has the names.
    param([string]$Name)

    $found = $rules | Where-Object name -eq $Name | Select-Object -First 1
    if ($found) {
        Invoke-GitHub -Method GET -Path "/rulesets/$($found.id)"
    }
}

function Write-Rule {
    # Adds a rule, or corrects the one that is there. What the company added to it stays.
    param([object]$Current, [System.Collections.IDictionary]$Body)

    if ($Current) {
        $Body.rules += @($Current.rules | Where-Object { $_.type -notin $Body.rules.type })
        $null = Invoke-GitHub -Method PUT -Path "/rulesets/$($Current.id)" -Body $Body
    }
    else {
        $null = Invoke-GitHub -Method POST -Path '/rulesets' -Body $Body
    }
}

foreach ($tool in 'az', 'gh') {
    if (-not (Get-Command -Name $tool -ErrorAction SilentlyContinue)) {
        throw "Install $tool first ($(if ($tool -eq 'az') { 'Azure CLI' } else { 'GitHub CLI' }))."
    }
}
$token = az account get-access-token --resource 'https://graph.microsoft.com' --query accessToken --output tsv
if ($LASTEXITCODE -or -not $token) {
    throw 'Sign in first: az login --allow-no-subscriptions'
}
$tenant = (Invoke-Entra -Method Get -Path '/organization').value[0]
$repo = Invoke-GitHub -Method GET -Path ''
if (-not $repo) {
    throw "GitHub doesn't show $Repository. Check the name, or sign in with: gh auth login"
}
if (-not $repo.permissions.admin) {
    throw "You aren't an administrator of $Repository."
}
if ($repo.default_branch -ne 'main') {
    throw "The default branch of $Repository is $($repo.default_branch). The workflows expect main."
}

$isFree = $false
try {
    $rules = Invoke-GitHub -Method GET -Path '/rulesets'
}
catch {
    if (-not (Test-NeedsUpgrade $_)) {
        throw
    }
    $isFree = $true
}
if ($isFree -and $RequiredReviews) {
    throw 'GitHub Free can''t demand reviews in a private repository. Leave out -RequiredReviews, or use a paid plan such as GitHub Team.'
}

# GitHub says itself how it signs this repository in. Newer repositories have their number in it, not only their name.
$prefix = (Invoke-GitHub -Method GET -Path '/actions/oidc/customization/sub').sub_claim_prefix
if (-not $prefix) {
    $prefix = "repo:$($repo.owner.login)@$($repo.owner.id)/$($repo.name)@$($repo.id)"
}
$subject = "$($prefix):ref:refs/heads/main"

Write-Output "Tenant      $($tenant.displayName) ($(($tenant.verifiedDomains | Where-Object isDefault).name))"
Write-Output "Repository  $($repo.full_name) ($($repo.visibility)$(if ($isFree) { ', GitHub Free' }))"
Write-Output ''
Write-Output 'Entra ID'

# 1. The identity
$graph = (Invoke-Entra -Method Get -Path "/servicePrincipals?`$filter=appId eq '00000003-0000-0000-c000-000000000000'").value[0]
$role = $graph.appRoles | Where-Object value -eq $permission
$app = Find-Entra -Type 'applications' -Name $appName
Write-Step -What "App registration $appName, without a secret" -IsDone ([bool]$app) -Do {
    $script:app = Invoke-Entra -Method Post -Path '/applications' -Body ([ordered]@{
            displayName            = $appName
            description            = "Keeps apps in Intune up to date. Used by github.com/$Repository, which signs in with OIDC. Needs no secret or certificate."
            signInAudience         = 'AzureADMyOrg'
            requiredResourceAccess = @(@{ resourceAppId = $graph.appId; resourceAccess = @(@{ id = $role.id; type = 'Role' }) })
        })
}
$principal = if ($app) { (Invoke-Entra -Method Get -Path "/servicePrincipals?`$filter=appId eq '$($app.appId)'").value | Select-Object -First 1 }
Write-Step -What 'Its enterprise application' -IsDone ([bool]$principal) -Do {
    $script:principal = Invoke-Entra -Method Post -Path '/servicePrincipals' -Body @{ appId = $app.appId; tags = @('WindowsAzureActiveDirectoryIntegratedApp') }
}

# 2. Who may use it: only jobs on main
$trust = if ($app) { (Invoke-Entra -Method Get -Path "/applications/$($app.id)/federatedIdentityCredentials").value | Where-Object name -eq 'github-main' }
$isTrusted = $trust -and $trust.subject -ceq $subject -and $trust.issuer -eq 'https://token.actions.githubusercontent.com'
Write-Step -What "Trust for $subject" -IsDone ([bool]$isTrusted) -Do {
    $path = "/applications/$($app.id)/federatedIdentityCredentials"
    $body = [ordered]@{
        name = 'github-main'; issuer = 'https://token.actions.githubusercontent.com'; subject = $subject
        audiences = @('api://AzureADTokenExchange'); description = 'The deploy workflow on the main branch'
    }
    if ($trust) {
        $body.Remove('name')
        $null = Invoke-Entra -Method Patch -Path "$path/$($trust.id)" -Body $body
    }
    else {
        $null = Invoke-Entra -Method Post -Path $path -Body $body
    }
}

# 3. What it may do
$grant = if ($principal) { (Invoke-Entra -Method Get -Path "/servicePrincipals/$($principal.id)/appRoleAssignments").value | Where-Object appRoleId -eq $role.id }
Write-Step -What "Permission $permission (all apps in Intune, nothing else)" -IsDone ([bool]$grant) -Do {
    $null = Invoke-Entra -Method Post -Path "/servicePrincipals/$($graph.id)/appRoleAssignedTo" -Body @{ principalId = $principal.id; resourceId = $graph.id; appRoleId = $role.id }
}

# 4. The pilot
if ($PilotGroupId -ne [guid]::Empty) {
    $group = Invoke-Entra -Method Get -Path "/groups/$PilotGroupId"
}
else {
    $group = Find-Entra -Type 'groups' -Name $groupName
}
Write-Step -What "Pilot group $(if ($group) { $group.displayName } else { $groupName })" -IsDone ([bool]$group) -Do {
    $script:group = Invoke-Entra -Method Post -Path '/groups' -Body ([ordered]@{
            displayName = $groupName; description = 'Gets app updates first (intune-app-pipeline). Holds laptops or people.'
            mailEnabled = $false; mailNickname = 'intune-apps-pilot'; securityEnabled = $true
        })
}

Write-Output ''
Write-Output 'GitHub'

# 5. One commit on main for each pull request, so there is one thing to look up and one to take back
Write-Step -What 'Merging a pull request makes one commit (squash)' -IsDone ($repo.allow_squash_merge -and -not $repo.allow_merge_commit -and -not $repo.allow_rebase_merge) -Do {
    $null = Invoke-GitHub -Method PATCH -Path '' -Body @{ allow_squash_merge = $true; allow_merge_commit = $false; allow_rebase_merge = $false }
}

# 6. main only changes through a tested pull request
if ($isFree) {
    # GitHub can't keep the rule here, so it matters who may write.
    Write-Output "  note    $noRule"
    $writers = @((Invoke-GitHub -Method GET -Path '/collaborators?per_page=100' | Where-Object { $_.permissions.push }).login)
    if ($writers.Count -gt 1) {
        Write-Output "  note    $($writers.Count) people can change main directly: $($writers -join ', '). Each of them can put software on every laptop."
    }
    else {
        Write-Output "  ok      Only $writers can write to this repository"
    }
}
else {
    $rule = Get-Rule -Name $ruleName
    $review = ($rule.rules | Where-Object type -eq 'pull_request').parameters
    # Without -RequiredReviews the number stays as it is, so a later run doesn't quietly take the second person away.
    $approvals = if ($review -and -not $PSBoundParameters.ContainsKey('RequiredReviews')) { $review.required_approving_review_count } else { $RequiredReviews }
    $isRight = $review -and $rule.enforcement -eq 'active' -and $review.required_approving_review_count -eq $approvals -and ($approvals -eq 0 -or $review.require_last_push_approval)
    Write-Step -What "Rule for main: pull request, green 'All checks', $approvals approval(s)" -IsDone ([bool]$isRight) -Do {
        $terms = [ordered]@{
            dismiss_stale_reviews_on_push = $true; require_code_owner_review = $false; required_review_thread_resolution = $false; allowed_merge_methods = @('squash')
        }
        foreach ($field in $review.PSObject.Properties) { $terms[$field.Name] = $field.Value }
        $terms.required_approving_review_count = $approvals
        # Otherwise somebody could add something to a pull request of the daily job, and approve it too.
        $terms.require_last_push_approval = $approvals -gt 0
        $body = [ordered]@{
            name        = $ruleName
            target      = 'branch'
            enforcement = 'active'
            conditions  = @{ ref_name = @{ include = @('~DEFAULT_BRANCH'); exclude = @() } }
            rules       = @(
                @{ type = 'deletion' }
                @{ type = 'non_fast_forward' }
                @{ type = 'pull_request'; parameters = $terms }
                @{ type = 'required_status_checks'; parameters = [ordered]@{
                        strict_required_status_checks_policy = $false; required_status_checks = @(@{ context = 'All checks' })
                    }
                }
            )
        }
        try {
            Write-Rule -Current $rule -Body $body
        }
        catch {
            if (-not (Test-NeedsUpgrade $_)) {
                throw
            }
            $noRule
        }
    }
    if ($approvals -gt 0) {
        # Whoever can write to a repository can add a workflow, and a workflow can open and approve pull requests. Without
        # this rule, one stolen login could play both people.
        if ($repo.visibility -eq 'public') {
            Write-Output '  note    Only a private repository can keep people from changing the workflows, and approving their own work with one. Make the repository private.'
        }
        else {
            $guard = Get-Rule -Name $guardName
            Write-Step -What 'Rule for the workflows: only administrators change them' -IsDone ($guard.enforcement -eq 'active') -Do {
                Write-Rule -Current $guard -Body ([ordered]@{
                        name          = $guardName
                        target        = 'push'
                        enforcement   = 'active'
                        bypass_actors = @(@{ actor_type = 'RepositoryRole'; actor_id = 5; bypass_mode = 'always' }) # 5 is Admin
                        rules         = @(@{ type = 'file_path_restriction'; parameters = @{ restricted_file_paths = @('.github/workflows/*', '.github/workflows/**/*') } })
                    })
            }
        }
        $admins = @((Invoke-GitHub -Method GET -Path '/collaborators?per_page=100' | Where-Object { $_.permissions.admin }).login)
        Write-Output "  note    $($admins -join ', ') can switch these rules off. Use another account, with the role Write, to approve and merge."
    }
}

# 7. The daily search for updates
$workflow = Invoke-GitHub -Method GET -Path '/actions/permissions/workflow'
Write-Step -What 'The daily job may open pull requests' -IsDone ([bool]$workflow.can_approve_pull_request_reviews) -Do {
    try {
        $null = Invoke-GitHub -Method PUT -Path '/actions/permissions/workflow' -Body @{ default_workflow_permissions = 'read'; can_approve_pull_request_reviews = $true }
    }
    catch {
        if ("$_" -notmatch 'HTTP 409') {
            throw
        }
        # New organizations don't allow it, and their setting wins.
        "$($repo.owner.login) doesn't allow this yet. An owner of the organization can: Settings > Actions > General > Workflow permissions > Allow GitHub Actions to create and approve pull requests. Then run this script again."
    }
}

# 8. The settings that the deploy job reads. None of them is a secret.
$known = @{}
foreach ($item in (Invoke-GitHub -Method GET -Path '/actions/variables?per_page=30').variables) { $known[$item.name] = $item.value }
$wanted = [ordered]@{ AZURE_TENANT_ID = $tenant.id; AZURE_CLIENT_ID = $app.appId; PILOT_GROUP_ID = $group.id; EVERYONE_GROUP_ID = $Everyone }
# What is on main now counts as approved. After that, the deploy job wants a tested pull request for every change. A later
# run leaves this commit alone, because moving it is a decision.
$wanted.APPROVED_COMMIT = if ($known['APPROVED_COMMIT']) { $known['APPROVED_COMMIT'] } else { (Invoke-GitHub -Method GET -Path '/commits/main').sha }
foreach ($name in $wanted.Keys) {
    $value = $wanted[$name]
    Write-Step -What "Variable $name = $(if ($value) { $value } else { '(known after the steps above)' })" -IsDone ($value -and $known[$name] -eq $value) -Do {
        if ($known.ContainsKey($name)) {
            $null = Invoke-GitHub -Method PATCH -Path "/actions/variables/$name" -Body @{ name = $name; value = $value }
        }
        else {
            $null = Invoke-GitHub -Method POST -Path '/actions/variables' -Body @{ name = $name; value = $value }
        }
    }
}

Write-Output ''
if (-not $Apply) {
    Write-Output 'Nothing was changed. Run it again with -Apply to do this.'
    return
}
Write-Output "Next: put laptops or people in the group '$($group.displayName)', then start the workflow 'deploy' with 'Only show the plan' on."
Write-Output 'From now on, change main through pull requests only, and merge them when the checks are green. The deploy job refuses the rest.'
if ($known['LIVE'] -ne 'true') {
    Write-Output "Until you switch it on, the automatic runs only show the plan too: gh variable set LIVE --body true --repo $Repository"
}
if ((Invoke-GitHub -Method GET -Path '/actions/secrets?per_page=100').secrets.name -notcontains 'TEAMS_WEBHOOK_URL') {
    Write-Output "For messages in Teams: gh secret set TEAMS_WEBHOOK_URL --repo $Repository"
}
