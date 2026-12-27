# Which route for which app?

What Microsoft 365 Business Premium can do about app updates on Windows laptops and Macs, what the alternatives cost, and when this pipeline is the wrong choice. Prices and features are from December 2026.

## The starting point

Business Premium includes Intune Plan 1. That is enough to install apps on Windows laptops and Macs, to show them in Company Portal and to see what failed. It doesn't include Enterprise App Management, Microsoft's catalog of ready-made Windows apps, which can also update them. That is an [add-on for $2 per user a month](https://scopable.io/blog/microsoft-intune-msp-pricing-scope). Microsoft 365 E5 has [included it since July 2026](https://endpointweekly.com/blog/intune-suite-m365-e3-e5-july-2026.html).

## The three routes

### 1. The store

Check this first. If the app is in the Microsoft Store, add it in Intune as **Microsoft Store app (new)**. It costs nothing, needs no packaging and [keeps itself up to date](https://learn.microsoft.com/mem/intune/apps/store-apps-microsoft).

On a Mac that is the App Store, through Apple Business Manager. Get the app there, connect Apple Business Manager with Intune, and switch on [**Automatic app updates**](https://learn.microsoft.com/en-us/intune/app-management/deployment/manage-vpp-apple) for its token.

Given up: Intune can't [schedule or delay these updates](https://learn.microsoft.com/en-us/training/modules/deploy-manage-applications-intune/04-deploy-microsoft-store-apps), so there is no pilot.

### 2. The app's own updater

Browsers and Microsoft's own apps update themselves, often within days. Install them once and leave the updater on. A policy that enforces the restart does more than any packaging could. Don't put these apps in the pipeline: two updaters for one app get in each other's way.

### 3. The pipeline

For everything else: tools that have no updater, or one that only tells people without admin rights that they should update.

It's also the better route when a tool's own updater is a risk. Notepad++'s was [hijacked for months in 2025](https://www.infosecurity-magazine.com/news/notepad-update-hijacked/) and gave some users malware. That's why the pipeline installs Notepad++ without its updater, and why it checks address, hash and signer.

## Count first

Before you choose, look at what is really on the laptops. In Intune, open **Apps > Monitor > Discovered apps** and export the list. On company devices it shows [every program, also what nobody approved](https://learn.microsoft.com/en-us/intune/app-management/discovered-apps).

1. Remove what shouldn't be there.
2. Leave out what the store or its own updater keeps up to date.
3. Count the rest. Up to about twenty apps is fine for this pipeline. For more, a ready-made tool is less work.

## The alternatives to route 3

| | Cost | Good | Missing |
|---|---|---|---|
| **This pipeline** | $0 (public) or a paid GitHub plan (private) | Test, approval, pilot, stop at the first failure, history | You look after it yourself, and each new app needs a file |
| **[Action1](https://www.action1.com/pricing/)** | $0 for the first 200 devices | [Tested packages](https://www.action1.com/patch-management/third-party-patching/) for Windows and Mac, a rollout [in rings](https://www.action1.com/documentation/update-rings/), and it can [uninstall a program](https://www.action1.com/documentation/uninstall-software/) from all Windows laptops at once | It's another company's agent, with admin rights on every laptop. Its terms [don't promise that the free plan stays](https://www.action1.com/service-license-agreement/) |
| **[Winget-AutoUpdate](https://github.com/Romanitho/Winget-AutoUpdate)** on every laptop | $0 | Little to set up, updates daily | Windows only. No test, no approval, no pilot: a bad version is everywhere the same day |
| **[IntuneBrew](https://github.com/ugurkocde/IntuneBrew)** | $0 | Uploads hundreds of Mac apps to Intune, and newer versions with one command | Mac only. Testing, approving and a pilot are up to you |
| **Enterprise App Management** | $2 per user a month: $720 a year for 30 people | Microsoft packages the apps | [Automatic updates](https://www.recastsoftware.com/resources/microsoft-intune-enterprise-application-management-auto-update-now-generally-available/) only for apps in the catalog that are assigned as required. Windows only |
| **[Patch My PC](https://patchmypc.com/pricing)** | From $3,500 a year, for up to 1,000 devices | Over 4,000 apps, published to Intune for you, with support | The price, for a small company |

**Choose Action1** when people have installed dozens of different programs and you have to clean up first. One person can't keep a file for each of them and approve every update. But whoever controls its console controls every laptop. So check the supplier first, sign in [through Entra ID](https://www.action1.com/documentation/sso-authentication-with-entra-id/), [switch off its remote desktop](https://www.action1.com/documentation/advanced-settings/) if you don't need it, and [sign risky actions with your own key](https://www.action1.com/documentation/explore-etp/) as soon as your region has that. Leave Windows updates to Intune.

**Choose Winget-AutoUpdate** when nobody has time to look at a pull request a few times a week. An update without a test is better than no update. Give it an allow list.

**Choose IntuneBrew** when you have many Macs with many different apps, and you test them yourself.

**Choose Enterprise App Management** when you already pay for E5, or when $2 per user is cheaper than the hours you'd spend.

**Choose Patch My PC** from a few hundred laptops on, or when you need hundreds of different apps.

**Choose the pipeline** for up to about twenty apps, when you want to decide what reaches the laptops, be able to show it, and give no other company admin rights on them.

## What about Intune's own rings?

Since September 2026 Intune has [Deployments](https://learn.microsoft.com/en-us/intune/device-management/deployments/overview) in public preview. They hand out an app in stages. But the next stage starts after a set time, not because the previous one went well. [Watching and pausing is up to you](https://cloudinfra.net/deployments-and-deployment-plans-in-intune/). They also aren't part of the stable Graph API (v1.0) yet, so a pipeline can't rely on them.

This is the part most likely to change. Once Deployments are finished and can look at results, the pipeline can hand its rings over to them and keep the rest: finding, testing and approving.
