# Intune app pipeline

[![checks](https://github.com/Jemmy435/intune-app-pipeline/actions/workflows/checks.yml/badge.svg)](https://github.com/Jemmy435/intune-app-pipeline/actions/workflows/checks.yml)

Intune installs apps, but it doesn't keep them up to date. With Microsoft 365 Business Premium, every new version of 7-Zip or Git means the same manual work again: download, package, upload, assign, and hope it installs everywhere. So updates wait, and old versions with known holes stay on the laptops.

This pipeline does that work, for Windows laptops and for Macs. Every weekday at 08:00 it looks for new versions of the approved apps, opens a pull request for each one, and tests it on a clean machine. Teams tells you when one is ready. Merging it is the approval. The update goes to a pilot group first, and after three good days to everyone. The first failure in the pilot stops it. There is no server, no add-on licence and no stored password.

![Architecture: every weekday at 08:00 Singapore time, a GitHub job compares the approved apps with winget and Homebrew and opens a pull request for each newer version. A clean Windows machine or a clean Mac installs and updates the app, and checks its hash and signer. After the merge, the deploy job signs in to Entra ID without a secret and uploads the app to Intune. Intune gives it to the pilot group first and after three good days to everyone. New apps are offered in Company Portal. Teams gets a card when an update is ready to approve, and when a rollout starts, stops or needs a person.](docs/architecture.drawio.svg)

## Is this the right tool for an app?

With Business Premium there are three routes. This pipeline is the third one.

| Route | For | Why |
|---|---|---|
| 1. The store: Microsoft Store, or the App Store through Apple Business Manager | Everything that is in there | No packaging, updates itself |
| 2. The app's own updater | Chrome, Edge, Teams, Microsoft 365 | They already update themselves. Deploy them once and enforce the restart by policy |
| 3. **This pipeline** | The rest: 7-Zip, Git, Notepad++, GitHub CLI and similar | Nothing updates them on a laptop without admin rights |

The third route is made for a short list, up to about twenty approved apps. With dozens of different programs, a ready-made tool is less work. [docs/which-route.md](docs/which-route.md) helps you count, compares the tools and says when to choose which.

## Windows and Macs

Both take the same steps. This is what differs:

| | Windows | Mac |
|---|---|---|
| New versions come from | [winget](https://github.com/microsoft/winget-pkgs)'s public list | [Homebrew](https://github.com/Homebrew/homebrew-core)'s public history |
| The installer comes from | The vendor, as msi or exe | The vendor, as pkg |
| The test | A clean Windows machine installs, updates and removes it as SYSTEM | A clean Mac installs and updates it as root |
| The pilot needs | Two laptops where it went well | One Mac where it went well |
| Everyone else gets it | On every laptop that has the app | On every Mac that got the app from Company Portal |

## What happens when…

| When | Then |
|---|---|
| a new version comes out | Three days later there is a pull request with the test result. Bad releases are usually withdrawn within a few days. |
| a new laptop arrives | It gets the apps that every laptop should have by itself. The others wait in Company Portal. |
| nobody approves it | The laptops keep the version that was approved last. Teams reminds you every weekday morning, until you merge or close the pull request. A newer version takes its place, so there is never more than one per app. |
| the update fails on a pilot laptop | It stops: nobody else gets it, and Teams shows the error code. |
| the app is open | The update waits and tries again later. Nobody loses work, and it doesn't count as a failure. |
| too few pilot laptops have the app | After seven days Teams asks you to decide. |
| the pilot ends on a Friday | It goes to everyone on Monday. |
| you revert the pull request | The rollout ends, and Company Portal offers the old version again. Laptops that already have the new version keep it. |
| the vendor's file changes after your approval | The upload is refused, because its SHA-256 doesn't match the approved one. |
| winget suddenly points to another address, or a Mac package contains another program | No pull request, but a failed run that says why. |
| someone changes an assignment in Intune | The next run puts it back. |
| a run is cut off halfway | The next one cleans up and finishes the job. |

People who don't have an app yet find it in Company Portal and install it without admin rights. The update itself only concerns laptops that already have the app, so nobody gets software they didn't ask for. Only the Macs in the pilot get every Mac app.

**Should every laptop have an app?** Put `"push": true` into its file (Windows only). The pilot gets it first. Once it has gone well there, every laptop without it gets it too, and so does every new one.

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
| Run time in a private repository | About $5 a month for 10 Windows apps and $9 for 20. Each tested update of a Mac app adds about $0.12. GitHub includes $12 a month on Free and $18 on Team (December 2026) |
| Teams card, heartbeat | Free. Azure isn't used at all |

## Set it up

```powershell
az login --allow-no-subscriptions
gh auth login

./scripts/Install-Pipeline.ps1 -Repository <owner>/<name>          # shows what it would do
./scripts/Install-Pipeline.ps1 -Repository <owner>/<name> -Apply   # does it
```

The script creates the app registration, the pilot group, the rules for `main` and the settings on GitHub. The full steps, including what to do in a company tenant and how to add an app, are in [docs/setup.md](docs/setup.md).

Until that is done, only the checks run. The daily search and the deploy job wait for the setup. After it, automatic runs only show the plan until you set the variable `LIVE` to `true`.

## Tests

GitHub runs them for every pull request. It also installs and updates each changed app on a clean machine, the way Intune's agent does it: on Windows as SYSTEM, on a Mac as root. To run the code tests yourself:

```powershell
Invoke-Pester (Get-ChildItem ./tests -Filter *.Tests.ps1).FullName
```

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
