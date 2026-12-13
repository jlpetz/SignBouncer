# Connect a release project

The **source repository** builds and publishes the application. The **private coordinator** holds the approved project names, executable names and certificate fingerprint. A **worker** is the Windows computer where you review a request and use the hardware key. You can move the worker without changing either repository.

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

## First coordinator

Start PowerShell in the extracted SignBouncer folder or at the root of a SignBouncer source checkout. Replace the example values below. `$publicCert` is an exported **public** code-signing certificate in DER or PEM format. A Windows certificate export should use *No, do not export the private key*.

```powershell
$coordinator = 'signing-team/private-signing'
$source = 'application-team/desktop-app'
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

Omit `-InstallerFile` when signing just one executable and pass that filename to `-AppFiles`. For SignBouncer itself, use `-AppFiles 'signbouncer.exe','uninstaller.exe' -InstallerFile 'setup.exe'`. Check `signing-policy.json` against the certificate's SHA-256 fingerprint through a trusted channel. The private repository's writers control code executed on the signing host.

## Connect GitHub

1. **Coordinator owner — create the dispatch App.** Use the registration link for a personal account, or open your organisation's **Settings → Developer settings → GitHub Apps → New GitHub App**. Pick a unique App name, set the homepage to your project, disable the webhook, set **Actions → Read and write** and **Contents → Read-only**, and choose **Only on this account**. Register it, open **Install App**, and install on **Only select repositories → your private coordinator**. Save the **Client ID** from the App's General page. Under **Private keys**, choose **Generate a private key**. Keep the downloaded PEM with the GitHub administrator. [Prefilled App registration](https://github.com/settings/apps/new?webhook_active=false&public=false&actions=write&contents=read) · [Manage GitHub Apps](https://github.com/settings/apps)

2. **Source owner — supply an artifact reader.** Create a fine-grained token for the source owner. Select only the intended source repositories and set repository **Actions → Read-only**. Follow any organisation approval process. The coordinator administrator stores this token as a private Actions secret. The CLI's interactive prompt accepts the value without placing it in shell history. Record the expiry date. [Create a fine-grained token](https://github.com/settings/personal-access-tokens/new)

   ![GitHub repository permissions showing Actions set to Read-only](screenshots/github-actions-read.png)

   ```powershell
   gh secret set SIGNING_SOURCE_READ_TOKEN --repo $coordinator
   ```

3. **Source administrator — connect the release workflow.** Adapt the [source workflow example](../template/source/README.md) or use SignBouncer's release workflow directly for SignBouncer. From the computer with the App key, run the command below. It protects the `signing` environment with a human reviewer, restricts it to `main` and version tags, verifies the App key against the coordinator installation, and stores the source certificate and dispatch settings. The reviewer can approve their own releases with this configuration. Pass `-Reviewer other-login` to choose another reviewer.

   ```powershell
   .\tools\Configure-Source.ps1 -SourceRepository $source -CoordinatorRepository $coordinator -ClientId 'YOUR_APP_CLIENT_ID' -CertificatePath $publicCert -AppKeyPath 'C:\Keys\dispatch-app.pem'
   ```

   To inspect the result, open the source repository's **Settings → Environments → signing**. It should show the required reviewer, a `main` branch rule and a `v*.*.*` tag rule. The environment has the `SIGNING_REPOSITORY` and `SIGNING_APP_PRIVATE_KEY` secrets and the `SIGNING_APP_CLIENT_ID` variable. The source repository's **Settings → Secrets and variables → Actions** has the `SIGNING_CERTIFICATE_BASE64` secret. GitHub shows secret names after saving. Re-run setup with `-VerifyOnly` to check presence, and rehearse to exercise the actual credentials.

### When the two owners differ

The source owner controls its build, artifacts and release environment. The signer controls the certificate, coordinator and its allowlist. A dispatch App can start and cancel private Actions workflows and access their artifacts. Anyone able to change the protected source workflow and obtain approval can use its environment credentials. Give independently administered projects a **dedicated private coordinator and dispatch App** when they must not share that authority. A coordinator administrator who also administers the source can run the setup command directly on the machine holding the PEM.

Fine-grained reader tokens belong to one resource owner. On a shared trusted coordinator, projects under another owner can use a separate private secret such as `SIGNING_SOURCE_READ_TOKEN_PARTNER` mapped by `sourceTokenSecret` in the project's allowlist. The workstation's `gh` account needs read access to those projects and permission to review their signing environments. [Project and token configuration](../template/signer/README.md)

## Connect the desktop

When upgrading from SigningApp, close the old copy first. SignBouncer carries your worker settings and log history into `%LOCALAPPDATA%\SignBouncer`. Existing SignBouncer settings take precedence. If both copies already have logs, the earlier history goes under `logs\SigningApp`. An existing Inno installation uses its previous install directory. For a portable installation, extract the new ZIP into a fresh folder and open `signbouncer.exe`.

On the signing PC, clone the prepared private coordinator. In SignBouncer **Setup**, enter the absolute checkout path and the worker name. Leave the computer-name default on a new PC. The registration uses your existing GitHub login. If SDK or minidriver installation is required, use a separate elevated PowerShell window just for machine setup, then return to the ordinary desktop.

```powershell
gh repo clone $coordinator $checkout
& (Join-Path $checkout 'SigningWorker.ps1') -Mode Install
```

On a workstation where the checkout already exists, run `git -C $checkout pull --ff-only`. Setup reuses a matching runner registration. You can check it in the **private coordinator's Settings → Actions → Runners**. If opening GitHub's manual registration page, select **Windows** and **x64**. SignBouncer expects an interactive desktop that can display the Windows smart-card prompt. Private coordinator workflows run as that Windows user and can access that user's GitHub CLI credential store. Choose a dedicated Windows login with the needed GitHub access if this account should be separate from your everyday desktop.

![GitHub runner registration operating system and architecture selectors](screenshots/github-runner.png)

## Rehearse and release

Start SignBouncer, open **Waiting**, then start your source repository's **Actions → Release Build → Run workflow** on `main`. A manual run builds and verifies the signed files. A version tag triggers publication after signing, timestamping and verification.

![GitHub Actions showing the Run workflow dropdown on a manually dispatchable workflow](screenshots/github-run-workflow.png)

```powershell
gh workflow run release.yml --repo $source --ref main
```

Review each selected release. Follow **Trace** through hosted intake, hardware signing, hosted packaging and final verification. An eligible failed request reappears in **Waiting** while its producer artifacts remain available. SignBouncer's own workflow keeps the source state for 30 days. A retry needs a usable producer artifact and a valid certificate. The release repository owns the final verification and publication.

In the source repository's **Settings → Rules → Rulesets**, protect `v*.*.*` tags against updates and deletions. Review changes to the workflows on `main`. The pipeline checks the commit behind the tag again just before publication. For distributions that include scripts, the signed installer covers its entire packaged payload. Check a portable ZIP against the published checksum before extracting it, and keep its bundled scripts with the executable.

To add another project, configure its source workflow and environment, add its exact repository and allowed executable names in the coordinator's `signing-projects.json`, give its reader token access, commit the private policy, and update the worker checkout. Its releases now appear in the same queue.

## PIN prompts

After approval, GitHub dispatches the request and validates the signing inputs. When the digests are ready on your PC, the worker opens a dialog showing the repository, branch or tag, run, attempt and each executable in the batch. Choose **OK** or press **Enter**. The worker checks that the release is still active and starts SignTool. Choose **Cancel** or press **Esc** to stop before the key is used. SignBouncer then stops processing any later releases in your selection. You can revisit eligible requests in **Waiting**.

![SignBouncer shows the approved release and filenames in a Windows dialog before using the key](screenshots/ready-to-sign.png)

*The example shows a rehearsal with fixture data.*

One SignTool process handles the files in a batch. After GitHub packages the installer, the worker shows its file name in a new dialog and starts a second SignTool process when you confirm. Windows may reuse a cached PIN, prompt for each batch or ask again within a batch. Enter the PIN in the Windows prompt and touch the key only if requested. The minidriver and token control reuse. The default Windows Base CSP cache is scoped to a process and logon session. [Microsoft PIN cache modes](https://learn.microsoft.com/en-us/windows-hardware/drivers/smartcard/card-pin-operations) · [Yubico PIN and touch policies](https://docs.yubico.com/yesdk/users-manual/application-piv/pin-touch-policies.html)

| Symptom | Next action |
| --- | --- |
| GitHub disconnected | Run `gh auth status --hostname github.com` in the same Windows account and check access to the private checkout's origin. |
| Smart card or certificate missing | Insert the token, allow Windows to initialise it, check the minidriver and compare the current user's code-signing certificate with the private policy. |
| Artifact reader returns HTTP 401 or 403 | Check the reader's expiry, selected source repository, Actions permission and any organisation approval. Replace the saved secret if needed. |
| I approved a release and nothing has appeared yet | Open **Trace** to see whether GitHub is dispatching, validating or packaging. The worker shows the release and file list on your desktop before starting SignTool for each batch. |
| A timestamp fails | Check the source workflow's timestamp service and retry the failed job while the retained inputs are available. |

## Screenshot credits

The GitHub settings and workflow screenshots above are unmodified images from GitHub Docs, © GitHub and its contributors, used under CC BY 4.0. SignBouncer screenshots in the README show the app's local demo. [Original images](https://github.com/github/docs/tree/9fb65586695730468eb620cc391d312f00094793/assets/images/help/actions) · [License](https://creativecommons.org/licenses/by/4.0/)
