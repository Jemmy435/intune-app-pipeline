# Intune app pipeline

[![checks](https://github.com/Jemmy435/intune-app-pipeline/actions/workflows/checks.yml/badge.svg)](https://github.com/Jemmy435/intune-app-pipeline/actions/workflows/checks.yml)

Intune installs Windows apps, but it doesn't keep them up to date. With Microsoft 365 Business Premium, every new version of 7-Zip or Git means the same manual work again: download, package, upload, assign, and hope it installs everywhere. So updates wait, and old versions with known holes stay on the laptops.

This pipeline does that work. Every weekday at 08:00 it looks for new versions of the approved apps, tests each one on a clean Windows machine, and opens a pull request. Merging it is the approval. The update goes to a pilot group first, and after three good days to everyone. The first failure in the pilot stops it. There is no server, no add-on licence and no stored password.

![Architecture: every weekday at 08:00 Singapore time, a GitHub job compares the approved apps with winget and opens a pull request for each newer version. A clean Windows machine installs, updates and removes the app as SYSTEM, and checks its hash and signer. After the merge, the deploy job signs in to Entra ID without a secret and uploads the app to Intune. Intune gives it to the pilot group first and after three good days to everyone. New apps are offered in Company Portal. Teams gets a card when a rollout starts, stops or needs a person.](docs/architecture.drawio.svg)

## Is this the right tool for an app?

With Business Premium there are three routes. This pipeline is the third one.

| Route | For | Why |
|---|---|---|
| 1. Microsoft Store app in Intune | Everything that is in the Store | Free, no packaging, updates itself |
| 2. The app's own updater | Chrome, Edge, Teams, Microsoft 365 | They already update themselves. Deploy them once and enforce the restart by policy |
| 3. **This pipeline** | The rest: 7-Zip, Git, Notepad++, AWS CLI, GitHub CLI and similar | Nothing updates them on a laptop without admin rights |

What the paid alternatives cost, and when they are the better choice: [docs/which-route.md](docs/which-route.md).

## What happens when…

| When | Then |
|---|---|
| winget lists a new version | Three days later there is a pull request with the test result. Bad releases are usually withdrawn within a few days. |
| the update fails on a pilot laptop | It stops: nobody else gets it, and Teams shows the error code. |
| the app is open | The update waits and tries again later. Nobody loses work, and it doesn't count as a failure. |
| too few pilot laptops have the app | After seven days Teams asks you to decide. |
| the pilot ends on a Friday | It goes to everyone on Monday. |
| you revert the pull request | The rollout ends, and Company Portal offers the old version again. Laptops that already have the new version keep it. |
| the vendor's file changes after your approval | The upload is refused, because its SHA-256 doesn't match the approved one. |
| winget suddenly points to another address | No pull request, but a failed run that says why. |
| someone changes an assignment in Intune | The next run puts it back. |
| a run is cut off halfway | The next one cleans up and finishes the job. |

People who don't have an app yet find it in Company Portal and install it without admin rights. The update itself only concerns laptops that already have the app, so nobody gets software they didn't ask for.

## Security

- **Four checks before a file reaches a laptop.** It has to come from the vendor's fixed address, match the approved SHA-256, carry the expected signature, and install cleanly on a test machine. The hash is checked again right before the upload.
- **Approval is separate from the work.** The bot can only propose. A person merges, and Git keeps who approved what, and when.
- **Only tested pull requests are deployed.** Before each run, the deploy job asks GitHub where every change came from. Whatever reached `main` without a pull request with green checks stays out. On a paid plan or in a public repository, GitHub doesn't even let it in.
- **No stored password.** GitHub signs in to Entra ID with a short-lived proof of identity (OIDC). Entra accepts it only from the `main` branch of this repository.
- **One permission:** `DeviceManagementApps.ReadWrite.All`. It covers all apps in Intune, because Microsoft offers nothing smaller. The job that holds it loads no third-party code: only this repository and GitHub's own checkout action, pinned to a commit.
- **It keeps its hands off.** The pipeline only touches entries that carry its own note. Apps you made by hand are never changed.

## Cost

| Part | Cost |
|---|---|
| Microsoft 365 | Nothing on top of Business Premium (Intune Plan 1) |
| GitHub, public repository | Free |
| GitHub, private repository | Free, as long as you're the only one who can write to it ([why](docs/decisions.md#14-github-free-is-enough-for-one-person)). For more people: Team, at $4 a month for every member of the organization |
| Run time in a private repository | About $5 a month for 10 apps and $9 for 20. GitHub includes $12 a month on Free and $18 on Team (December 2026) |
| Teams card, heartbeat | Free. Azure isn't used at all |

## Set it up

```powershell
az login --allow-no-subscriptions
gh auth login

./scripts/Install-Pipeline.ps1 -Repository <owner>/<name>          # shows what it would do
./scripts/Install-Pipeline.ps1 -Repository <owner>/<name> -Apply   # does it
```

The script creates the app registration, the pilot group, the rules for `main` and the settings on GitHub. The full steps, including what to do in a company tenant and how to add an app, are in [docs/setup.md](docs/setup.md).

Until that is done, only the checks and the daily search run, and the deploy job is skipped. After it, automatic runs only show the plan until you set the variable `LIVE` to `true`.

## Tests

```powershell
Invoke-Pester (Get-ChildItem ./tests -Filter *.Tests.ps1).FullName
```

- **An Intune in memory** ([tests/FakeIntune.psm1](tests/FakeIntune.psm1)) plays weeks of rollouts: good and bad pilots, a Friday, a newer version during a pilot, a revert, runs that are cut off at every step. It checks each request against Microsoft's Graph schema and opens each uploaded package with its keys, as Intune does.
- **The package format** is compared with a package from Microsoft's own packaging tool. One piece of code has to open both.
- **Real installs.** Every app is installed, updated and removed on Windows as SYSTEM, started by a 32-bit process, because that is how Intune's agent does it.

## Limits

- It has been tested against Microsoft's schema and documentation, **not yet in a real tenant**. Start with the dry run and one test laptop.
- The test machine is Windows Server 2025, not Windows 11, because that is what GitHub's standard x64 machines run. The pilot covers the difference.
- Copies that people installed only for themselves, and 32-bit copies, aren't updated. SYSTEM can't reach the first, and the pattern for the name leaves out the second.
- Most installers can't go back to an older version. The protection is that a bad update stops at the pilot.
- Windows only. Macs could follow the same path with `.pkg` files.

## ISO/IEC 27001:2022

This is a technical control that supports parts of these Annex A controls. It isn't certification evidence on its own.

| Control | How this project supports it |
|---|---|
| A.8.8 Management of technical vulnerabilities | New versions are found every weekday and rolled out in days, with a record of each step. |
| A.8.19 Installation of software on operational systems | People install approved apps from Company Portal, without admin rights. |
| A.8.31 Separation of development, test and production | Every version is tested on a throwaway machine, then on a pilot group. |
| A.8.32 Change management | One pull request per version, with its test result, approver and date. |
| A.5.9 Inventory of information and other associated assets | The `apps` folder lists every approved app with its version, source and owner. |

## Design decisions

The reasons behind each choice, and what was given up, are in [docs/decisions.md](docs/decisions.md).

## License

MIT. See [LICENSE](LICENSE).
