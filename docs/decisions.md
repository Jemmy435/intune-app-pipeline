# Design decisions

Short records of the choices that shape this project: what was decided, why, and what was given up.

## 1. Only the apps that nothing else updates

Store apps and browsers keep themselves up to date. Putting them into a pipeline adds work and a delay, and two updaters for one app get in each other's way. So the pipeline is the last of three routes, not the first. The comparison, with prices, is in [which-route.md](which-route.md).

## 2. GitHub Actions does the work

**Why.** Every test needs a Windows machine or a Mac that nobody has touched before, and GitHub gives a new one for each app and each run. The approval is there too: a pull request with the test result, a name and a date. An Azure function or a server would need both built from scratch.

**Given up.** GitHub's schedules are best effort. Both daily jobs are set to 08:00 sharp because that is easy to remember, but the full hour is GitHub's busiest moment: a run can start late or, rarely, not at all. That does no harm here. Nothing depends on the exact time, the state is in Intune, and the next run catches up. In a public repository GitHub also switches schedules off after 60 days without activity. A company's copy has to be private anyway.

## 3. Git is the list of approved software

One file per app holds everything a person decided: source, version, signer, switches, owner. The files are JSON, not YAML, because the daily job rewrites them and a pull request should show nothing but the change. A schema refuses typos before anything runs.

Intune follows Git, never the other way round. An entry that someone changed by hand is put back, and an app that disappears from Git is reported, not deleted: removing software should be a decision, not a side effect.

## 4. winget and Homebrew are only a source of news

winget's public repository says which versions exist, where they are and what their hash is. For Macs, Homebrew's says which versions exist. The laptops never use winget or Homebrew themselves.

Anyone can propose changes there, so an entry could be wrong or malicious. Four things guard against that: the address has to start with a prefix that a person approved, a version has to be three days old, the signer has to be the one in the app file, and a person merges. If the prefix or the signer changes, there's an alarm instead of an update.

The job reads winget's repository with plain git. GitHub's API stops at 1,000 entries per folder, and some apps have had almost that many versions.

## 5. Two entries per app in Intune, and no supersedence

| Entry | Assigned as | For |
|---|---|---|
| `7-Zip` | available | People who want the app. They install it from Company Portal |
| `Update: 7-Zip 26.06` | required | Laptops that already have it, first the pilot, then everyone |

One entry can't do both jobs. "Required" would put the app on every laptop, and "available" never updates anyone who doesn't click.

A new app is in Company Portal right after the merge, without a pilot. Nobody gets it without asking for it. Later versions replace it there once the update has gone to everyone.

Supersedence is Intune's own way to replace an app. But Graph v1.0 can only read it (setting it needs beta), and it has no way to stop at the first failure.

**For an app that every laptop should have,** `"push": true` in its file turns the first line into *required*. That can't skip the pilot: this entry only asks whether the app is there at all, in any version, and updating stays the job of the second one. A version that hasn't gone well in the pilot yet is pushed only there. Macs don't have this setting. Intune compares the version on them, so a Mac in the pilot would get two versions that keep replacing each other.

**Given up.** The app list in Intune gets longer: two lines per app, three during a rollout.

## 6. The requirement asks "is it there?", the detection asks "which version?"

The first design required "an older version is installed". That looks natural, but it breaks the pilot: after a good update the requirement is no longer true, and Intune may show the laptop as *not applicable* instead of *installed*. The pilot would lose the very results it's waiting for. Now the requirement stays true for as long as the app is installed, and only the detection rule looks at the version.

Both rules and the installation use the same function to read the version, so they can't disagree.

## 7. The pilot is judged by results, not by days

An update goes on when three days have passed **and** two laptops are up to date **and** none has failed. One failure stops it. A plain delay would send a broken update to everyone if nobody happened to look.

- **An open app isn't a failure.** The update waits (exit code 1618), so nobody loses work.
- **Not on Fridays or weekends,** when nobody is there to help.
- **When nobody in the pilot has the app,** no number of days helps. After a week the pipeline asks a person.
- **For Macs one good result is enough,** because many companies only have a few. The number is in `config.json`.
- **It keeps watching** for two weeks after an update went to everyone, and stops at three failures if they are at least 10%.
- **A state it doesn't know is an error,** not a guess. Intune's report has two columns for the same thing, a number and a text such as `S1`. The first version read the wrong one and would have waited forever.

## 8. The state is in Intune, in the Notes field

Each entry carries one line: version, ring, since when. There's no database that could be lost or disagree with what is really there, and anyone can read the state in the portal.

**Written before the change it describes.** The note is written first, then the assignment. If a run is cut off in between, the next one sees an assignment that doesn't fit and finishes the job in the right direction: what was stopped stays stopped.

**Its own entries only.** An entry without this note belongs to someone else and is never touched. If Intune ever left the notes out of its answer, the run would stop, because otherwise it would think that nothing exists and create everything again.

## 9. Plan first, then change

Every run compares Git with Intune, lists the steps, and only then carries them out. The dry run is the same code without the last part, so it can't show something else than what would happen. Every app stands on its own: if one fails, the others go on, and the run still counts as failed.

After the setup, the automatic runs only show the plan until someone sets `LIVE` to `true`. Otherwise the schedule could go live before anyone has looked. The same switch pauses the pipeline later on.

## 10. The package is made in code, not with Microsoft's packaging tool

