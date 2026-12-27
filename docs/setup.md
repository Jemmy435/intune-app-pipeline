# Set it up

The setup script does most of the work. Two things are up to you: which apps are approved, and who is in the pilot.

Setting this up for a company? Read [In a company's or client's tenant](#in-a-companys-or-clients-tenant) first.

## What you need

- **Intune Plan 1**, for example in Microsoft 365 Business Premium, and enrolled laptops: Windows 11 23H2 or newer, macOS 15 or newer.
- **Global Administrator** in Entra ID, or Privileged Role Administrator together with Application Administrator and Groups Administrator. Only for the setup.
- **A private GitHub repository** where you're an administrator. A public one would show your app list and the logs to everybody. GitHub Free is enough as long as you're the only one who can write to it. For more people you need GitHub Team ([why](decisions.md#14-github-free-is-enough-for-one-person)).
- On your computer: PowerShell 7.4 or newer, Git, the Azure CLI and the GitHub CLI.
- **One enrolled test laptop** that has all approved apps installed. For Macs, one test Mac. It gets the apps by itself.

## 1. Get your own copy

```powershell
git clone https://github.com/Jemmy435/intune-app-pipeline
cd intune-app-pipeline
git remote remove origin
```

The last line cuts the link to the public repository, so nothing from your company can end up there by accident.

Decide what you approve before you go on. After step 2, every change to `main` needs a pull request.

- Delete the files in `apps` that you don't want, and put the right person or team under `owner` in the others. The ones for Macs end in `-mac`.
- Start one app a version behind. Then a real update goes the whole way in step 6, before anything reaches Intune. `git log --oneline -- apps/7zip.json` lists the versions, and `git checkout <commit> -- apps/7zip.json` brings one back.
- Look up how each app is called on your laptops: in Intune under **Apps › Monitor › Discovered apps**. Some apps come in two editions. `7-Zip 26.05 (x64)` was installed by the exe, `7-Zip 26.05 (x64 edition)` by the msi. An app file covers only the one that `installed.name` matches. The other laptops count as *Not applicable* and keep their old version. So take the installer that most of your laptops have, and replace the other edition first.
- `config.json` holds the rules: how long the pilot takes, how many good results it needs, how many failures stop it, on which days an update may go to everyone, and your time zone.
- Both daily jobs run on weekdays at 08:00 Singapore time. Somewhere else? Change `timezone` in the two workflows that have a `schedule`, and `timeZone` in `config.json`.

```powershell
git commit -am "Our approved apps"
gh auth login
gh repo create <owner>/intune-app-pipeline --private --source . --push
```

**In an organization,** an owner has to set two things once, in the **Settings** of the organization:

- **Actions › General › Workflow permissions:** switch on *Allow GitHub Actions to create and approve pull requests*. Otherwise the daily job finds updates but can't propose them.
- **Authentication security:** require two-factor authentication, because whoever can write to this repository can put software on every laptop. Look at the list under **People** first: members without it are locked out until they switch it on, and outside collaborators without it are removed.

## 2. Run the setup script

```powershell
az login --tenant <domain> --allow-no-subscriptions

./scripts/Install-Pipeline.ps1 -Repository <owner>/intune-app-pipeline
```

This only shows the plan. Check the tenant name, then run it again with `-Apply`:

```text
Tenant      Contoso (contoso.onmicrosoft.com)
Repository  contoso/intune-app-pipeline (private)

Entra ID
  would   App registration intune-app-pipeline, without a secret
  would   Its enterprise application
  would   Trust for repo:contoso@123/intune-app-pipeline@456:ref:refs/heads/main
  would   Permission DeviceManagementApps.ReadWrite.All (all apps in Intune, nothing else)
  would   Pilot group Intune apps - pilot

GitHub
  would   Merging a pull request makes one commit (squash)
  would   Rule for main: pull request, green 'All checks', 0 approval(s)
  would   The daily job may open pull requests
  would   Variable AZURE_TENANT_ID = 11111111-…
  …
```

**GitHub Free** has no rules for private repositories. The script notices that, leaves the rule out, and says who can write to the repository instead.

Useful options:

| Option | Meaning |
|---|---|
| `-PilotGroupId <id>` | Use a group that already exists, such as your pilot users |
| `-Everyone <id>` | Only for the members of this group, instead of the whole company |
| `-RequiredReviews 1` | It takes two people to change something, and one to accept an update that the daily job found. Only administrators can change the workflows ([why](decisions.md#14-github-free-is-enough-for-one-person)). Use this as soon as there are two of you. Needs GitHub Team |

**Try it with a few people first.** Make a security group with two or three people from IT, and use it for both steps. Then nobody else sees the apps or gets an update. Put in people, not laptops, because Company Portal only knows people.

```powershell
$group = az ad group create --display-name "Intune apps - test" --mail-nickname intune-apps-test --query id --output tsv
foreach ($person in 'anna@contoso.com', 'ben@contoso.com') {
    az ad group member add --group $group --member-id (az ad user show --id $person --query id --output tsv)
}

./scripts/Install-Pipeline.ps1 -Repository <owner>/intune-app-pipeline -PilotGroupId $group -Everyone $group          # shows the plan
./scripts/Install-Pipeline.ps1 -Repository <owner>/intune-app-pipeline -PilotGroupId $group -Everyone $group -Apply   # does it
```

When everything works, run it again with `-PilotGroupId <id> -Apply` and without `-Everyone`. The next run of the deploy job then opens the apps for the whole company.

The script can run again at any time. It only changes what doesn't fit. After an upgrade from GitHub Free to Team, run it once more to add the rule for `main`.

## 3. Check Multi Admin Approval

In the Intune admin center, open **Tenant administration › Multi Admin Approval › Access policies**. Is there a policy for apps? Then add `intune-app-pipeline` to its **exclusions**. A second administrator has to approve that. Without it, Intune refuses every change that the pipeline makes, and the run says so.

The pull request is already the second pair of eyes. An approval in Intune for each of the dozen calls per update would add clicks, not safety.

## 4. Connect Teams, and something that watches the watcher

**Teams.** You get a card when an update is ready to approve, when a rollout starts or stops, and when something needs you. In the channel, open **Workflows** and pick the template **Post to a channel when a webhook request is received**. Copy its URL, and add a co-owner in Power Automate: a workflow stops when its owner's account is removed. Then store the URL. The command asks for it, so it doesn't end up in your history:

```powershell
gh secret set TEAMS_WEBHOOK_URL --repo <owner>/intune-app-pipeline
```

**Heartbeat (recommended).** GitHub tells you when a run fails, but not when runs stop altogether. Create a check on [Healthchecks.io](https://healthchecks.io) with the schedule `0 8 * * 1-5`, your time zone and six hours of grace, and store its ping URL:

```powershell
gh secret set HEARTBEAT_URL --repo <owner>/intune-app-pipeline
```

## 5. Fill the pilot group

Put in the test laptop and a few colleagues who tell you when something is wrong. The group can hold laptops or people. An update goes on to everyone once at least two laptops are up to date and none has failed, so every app should be on two of them. The test laptop with all apps is one.

**With Macs,** put in at least one. One good Mac is enough (`minInstallsMac` in `config.json`). Macs in the pilot get every approved Mac app by themselves, so nobody has to install them there from Company Portal.

## 6. The first run

1. **Is one of these apps already in Intune?** End its assignment first. The pipeline doesn't touch entries that people made, and two entries for one app can keep replacing each other's version.
2. On GitHub, open **Actions › deploy › Run workflow** and leave **Only show the plan** on. You should see two lines per app: *Pilot started* and *New in Company Portal*, or *New, will be pushed* for an app with `push`.
3. **Let one update through while nothing can reach Intune yet.** Run **find updates** with the app you left a version behind, for example `7zip`. It opens a pull request and starts the test, and about ten minutes later Teams tells you that it's ready. Look at it and merge it. The deploy job then starts by itself, accepts the change and plans the new version. No app is behind? Then merge a pull request with a new `owner` instead.
4. Run **deploy** by hand again, with the plan switched off. In Intune, under **Apps › Windows** and **Apps › macOS**, there are now two entries per app: `7-Zip` for laptops that don't have it, and `Update: 7-Zip 26.06` for the pilot.
5. Give the test laptop something to update: an older version, installed for the whole laptop. For example `winget install --id 7zip.7zip --version <older one> --scope machine` (`winget show --id 7zip.7zip --versions` lists them). Then open Company Portal there and choose **Settings › Sync**. What happened is in `C:\ProgramData\Microsoft\IntuneManagementExtension\Logs\AppPipeline.log`, next to Intune's own logs. On a Mac, Intune's logs are in `/Library/Logs/Microsoft/Intune`.
6. **Switch on the automatic runs.** Until now they only showed the plan too:

   ```powershell
   gh variable set LIVE --body true --repo <owner>/intune-app-pipeline
   ```

From now on it runs by itself: after every merge, and every weekday at 08:00 Singapore time. To stop everything for a while, set `LIVE` to `false`. Rollouts that have already started go on in Intune, but nobody new gets one.

## Everyday work

When you start **deploy** by hand, **Only show the plan** is on. Switch it off when you mean it. **find updates** has the same switch, but there it's off.

**Approve an update.** Teams tells you when one has been tested. Open the pull request, look at the test result and the release notes, and merge when *All checks* is green. On GitHub Free nothing stops you from merging too early, but the deploy job then leaves the app out until the checks are green. GitHub may show **Approve workflows to run** because a bot opened it. You can ignore that: the daily job has already started the checks.

**No time to approve?** Nothing breaks. The laptops keep the version that was approved last, and rollouts that have already started go on. Teams reminds you every weekday morning, with one card for everything that is waiting, until you merge or close the pull request. A newer version takes the place of the waiting one, so you never have more than one pull request per app. But security fixes wait too, so agree on who looks after this when you're away.

**Change something yourself.** Always with a pull request, also when you work alone. The deploy job leaves out an app that was changed on `main` directly, and stops completely when the code or the settings were. If the change was wrong, take it back with a pull request. When `main` is right again, approve it as it is, with the command from the run's summary:

```powershell
gh variable set APPROVED_COMMIT --repo <owner>/intune-app-pipeline --body <commit>
```

**Take over a newer version of the pipeline.** This gets everything from the public repository except your apps and your settings:

```powershell
git switch main
git pull
git switch --create newer-pipeline
git fetch https://github.com/Jemmy435/intune-app-pipeline main
git restore --source FETCH_HEAD --staged --worktree -- . ':!apps/*.json' ':!config.json'
git restore --source FETCH_HEAD --staged --worktree -- apps/app.schema.json
git commit -m "Newer version of the pipeline"
git push --set-upstream origin newer-pipeline
gh pr create --fill
```

If you changed the time zone in the two workflows, change it again before the commit.

With `-RequiredReviews`, only administrators may change the workflows, so push this branch as one. Dependabot can't propose newer actions there for the same reason. They come with a newer version of the pipeline.

**Skip a version.** Close the pull request. The next version gets a new one.

**A security release that can't wait.** Run **find updates** by hand with the app's name. That skips the three days. The pilot still comes first. To skip that too, run **deploy** with the app's name and `promote`.

**Teams says that a rollout was stopped.** The card names the error code, and the laptop's log says more. Then choose:

| What was wrong | What to do |
|---|---|
| Only that laptop, for example a full disk | Run **deploy** with the app's name and `retry`: the pilot starts again |
| Something harmless | The same with `promote`: it goes to everyone |
| The new version | Revert the pull request. The next version gets a new one |

**Take a version back.** Use **Revert** on the merged pull request and merge that. New installations get the old version again. Laptops that already have the new one keep it.

**Remove an app.** Delete its file with a pull request. The next run lists its two entries as *Not in Git*. Delete them in Intune by hand. The program itself stays on the laptops.

### Add an app

First check [the other two routes](which-route.md).

**For Windows,** copy `apps/7zip.json` and fill it in:

| Field | Where it comes from |
|---|---|
| `winget` | The ID from `winget search <name>` |
| `version`, `installer.type`, `installer.url`, `installer.sha256` | `winget show --id <ID> --architecture x64 --scope machine` |
| `installer.from` | The part of the address that stays the same. On GitHub, up to and including `/releases/download/` |
| `installer.signedBy` | Who has to have signed it. `null` means you accept that it isn't signed |
| `installer.arguments` | Usually `/qn /norestart` for msi and wix, `/S` for nullsoft, `/quiet /norestart` for burn and `/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP-` for inno |
| `installed.name` | A pattern (regular expression) for the name in Windows' list of installed apps |
| `installed.version` | The version in that list. Usually the same as `version` |
| `processes` | The app's programs, without `.exe`. While one is open, the update waits |
| `remove32Bit` | `true` removes a 32-bit copy first. Needed when the 64-bit installer leaves it there, as VLC's does |
| `push` | `true` puts the app on every laptop, also on new ones. Leave it out, and people install the app themselves from Company Portal |

You don't have to get `signedBy` and `installed.name` right the first time. Open the pull request: the test prints who really signed the installer and which name it added to Windows' list.

**For Macs,** copy `apps/github-cli-mac.json`. The app has to come as a `.pkg`, from an address with the version in it:

| Field | Where it comes from |
|---|---|
| `name` | A name of its own, such as *GitHub CLI for Mac*. When two apps have the same name, Company Portal shows only one |
| `homebrew` | `formula/<name>` or `cask/<name>`. Search on [formulae.brew.sh](https://formulae.brew.sh): the address of the app's page has both |
| `installer.url`, `version` | From the vendor. Take the universal package if there is one |
| `installer.sha256`, `installer.signedBy`, `installed` | The command below prints them |
| `processes` | The app's programs, if an update has to wait while one is open |

```powershell
./scripts/Show-MacPackage.ps1 https://github.com/cli/cli/releases/download/v2.108.0/gh_2.108.0_macOS_universal.pkg
```

It works on any computer. If it lists more than one ID, take the app's own.

**Is there only a package for Apple silicon?** The test runs on an Intel Mac ([why](decisions.md#15-macs-take-the-same-road-with-a-shorter-end)). Switch to the other kind:

```powershell
gh variable set MAC_RUNNER --body macos-latest --repo <owner>/intune-app-pipeline
```

## In a company's or client's tenant

- **One private repository per tenant**, in the organization of the company that owns the tenant. A repository that can reach two tenants is a way from one into the other.
- **Agree first:** who merges, who owns each app, who is in the pilot, and what happens when that person is on holiday.
- **Look first:** which apps are already in Intune, whether Multi Admin Approval is on, and whether the laptops use App Control for Business. With enforced script rules, allow or sign the script on the laptops first.
- **Start small:** one app, and only IT's own laptops in the pilot.
- **Before it reaches everyone,** let two people look after it: GitHub Team and `-RequiredReviews 1`. Approve and merge with accounts that have the role *Write*. An administrator can switch every rule off, so keep that account for the settings, with a passkey.
- **Check the tenant name** that the setup script prints before you use `-Apply`.
- **What leaves the tenant:** GitHub's logs and the Teams cards hold app names, versions, counts and error codes. They never name laptops or people.

## When something goes wrong

| What you see | Why | What to do |
|---|---|---|
| The deploy job is skipped | The variables aren't there yet | Step 2 |
| The deploy job says *Dry run* every day | `LIVE` isn't `true` | Step 6 |
| `Entra sign-in failed … AADSTS700213` | Entra doesn't trust this repository, for example after a rename | Run the setup script again |
| `HTTP 403` in the first run | A new permission takes a few minutes to work | Wait and run it again |
| `Multi Admin Approval protects apps` | The pipeline isn't excluded | Step 3 |
| `GitHub Actions is not permitted to create or approve pull requests` | The setting is off, perhaps by your organization | Step 1, then run the setup script again |
| `didn't come from a merged pull request` | Someone changed `main` directly | [Everyday work](#everyday-work), *Change something yourself* |
| `was merged while its checks are still running` | Merged too early | Wait until they're green, then run **deploy** again. The next daily run does it too |
| `was merged, but its checks aren't green` | The version or the change has a problem | Look at the checks. If it was a hiccup, run them again. If not, take the change back and approve `main` as above |
| `was merged without any checks`, or in Teams `its test never finished` | GitHub didn't start the test, for example during an outage | **Actions › checks › Run workflow**, on the branch `update/<app>`. If it's merged already, switch on *Test every app* there, because nothing counts as changed any more, and run **deploy** afterwards |
| `the download isn't the approved file` | The vendor replaced the file | Don't just update the hash. Find out why, or wait for the next version |
| `comes from another address` | The vendor moved, or something is wrong | Check with the vendor, then change `installer.from` |
| *Tell Teams* fails after a test | Teams refused the card, for example because the workflow was deleted there | Step 4. The test itself still counts, so you can merge |
| The test of a Mac app is cancelled after 15 minutes | GitHub had no free Mac with Apple silicon | Run the failed jobs again, or delete the variable `MAC_RUNNER` to test on an Intel Mac |
| `contains … and not …` | The vendor's package for Macs has another ID now, or another program is in it | Check with the vendor, then change `installed.id` |
| A Mac app is there, but Intune says *failed* | Intune looks for another ID or version than the one on the Mac | Compare `pkgutil --pkg-info <id>` on that Mac with `installed` in the app file |
| Laptops with the app are *Not applicable* | Windows knows it under another name there, for example the msi edition | Compare the name under **Discovered apps** with `installed.name` in the app file (step 1) |
| Nothing happens on a laptop | Laptops check in every few hours | Sync it in Company Portal, under **Settings**. Then look at `AppPipeline.log`, or on a Mac in `/Library/Logs/Microsoft/Intune` |

## Take it down

1. In Intune, delete the apps whose notes start with `Managed by intune-app-pipeline`. The programs stay on the laptops, but nothing updates them any more.
2. Delete the app registration: `az ad app delete --id <AZURE_CLIENT_ID>`. From then on, nothing can sign in.
3. Delete the pilot group and the repository.
