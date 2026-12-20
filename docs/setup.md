# Connect a release project

The **source repository** builds and publishes the application. The **private coordinator** holds the approved project names, executable names and certificate fingerprint. A **worker** is the Windows computer where you review a request and use the hardware key. You can move the worker without changing either repository.

For a new installation, prepare the workstation and set up the queue in SignBouncer. Publish the public certificate once and configure each source workflow to read it at that address. On reissue, those projects pick up the replacement on their next build. [Workstation prerequisites](#prepare-the-workstation) · [In-app setup](#set-up-signing-in-the-app) · [Renewal and migration](#check-a-key-and-renew-a-queue-certificate)

## Prepare the workstation

Use Windows 11 x64, an interactive desktop and a PowerShell 7.6 or newer terminal. Install missing packages with WinGet. Windows Terminal is a convenient host for the setup commands.

```powershell
winget install --id Microsoft.PowerShell --exact --source winget
winget install --id Git.Git --exact --source winget
winget install --id GitHub.cli --exact --source winget
winget install --id Microsoft.WindowsAppRuntime.2 --exact --architecture x64 --source winget
winget install --id Microsoft.VCRedist.2015+.x64 --exact --source winget
```

Open a new PowerShell 7 terminal. Sign in as the person who will approve releases. SignBouncer uses this saved GitHub CLI session.

```powershell
gh auth login --hostname github.com --git-protocol https --web
```

Insert the token. Windows needs the YubiKey **Smart Card Minidriver** and a Microsoft-signed x64 **Windows SDK SignTool**. The setup script checks both, including installed SDKs supplied with Visual Studio. YubiKey Manager CLI and Authenticator are optional administration tools. [Yubico minidriver](https://www.yubico.com/support/download/smart-card-drivers-tools/) · [Microsoft SignTool](https://learn.microsoft.com/en-us/windows/win32/seccrypto/signtool)

### Remote Desktop minidriver

If the key is plugged into your local PC and SignBouncer runs on a remote host, install the YubiKey Smart Card Minidriver on the client. Before connecting, select **Smart cards or Windows Hello for Business** in **Remote Desktop Connection → Show Options → Local Resources → More…**.

On the remote host, install the minidriver in an elevated PowerShell using Yubico's Remote Desktop option. If the default package is already installed, one way to apply the option is to run `winget uninstall Yubico.YubiKeySmartCardMinidriver` on the host, then run the install command. [Yubico's installation instructions](https://docs.yubico.com/software/yubikey/tools/minidriver/md_manual_install.html#md-command-line-msi-install-label)

```powershell
winget install Yubico.YubiKeySmartCardMinidriver --custom "INSTALL_LEGACY_NODE=1"
Get-ItemPropertyValue -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Cryptography\Calais\SmartCards\YubiKey Smart Card' -Name '80000001'
```

The registry check should return `ykmd.dll`. With the generic Windows driver, the certificate can appear and the PIN can be accepted, yet SignTool can fail at **Digest sign** with `0x80100004`. Open SignBouncer in the ordinary remote desktop session to check the key and register the worker.

## Set up signing in the app

Open **Setup** and choose a **Setup task**. You can do administration on the computer that holds the GitHub App PEM and register the signing worker separately on the computer holding the YubiKey. Each computer uses its own signed-in GitHub CLI account.

| When | In SignBouncer |
| --- | --- |
| Starting a signing system | Choose **Create or reuse a private coordinator**. Enter the private repository name and a local checkout path. For a new coordinator, enter the first public source repository, select the exported **public** code-signing certificate, and list the application executables and optional installer. Confirm to create and populate the coordinator. Setup then opens worker registration with the checkout already selected. |
| Publishing the queue’s certificate | Create a public repository with an initial commit on `main` for this queue. Open **Setup → Queue certificate**, insert the key and select its certificate. Enter the public repository, choose **Review selected queues**, compare the fingerprint and confirm. Allow public disclosure of the holder information in this certificate. Keep the coordinator private. |
| Giving the signer access to build inputs | Choose **Set the artifact reader**. Follow **Create fine-grained token on GitHub**, select the public source repositories and grant **Actions → Read-only**. Paste the token into the masked field and save it to the private coordinator. |
| Connecting a source repository | Choose **Configure the source environment**. The coordinator owner registers the dispatch App on GitHub, installs it on the private coordinator and generates the PEM. The source administrator enters the client ID, reviewer and **Queue’s public certificate repository**. Open this form from **Projects → Signing environment** to prefill the address when SignBouncer has read the active queue’s publication. Otherwise enter its public repository name. Select the PEM and choose **Check project and App permissions** to inspect its grants before configuring the environment, or supply the PEM later. |
| Supplying a missing PEM | On the computer holding the PEM, choose **Check a project or set its App key**. Enter the source and coordinator names and browse to the PEM. Choose **Check project** to verify the selected key and inspect its dispatch permissions. Setup warns about extra permissions such as Contents write and an installation that covers all repositories. Choose **Save verified App key** when ready. This task requires source administration access. You can leave the YubiKey on the signing PC. |
| Connecting the signing PC | Insert the YubiKey, choose **Register this worker**, select the private checkout and choose **Save and check worker**. The default worker name is the computer name. On a replacement PC, first use **Create or reuse a private coordinator** to clone your existing coordinator. |
| Testing the integration | Choose **Connect a release workflow and rehearse**. Open the workflow template, adapt the project's build and packaging commands, and merge that workflow into the source repository. Choose **Start rehearsal on main**. The signing PC shows the release in **Waiting** when its signing gate opens. |

![Project setup with source and coordinator fields, a project check and a file picker for the GitHub App PEM](screenshots/project-setup.png)

For additional projects in the same signing team, open **Projects → Add project**. Enter the exact public repository, application executable names, optional installer and artifact reader secret name. Choose **Add project to policy → Confirm** and look for **Setup result** near the top of the form. Setup opens the new project’s signing environment and fills in the queue’s certificate repository when known. Check that address and configure the dispatch credentials. Install the queue-aware release workflow and start a rehearsal. Other listening signing PCs pick up the new project automatically when their queue is active and idle. One private coordinator and one worker can serve multiple trusted public source projects.

The hosted signing job uses the saved artifact reader to download build inputs. Fine-grained tokens include read access to public repositories, so an existing reader can already work for a new public source. Test a real artifact download or run a rehearsal before changing the token. If the reader lacks access, add the source to its repository selection with **Actions → Read-only**. Editing that selection keeps the token value. [GitHub token permissions](https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/managing-your-personal-access-tokens) · [Artifact downloads](https://docs.github.com/en/rest/actions/artifacts#download-an-artifact)

The GitHub App PEM authorizes the workflow to dispatch a private signing job. The artifact reader token grants download access to a build. Your GitHub CLI login identifies the person configuring or approving the release. The code-signing private key stays on the YubiKey. A successful rehearsal checks the saved GitHub credentials and the signing pipeline together.

From 0.2.9, the desktop controller also uses that CLI login to verify the public run after file confirmation and before returning signatures. Update the worker files for the queue to enable this. If the login expires during an already admitted round, Trace and the signing job log record when the worker falls back to anonymous public reads. Run `gh auth login --hostname github.com` as the controller’s Windows user to restore the login. New approvals and private queue operations need working credentials. [Worker updates](#update-the-app-and-worker-scripts)

**Save the PEM as soon as GitHub downloads it.** Move it out of Downloads to a restricted, encrypted location, such as your team's password manager with secure file storage, and keep a protected backup. GitHub offers the private key download once. You will need a PEM when you authorize another source repository or replace a source's stored credential. Keep the file out of repository checkouts, issues, logs and chat. If it is lost, an App administrator can generate a replacement, update each source environment through **Save verified App key**, verify a rehearsal, then revoke the old key. Revoke a suspected exposed key immediately in the App's settings.

The remaining account actions take place on GitHub. Register/install the GitHub App, download its PEM, issue the artifact reader token, and complete any organisation approvals using the appropriate owner's login. The GUI provides links and instructions. The source owner reviews the project's release workflow and tag rules. [GitHub setup details](#connect-github) · [Separate owners](#when-the-two-owners-differ) · [Release workflow example](../template/source/README.md)

## Review or revoke a project

Open **Projects** on a PC connected to your private coordinator. **Refresh** reads the project list from the coordinator’s `main` branch. Check the repository and its allowed application and installer filenames. A project can appear in this list before its owner has configured the source environment. A successful rehearsal verifies that both sides can sign together.

Shortcuts on a project open the corresponding **Setup** form with that repository selected. Use **Project setup** to check the source or supply its GitHub App key, **Signing environment** to update the reviewer or credentials, and **Rehearse…** to open the manual workflow form. Review the form and confirm the change or rehearsal there. To change the exact permitted filenames, choose **View policy**, edit the coordinator’s `signing-projects.json` through your team’s normal review process, then choose **Refresh**.

To withdraw signing permission, select **Revoke…**, review the repository and confirm. SignBouncer records a commit in the private coordinator and refreshes the list. Existing signatures remain valid. A run created before the coordinator’s v0.2.3 worker update can still use the policy saved with that run. Cancel outstanding signing runs for that project if they should stop. The updated worker checks the current policy before signing and before returning signatures. A signature already issued by the key cannot be withdrawn.

Revoking a project removes its entry from the signing policy. When retiring the integration, the source administrator can also remove its dispatch key from the source repo’s **Settings → Environments → signing** and review the artifact reader’s repository access. Other projects may share the same GitHub App or token.

## First coordinator from PowerShell

The GUI steps above are the usual setup. For a scripted installation, start PowerShell in the extracted SignBouncer folder or at the root of a SignBouncer source checkout. Replace the example values below. `$publicCert` is an exported **public** code-signing certificate in DER or PEM format. A Windows certificate export should use *No, do not export the private key*.

```powershell
$coordinator = 'signing-team/private-signing'
$source = 'application-team/desktop-app'
$certificateRepository = 'signing-team/signing-certificates'
$publicCert = 'C:\Certificates\publisher.cer'
$checkout = Join-Path $env:USERPROFILE 'private-signing'
```

**The coordinator owner** creates a private repository and initialises its files. These commands create a fresh checkout. Existing deployments can go straight to [Connect the desktop](#connect-the-desktop).

```powershell
gh repo create $coordinator --private
gh repo clone $coordinator $checkout
.\tools\Initialize-Signer.ps1 -Destination $checkout -Coordinator $coordinator -SourceRepository $source -CertificatePath $publicCert -AppFiles 'desktop-app.exe','uninstaller.exe' -InstallerFile 'setup.exe'
git -C $checkout add .
git -C $checkout commit -m "Configure the private release signing worker"
git -C $checkout branch -M main
git -C $checkout push -u origin main
```

Omit `-InstallerFile` when signing just one executable and pass that filename to `-AppFiles`. For SignBouncer itself, use `-AppFiles 'signbouncer.exe','uninstaller.exe' -InstallerFile 'setup.exe'`. Its signing requests use the lowercase filename, and the installer and portable ZIP deliver `SignBouncer.exe`. Check `signing-policy.json` against the certificate's SHA-256 fingerprint through a trusted channel. The private repository's writers control code executed on the signing host.

Publish the public certificate from **Setup → Queue certificate** in `$certificateRepository` before configuring a source workflow. This is also the screen for future renewals.

## Connect GitHub

1. **Coordinator owner — create the dispatch App.** Use the registration link for a personal account, or open your organisation's **Settings → Developer settings → GitHub Apps → New GitHub App**. Pick a unique App name, set the homepage to your project, disable the webhook, set **Actions → Read and write** and **Contents → Read-only**, and choose **Only on this account**. Register it, open **Install App**, and install on **Only select repositories → your private coordinator**. Save the **Client ID** from the App's General page. Under **Private keys**, choose **Generate a private key**. Keep the downloaded PEM with the GitHub administrator. [Prefilled App registration](https://github.com/settings/apps/new?webhook_active=false&public=false&actions=write&contents=read) · [Manage GitHub Apps](https://github.com/settings/apps)

2. **Source owner — supply an artifact reader.** Create a fine-grained token for the source owner. Select only the intended source repositories and set repository **Actions → Read-only**. Follow any organisation approval process. The coordinator administrator stores this token as a private Actions secret. The CLI's interactive prompt accepts the value without placing it in shell history. Record the expiry date. [Create a fine-grained token](https://github.com/settings/personal-access-tokens/new)

   ![GitHub repository permissions showing Actions set to Read-only](screenshots/github-actions-read.png)

   ```powershell
   gh secret set SIGNING_SOURCE_READ_TOKEN --repo $coordinator
   ```

3. **Source administrator — connect the release workflow.** Adapt the [source workflow example](../template/source/README.md) or use SignBouncer's release workflow directly for SignBouncer. From the computer with the App key, run the command below. It protects the `signing` environment with a human reviewer, restricts it to `main` and version tags, verifies the App key against the coordinator installation, and stores the queue’s public certificate repository address and dispatch settings. The reviewer can approve their own releases with this configuration. Pass `-Reviewer other-login` to choose another reviewer.

   ```powershell
   .\tools\Configure-Source.ps1 -SourceRepository $source -CoordinatorRepository $coordinator -ClientId 'YOUR_APP_CLIENT_ID' -CertificateRepository $certificateRepository -AppKeyPath 'C:\Keys\dispatch-app.pem'
   ```

   To inspect the result, open the source repository's **Settings → Environments → signing**. It should show the required reviewer, a `main` branch rule and a `v*.*.*` tag rule. The environment has the `SIGNING_REPOSITORY` and `SIGNING_APP_PRIVATE_KEY` secrets and the `SIGNING_APP_CLIENT_ID` variable. The source repository's **Settings → Secrets and variables → Actions** shows the `SIGNING_CERTIFICATE_REPOSITORY` variable with the queue’s public repository address. GitHub shows secret names after saving. Re-run setup with `-VerifyOnly` to check presence, and rehearse to exercise the actual credentials. Save the original App PEM in restricted, encrypted storage for future projects.

### When the two owners differ

The source owner controls its build, artifacts and release environment. The signer controls the certificate, coordinator and its allowlist. A dispatch App can start and cancel private Actions workflows and access their artifacts. Anyone able to change the protected source workflow and obtain approval can use its environment credentials. Give independently administered projects a **dedicated private coordinator and dispatch App** when they must not share that authority. A coordinator administrator who also administers the source can run the setup command directly on the machine holding the PEM.

Fine-grained reader tokens belong to one resource owner. On a shared trusted coordinator, projects under another owner can use a separate private secret such as `SIGNING_SOURCE_READ_TOKEN_PARTNER` mapped by `sourceTokenSecret` in the project's allowlist. The workstation's `gh` account needs read access to those projects and permission to review their signing environments. [Project and token configuration](../template/signer/README.md)

## Connect the desktop

For a portable installation, extract the ZIP into a fresh folder and open `SignBouncer.exe`. SignBouncer saves your worker settings and log history under `%LOCALAPPDATA%\SignBouncer`.

On the signing PC, clone the prepared private coordinator. In SignBouncer **Setup**, enter the absolute checkout path and the worker name. Leave the computer-name default on a new PC. The registration uses your existing GitHub login. If SDK or minidriver installation is required, use a separate elevated PowerShell window just for machine setup, then return to the ordinary desktop.

```powershell
gh repo clone $coordinator $checkout
& (Join-Path $checkout 'SigningWorker.ps1') -Mode Install
```

On a workstation that already has the checkout, **Setup → Worker script updates** can bring it up to date. From PowerShell you can also run `git -C $checkout pull --ff-only`. Setup reuses a matching runner registration. You can check it in the **private coordinator's Settings → Actions → Runners**. If opening GitHub's manual registration page, select **Windows** and **x64**. SignBouncer expects an interactive desktop that can display the Windows smart-card prompt. Private coordinator workflows run as that Windows user and can access that user's GitHub CLI credential store. Choose a dedicated Windows login with the needed GitHub access if this account should be separate from your everyday desktop.

![GitHub runner registration operating system and architecture selectors](screenshots/github-runner.png)

**Replacing a lost PC.** You need the retained YubiKey, the private coordinator's repository name and GitHub access to clone it and register a runner. If the operator lacks runner administration permission, a coordinator administrator can provide a short-lived registration token. Retire the old runner, register the new PC, check **Signing Key/Cert** and start a rehearsal. Existing projects keep their GitHub environment credentials and certificate publication. [Worker registration options](../template/signer/README.md#connect-a-windows-worker) · [Local history and retirement](privacy.md#retention-and-deletion)

## Update the app and worker scripts

**Install a desktop update.** The bottom-left corner shows the version running on this PC. At startup and every 24 hours while running, the app checks the latest stable public release. The title bar reports the result. To check immediately, open **Setup**, select **Register this worker** and choose **Check for app updates**. When the sidebar offers **Open v… release**, follow it, download the signed installer and install it on the signing PC. For a portable installation, extract the new ZIP into a fresh folder and launch its executable. [Signed releases](https://github.com/jlpetz/SignBouncer/releases)

Worker updates run automatically for the active queue while listening is on and the worker is idle. **Waiting → Worker updates** or **Setup → Worker script updates** shows the outcome. Each signing PC has its own checkout. An app release can include the same compatible worker as the previous release.

| Situation | What happens |
| --- | --- |
| The app includes updated worker files | With write access, SignBouncer applies the compatible bundled files to the private coordinator and syncs this PC. It adds any missing settings with documented defaults and keeps your configured values. |
| Your team already updated the coordinator | Each listening, idle PC downloads the team's revision, including PCs whose GitHub account only has read access. |
| Your GitHub account only has read access and the coordinator needs new files | A maintainer can open the same app release on their PC to update the coordinator. |
| A signing job is running | The update waits. Transient update failures are retried automatically. You can inspect the reason and retry from this screen. |
| A GitHub rule requires review or a change conflicts with custom worker code | The screen identifies the files or rule and links to an existing review or offers to create one. After the team resolves it, the worker checks again. |
| The local checkout has edits or an unfinished Git operation | Resolve those changes in the checkout so the update can proceed. |
| The coordinator requires a newer desktop | Install a compatible SignBouncer release before signing. |

Worker code comes from the installed desktop release. SignBouncer checks the private revision again before writing. Project authorizations, chosen certificates and credentials stay under your team's control. [Maintaining a customized coordinator](../template/signer/README.md#move-a-customized-coordinator-to-the-bundled-worker)

![Worker update screen showing the result of an automatic update](screenshots/worker-updates.png)

## Rehearse and release

Start SignBouncer, open **Waiting**, then start your source repository's **Actions → Release Build → Run workflow** on `main`. A manual run builds and verifies the signed files. A version tag triggers publication after signing, timestamping and verification.

![GitHub Actions showing the Run workflow dropdown on a manually dispatchable workflow](screenshots/github-run-workflow.png)

```powershell
gh workflow run release.yml --repo $source --ref main
```

In **Waiting**, choose **Changes** to compare the selected commit with the most recent earlier published release, excluding the build’s own tag. SignBouncer looks up the release history in the background through your GitHub CLI login when you click. If GitHub is unavailable or no earlier release qualifies, **Changes** opens the selected commit.

Follow **Trace** through hosted intake, hardware signing, hosted packaging and final verification. An eligible failed request reappears in **Waiting** while its producer artifacts remain available. SignBouncer's own workflow keeps the source state for 30 days. A retry needs a usable producer artifact and a valid certificate. The release repository owns the final verification and publication.

On a shared RDP host, you can sign from your existing development desktop if its worker and YubiKey are available. This uses the current RDP slot and you can stay signed in afterward. If you prefer a separate signing login, open it when you are ready to handle the batch. GitHub can wait for approval while that account is signed out. Keep the signing session connected through any installer round. When the batch finishes or is cancelled and the local worker exits, choose **Sign out** in the session opened for signing. Closing the RDP window keeps the slot allocated. Check `quser` from the development desktop to confirm its release.

In the source repository's **Settings → Rules → Rulesets**, protect `v*.*.*` tags against updates and deletions. Review changes to the workflows on `main`. The pipeline checks the commit behind the tag again just before publication. For distributions that include scripts, the signed installer covers its entire packaged payload. Check a portable ZIP against the published checksum before extracting it, and keep its bundled scripts with the executable.

To bring another project into the same queue, use **Projects → Add project**, connect its signing environment and workflow, then rehearse from `main`. [Connect another project](../README.md#connect-a-project)

## Find an earlier signing attempt

Open **Archive**. Select **Build** for the exact GitHub attempt, including a failed first attempt whose retry later passed. A row also offers **Trace** when this session has events for that attempt. **Waiting** contains requests on which you can take action. An entry in Archive can still be inspected after its build artifacts expire.

**Setup → Archive retention** controls the age and count used for each worker's local archive and the private coordinator's shared dismissal list. An entry is removed only when it is older than the age threshold **AND** outside the newest configured number in that list. With the 90-day and 120-record defaults, all 121 attempts from a busy day stay in Archive, and a quiet signing team can retain its last 120 attempts for longer than 90 days. The minimum age of 31 days covers the 30-day GitHub Actions rerun window. Archive age starts at the attempt's result, and dismissal age starts at dismissal. Reading a row does not reset either clock.

![Archive retention in Setup explains the AND rule, the 31-day minimum and the 90-day and 120-attempt defaults](screenshots/archive-retention.png)

Each queue has its own UTF-8 JSON archive. The original queue keeps `%LOCALAPPDATA%\SignBouncer\archive.json`. Additional queues store their archives under `%LOCALAPPDATA%\SignBouncer\queues`. Within each archive, a terminal record is identified by source repository, run ID and attempt. It holds GitHub metadata, outcome and available timing details. The app merges changes under a file lock and replaces the file after the new JSON is written. Timestamped Trace messages for all queues share the daily `logs\YYYY-MM-DD.log` file.

Filter **Waiting** or **Archive** by release title, run ID or commit SHA. Filtering Waiting deselects hidden requests. Archive searches every retained page. For the last 500 events in the current session, open **Trace** and select the repository, run and attempt. Trace and Archive show local times to the second using the Windows 12/24-hour preference. **Open log file** opens the daily diagnostic log, which includes milliseconds and the UTC offset. The first timestamp in a saved line is when the worker recorded it, and `event=` gives the event time.

**Elapsed since approval** covers the first accepted signing review observed by the worker through GitHub's terminal result for that attempt, including hosted packaging, verification and publication when applicable. The second signing batch continues the same clock. A recorded approval lets the app recover the final duration when it syncs after a restart. Older attempts without a trustworthy start time show that elapsed time is unavailable.

**Reject** sends a decision to an open GitHub signing approval. **Dismiss from Waiting** hides an already failed attempt across workers using the updated coordinator. It requires write access to the private coordinator. The original GitHub failure remains in Archive until the configured retention limit. The shared dismissal covers the full 30-day retry window measured from the original run's creation, even if this machine purges its archive sooner. A rerun gets a new attempt number.

## Work with several signing queues

A queue is a private GitHub coordinator with its own authorized projects, signing policy and runner registration. Several projects can continue sharing one queue. Use another queue when you want an independent project list or certificate.

Every coordinator added on this PC can run worker code as the current Windows user and use that user’s GitHub CLI login. Add coordinators whose administrators you trust with that access. Teams that need separate credentials can use separate signing accounts or PCs.

1. Open **Queues** on the signing PC. Your existing coordinator appears on the first launch after upgrading from 0.2.4. If its checkout moved, use **Worker setup** to reconnect it.
2. For another existing coordinator, choose **Add queue**, select its local checkout, enter the worker name and choose **Save queue**. If you still need a checkout, **Create or reuse a private coordinator** in Setup can prepare it. Every queue needs its own checkout and runner storage directory. New coordinator setup chooses a separate storage directory automatically. If two existing coordinators use the same one, keep the directory for its registered queue and give the other coordinator a distinct `storageDirectory` in its reviewed `signing-host.json`, then register that worker.
3. Choose **Use queue**. On the first use of a queue on this PC, open **Worker setup** and register the runner. The sidebar checks the inserted card against this queue. **Projects** shows its allowlist and **Archive** its release history. **Trace** records the queue with worker events.
4. **Waiting** shows the active queue first, followed by one list combining requests from all other saved queues. Both lists start with the oldest request, using submission time if the queue time is unavailable. Choose **Use queue** on another queue’s request, then review and approve it in the active queue.
5. Under **When SignBouncer starts**, choose **Reopen the last active queue** or **Always open** a specific queue. **Remove from this PC** forgets the local queue selection. The coordinator, its authorized projects, runner registration, checkout and archive remain available.

## Check a key and renew a queue certificate

Look above **Worker** in the left sidebar. Open **Signing Key/Cert** to compare **Expected by queue** with **Detected on key**. Each shows the full SHA-256 fingerprint, holder and expiry when available. Even a queue that has never migrated has an expected fingerprint. For that queue, a matching public certificate in the signing user’s Windows store can supply its name and dates.

**Cert unreadable** means Windows sees the card and failed to read its public certificate. **View reader diagnostic** shows the Windows reason. **Cert mismatch** means a certificate was read successfully and its fingerprint differs from the queue’s. **Cert check incomplete** means some certificates were read but a reader error prevented a complete comparison. **No key detected** means Windows reported no card in the app’s session. A matching, valid certificate shows **Ready to sign** once the worker and GitHub connection are ready. When the key is forwarded over RDP, check it in the session running SignBouncer. [Remote Desktop setup](../README.md#use-a-yubikey-over-remote-desktop)

![An unmatched signing key shows its holder and expiry in the sidebar and both full fingerprints in Setup](screenshots/queue-certificate.png)

**One-time migration for existing projects.** If a source workflow reads a checked-in certificate or a per-project certificate secret, finish any signing runs that depend on it. A queue already set up with the shared publication can skip straight to renewal.

1. Open SignBouncer and leave listening on so the active queue and this PC receive compatible worker updates. **Setup → Worker script updates** shows the outcome. A customized coordinator needs the same checks immediately before key use and before returning signatures.
2. Open **Setup → Queue certificate**, insert the current key, and select its certificate. For first publication, give each queue its own public GitHub repository with a `main` branch. Each queue publishes to `signbouncer/certificate.json` in its repository, even when several queues use the same certificate. The administrator needs write access to that repository and its private coordinator.
3. Select the queues that should adopt this certificate. Choose **Review selected queues** and compare each current fingerprint with the proposed certificate, its validity dates and its publication destination. Finish or cancel the listed active runs before replacing their queue’s certificate. The confirmation names the eligible queues. Each queue is updated independently and has its own result. If publication is interrupted, open the review again with the active key to finish it.
4. Migrate each source workflow once to the queue-aware template. Under **Projects → Signing environment**, enter the **Queue’s public certificate repository** and confirm. Run a fresh rehearsal. After a successful rehearsal, remove the obsolete certificate secret or file from the source project. Older workflow revisions that still rely on that copy need it for a fresh build. [Source workflow integration](../template/source/README.md#use-the-queues-public-certificate)

**Renew an established queue.** When your certificate is reissued, click the new certificate's fingerprint under **Cert mismatch** and choose **Review replacement**. The public repository and queue are already set. Migrated projects read the new public certificate on their next build. Each build retains the certificate it used, so a build prepared for a retired certificate needs fresh signing inputs. SignBouncer updates the signing PC’s clean checkout to its own certificate change. Other signing PCs download the new private policy when their queue is active, listening and idle. **Setup → Worker script updates** shows progress or a local edit that needs attention.

## PIN prompts

After you approve in SignBouncer, the current worker starts its listener and waits for **Listening for Jobs** before sending the first approval to GitHub. If the runner is reconnecting, **Trace** explains the wait. The same listener handles the other releases in your selection. GitHub dispatches each approved request and validates its inputs.

**Waiting** shows the signing round, numbered current and next steps, files and elapsed time for each active release. GitHub can package an installer while the worker signs files for another release from the same queue. When a round reaches the front of the local worker and its inputs are ready, a dialog names the repository, branch or tag, run, attempt and each executable in the batch. Choose **OK** or press **Enter** to confirm. Choose **Cancel** or press **Esc** to decline. The worker checks the active release and the card before invoking SignTool.

![SignBouncer shows the approved release and filenames in a Windows dialog before using the key](screenshots/ready-to-sign.png)

*The example shows a rehearsal with fixture data.*

One SignTool process handles the files in a batch. After GitHub packages the installer, the worker shows its file name in a new dialog and starts a second SignTool process when you confirm. Windows may reuse a cached PIN, prompt for each batch or ask again within a batch. Enter the PIN in the Windows prompt and touch the key only if requested. The minidriver and token control reuse. The default Windows Base CSP cache is scoped to a process and logon session. [Microsoft PIN cache modes](https://learn.microsoft.com/en-us/windows-hardware/drivers/smartcard/card-pin-operations) · [Yubico PIN and touch policies](https://docs.yubico.com/yesdk/users-manual/application-piv/pin-touch-policies.html)

| Symptom | Next action |
| --- | --- |
| GitHub disconnected | Run `gh auth status --hostname github.com` in the same Windows account and check access to the private checkout's origin. |
| Smart card or certificate missing | Insert the token, allow Windows to initialise it, check the minidriver and compare the current user's code-signing certificate with the private policy. |
| v0.2.6 shows **Cert unknown** and **0x80090009** | This version requested an unsupported combination of Windows smart-card provider flags. Install v0.2.8 or later, then choose **Signing Key/Cert → Check again**. The existing certificate can be used once Windows reads it successfully. |
| The certificate is listed but the card check times out | Windows can remember the certificate after a forwarded key stops responding. On the laptop holding the key, reconnect the YubiKey and confirm the device responds. Reconnect the Remote Desktop session with smart-card forwarding enabled and use **Check again** in SignBouncer. |
| I confirmed the files but the PIN window never appeared | The worker flags a long-running SignTool operation. Windows controls PIN prompts and does not tell SignBouncer whether the prompt is visible. Check your signing desktop for an existing prompt. You can keep waiting, or use **Cancel signing job…** on the affected release. Once GitHub finishes the attempt and the key responds again, open **Archive → Retry signing**. |
| SignTool stops with `0x80100004` (invalid smart-card parameter) | If your key is forwarded through Remote Desktop, check redirection and the minidriver registration on the **remote host**. After fixing the driver, run the worker check in **Setup**, then select **Retry failed job** in **Waiting**. [Remote Desktop setup](../README.md#use-a-yubikey-over-remote-desktop) |
| Windows reports an incorrect PIN (`0x8010006B`) or a blocked PIN (`0x8010006C`) | For an incorrect PIN, confirm the correct value before retrying. For a blocked PIN, follow your key provider’s recovery instructions. Repeated guesses can block the key. |
| Artifact reader returns HTTP 401 or 403 | Check the reader's expiry, selected source repository, Actions permission and any organisation approval. Replace the saved secret if needed. |
| The signing job failed at **Authorize the private signing request** | From **Waiting**, open **Project setup** on a PC holding the GitHub App PEM. Check the source project's signing environment, save the App key and select **Retry failed job**. The retry reuses the retained build and waits for a new approval. With an older private coordinator, open the original GitHub run and use **Re-run jobs → Re-run failed jobs**. |
| I approved a release and nothing has appeared yet | On **Waiting**, the release shows its current and next numbered steps, signing round and elapsed time. Open **Trace** and select the release for its event history. The worker shows the release and file list on your desktop before starting SignTool for each batch. |
| GitHub is waiting for the worker to pick up a job | Intake has finished. GitHub still has to assign the private signing job to a matching runner before the file dialog or PIN can appear. Check the worker name, its connection status and the private job link. An online, idle runner can still be waiting for GitHub to assign the job. Keep one signing PC active per coordinator when using its shared runner label. A runner on another PC cannot use this PC’s approval. |
| A timestamp fails | Check the source workflow's timestamp service and retry the failed job while the retained inputs are available. |

**Cancel signing job…** targets the private signing run identified by the selected release. Once GitHub has dispatched it, you can cancel it without interrupting another release on the same worker. The application repository may record **Failed** when its signing job reports that the private run was cancelled.

**Retry signing** asks GitHub to rerun the interrupted signing job and its dependent jobs using the original build and commit. SignBouncer checks that the attempt is still current, the project is allowed, the approval gate is protected and the required input artifacts are available. GitHub allows retries for 30 days from the original run. Choose **Approve** on the new attempt in **Waiting** to submit its GitHub approval through SignBouncer. The local file dialog appears when that round reaches your worker. An account that can request a retry may still need a designated reviewer to approve it.

## Screenshot credits

The SignBouncer desktop screenshots here and in the README use the local demo, including its sample update notices. The GitHub settings and workflow screenshots are unmodified images from GitHub Docs, © GitHub and its contributors, used under CC BY 4.0. [Original images](https://github.com/github/docs/tree/9fb65586695730468eb620cc391d312f00094793/assets/images/help/actions) · [License](https://creativecommons.org/licenses/by/4.0/)