The deploy job encrypts and uploads packages itself. Microsoft publishes the format in [its own sample](https://github.com/microsoft/mggraph-intune-samples), and a test opens a package from Microsoft's tool and one from this code in the same way.

**Why.** The tool runs on Windows only, and it would be a downloaded program inside the one job that can change every app in the tenant.

Everything for Windows uses Graph v1.0. Microsoft may change beta at any time, so only the packages for Macs use it: they don't exist in v1.0 (see [15](#15-macs-take-the-same-road-with-a-shorter-end)).

## 11. No stored password, one permission, no third-party code

GitHub signs in to Entra ID with a proof of identity that is valid for minutes. Entra checks the repository **and** the branch: only a job on `main` gets in. So a pull request can't reach Intune, not even one that changes the workflow.

`DeviceManagementApps.ReadWrite.All` is the smallest permission that can upload an app. It still covers every app in the tenant, and there is no way to narrow it down for an app registration. That makes `main` the thing to protect. In March 2026 attackers used a company's own Intune to [wipe its devices](https://www.bleepingcomputer.com/news/security/cisa-warns-businesses-to-secure-microsoft-intune-systems-after-stryker-breach/amp/). This permission can't wipe anything, but it can install software everywhere, which is bad enough.

So the deploy job uses nothing but this repository and GitHub's checkout action, pinned to a commit. No modules, no marketplace actions.

The addresses for Teams and the heartbeat are secrets because anyone who has them can post there. They never appear in a log or an error message.

## 12. Excluded from Multi Admin Approval

Multi Admin Approval makes a second administrator confirm each change in Intune. Since June 2026 it also covers apps that use Graph. One update takes about a dozen calls, and each would wait for a click. So the pipeline is excluded from that policy, and the pull request takes over its job: someone other than the bot looks at each version before it goes out. People who work in the portal still need the approval.

## 13. A setup script, not Terraform

Four objects in Entra ID and a few settings on GitHub don't need a state file, which would need its own protected storage. The script compares and changes only what doesn't fit, so it can run again at any time. It shows the plan first, like Terraform does.

## 14. GitHub Free is enough for one person

`main` is what has to be protected, and in a private repository GitHub only does that on a paid plan. For one person that isn't worth a plan: the rule would keep you from your own mistakes, not from anybody else.

**So the deploy job checks it.** Every commit on `main` since the setup has to come from a pull request that a person merged with green checks. If an app was changed in another way, that app is left out. If the code or the settings were, nothing is deployed at all. The variable `APPROVED_COMMIT` says where the looking back starts, and moving it is the way to approve something by hand.

**What it can't do.** It catches mistakes, not attackers. Someone who can write to the repository could change the check itself, and GitHub Free wouldn't stop that. So nobody else gets write access, and the organization requires two-factor authentication.

**When to pay.** As soon as a second person works on it, or somebody has to approve what you do. GitHub Team costs $4 a month for every member of the organization, so a small organization of its own for this repository can be cheaper than an upgrade of the big one. The setup script then adds the rule. The check stays, because it costs nothing.

**Two people have to be two people.** Whoever can write to a repository can also add a workflow, and the setting that lets the daily job open pull requests lets a workflow approve them as well. So one stolen login could play both. With `-RequiredReviews` the script therefore adds two things: somebody else than the last person who changed a pull request has to approve it, and only administrators can change the workflows. An update that the daily job found still needs just one person. Administrators can switch all of this off, so the account that approves shouldn't be one.

## 15. Macs take the same road, with a shorter end

Search, test, approval and pilot are the same as for Windows. Four things are different.

**The versions come from Homebrew's history, not from its list.** The list only has the current version. Some tools get a new one almost every day. The current one is then always younger than the three days that the pipeline waits, and the tool would never be updated. In the history on GitHub, each version is a commit with a date. The package itself comes from the vendor's address in the app file. The daily job reads the ID and the version inside it and works out its hash.

**Intune does the last step itself.** On Windows, the update is required for all laptops, and a rule leaves out those without the app. Intune has no such rule for Macs: "required" would install the app everywhere. But since June 2026 it [updates a Mac by itself](https://learn.microsoft.com/en-us/intune/app-management/deployment/add-unmanaged-pkg-macos) when the entry that the app came from gets a newer package. So after a good pilot, the pipeline replaces the package in the Company Portal entry, and that's all.

**The pilot only has one version at a time.** With two required versions of one app, Intune would keep replacing one with the other. So the older entry goes as soon as the next pilot starts. "Required" also means that the Macs in the pilot get every approved Mac app.

**The test runs on an Intel Mac.** GitHub has had too few with Apple silicon since November 2026: jobs wait for 15 minutes and are then cancelled. For universal packages the test is the same on both. A variable switches to the other kind.

**Given up.** Graph's stable version doesn't know packages for Macs, so this part uses beta. It is kept apart: if Microsoft changes something there, the run reports it and the Windows apps go on.

## 16. A reminder comes only while something is waiting

An update that nobody approves never arrives, and without a reminder nobody notices.

**The first card comes after the test,** not when the pull request opens. Before that, there's nothing to decide. From the next weekday on there's one card every morning for everything that is still waiting. On a morning when nothing is waiting, there's none.

**Merging or closing the pull request ends it.** There's no snooze, and nothing to remember between two runs: the open pull requests are the list.

**The job that sends the first card runs the code from `main`,** not the code of the pull request, because it knows the Teams address. It also ignores pull requests from copies of the repository, whatever their branch is called.

**Given up.** Someone who comes back from a holiday finds a row of cards. But a security fix that waits is worth one card a day.
