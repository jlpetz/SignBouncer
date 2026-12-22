# SignBouncer

![SignBouncer](docs/images/signbouncer-banner.svg)

Sign Windows releases from several public GitHub projects at one Windows 11 workstation. Each project builds its own executables. SignBouncer brings their requests into one queue where you can inspect the build, approve a release and confirm the files your YubiKey will sign. GitHub can package one project's installer while you sign another project's application.

![Relay Agent and Orbit CLI selected for approval in the same signing queue](docs/screenshots/waiting.png)

*The screenshots show the 0.2.11 demo in Dark with the navy sidebar. The projects, signing certificate and available-update notice are sample data.*

Choose **System**, **Light** or **Dark** at the bottom of the sidebar. Navy is the default sidebar colour. To use the 0.2.10 appearance, turn on **Match sidebar to app theme** beside the **Setup** heading. SignBouncer remembers both choices for your Windows account.

## Get the app

Download the signed x64 installer or portable ZIP. Each release includes `SHA256SUMS.txt`. Install the x64 Windows App Runtime 2 (2.6.4 or later in the 2.x series) and the x64 Visual C++ runtime. [Signed releases](https://github.com/jlpetz/SignBouncer/releases/latest) · [Unsigned CI previews](https://github.com/jlpetz/SignBouncer/actions/workflows/ci.yml)

```powershell
winget install --id Microsoft.WindowsAppRuntime.2 --exact --architecture x64 --source winget
winget install --id Microsoft.VCRedist.2015+.x64 --exact --source winget
```

To try the same demo before connecting a queue, extract the ZIP and run this command in its folder.

```powershell
.\SignBouncer.exe --demo
```

Choose **System**, **Light** or **Dark** at the bottom of the sidebar. SignBouncer remembers the choice across queues and restarts. On short displays, navigation uses two columns to leave room for the worker and signing-key details.

## Set up a signing queue

A **queue** is a private GitHub repository called the *coordinator*. It records which projects can request signatures, the exact filenames each may submit and the certificate the worker must use. One coordinator and one worker can serve several projects maintained by the same trusted team.

1. **Prepare the worker.** On the signing PC, install PowerShell 7.6+, Git, GitHub CLI, the YubiKey Smart Card Minidriver and Windows SDK SignTool. Sign in with `gh auth login` as the person who will approve releases. Run SignBouncer in that user's interactive Windows session. [Workstation setup](docs/setup.md#prepare-the-workstation)
2. **Create the coordinator.** In **Setup → Create or reuse a private coordinator**, enter the first source repository, its filenames and the exported public signing certificate. Use **Register this worker** for that checkout. [Queue setup](docs/setup.md#set-up-signing-in-the-app)
3. **Publish the public certificate.** Create a separate public GitHub repository with an initial commit on `main`. In **Setup → Queue certificate**, review the fingerprint and confirm publication there. The public certificate discloses its holder's details. The private key stays on the YubiKey.
4. **Connect GitHub.** Install the dispatch GitHub App on the coordinator with Actions write and Contents read. In **Setup → Set the artifact reader**, save a fine-grained token with Actions read access to the source artifacts. [GitHub App, reviewer and token setup](docs/setup.md#connect-github)

## Connect a project

The first project is already on the queue's allowlist. For each additional project, choose **Projects → Add project** and enter its repository and exact application and installer filenames. From the project's **Signing environment**, configure its reviewer, App credentials and the queue's public certificate repository. [Project permissions](docs/setup.md#review-or-revoke-a-project)

![Projects showing which application and installer files each sample repository can submit](docs/screenshots/projects.png)

Adapt the example release workflow to the project's build and packaging commands. From **Projects**, choose **Rehearse… → Start rehearsal on main**. A rehearsal signs and verifies real build output without publishing a release. [Source workflow example](template/source/README.md) · [Rehearse and release](docs/setup.md#rehearse-and-release)

## Sign a release

1. Open **Waiting**. Follow **Build** to the GitHub run and **Changes** to its source changes. Select one or more releases from the active queue, choose **Approve…**, check the list and choose **Confirm signing**. SignBouncer submits the GitHub environment review with your login when the worker listener is ready.
2. When a round is ready, the signing PC shows the repository, ref, run, attempt and filenames. Confirm that list to use the key. Windows may prompt for the PIN. An installer built from signed application files gets its own round and confirmation.
3. Follow the current and next steps in **Waiting**. If a round stalls, **Trace** distinguishes runner pickup from time spent in SignTool. **Cancel signing job…** targets the affected release. **Archive → Retry signing** can reuse an eligible retained build. Approve the new attempt when it returns to Waiting. [PIN prompts and troubleshooting](docs/setup.md#pin-prompts) · [History and retention](docs/setup.md#find-an-earlier-signing-attempt)

![The worker rechecks the approved Orbit Desktop installer before using the hardware key in round two](docs/screenshots/signing-progress.png)

If you also manage independent queues, add their private checkouts in **Queues**. **Waiting** shows all saved queues. Choose **Use queue** before acting on another queue's releases. **Projects**, **Archive** and **Signing Key/Cert** follow the active queue. [Working with several queues](docs/setup.md#work-with-several-signing-queues)

## Renew a certificate or replace a worker

**Certificate reissue.** Insert the key and open **Signing Key/Cert → Review replacement**. Compare the old and new fingerprints and publication destinations. Finish or cancel outstanding runs before confirming the change for the selected queues. Projects using the queue's publication pick up the new leaf on their next build. A build prepared with the retired leaf needs fresh signing inputs. [Renewal and migration from per-project certificates](docs/setup.md#check-a-key-and-renew-a-queue-certificate)

![Queue certificate details in the demo show the expected certificate alongside the certificate detected on the card](docs/screenshots/queue-certificate.png)

**Replacement PC, same key.** Prepare the new PC and sign in to GitHub CLI. Retire the lost PC's runner in the coordinator's **Settings → Actions → Runners**. In SignBouncer, clone the existing coordinator through **Setup → Create or reuse a private coordinator**, then choose **Register this worker**. Check **Signing Key/Cert** and rehearse from `main`. The projects, certificate policy and GitHub secrets are already configured. Keep one signing PC active per coordinator when using the shared runner label. Local logs and any archive history beyond GitHub's retention need a backup if you want them on the new PC. [Connect the desktop](docs/setup.md#connect-the-desktop) · [Local data and retirement](docs/privacy.md#retention-and-deletion)

**Updates.** The sidebar links to a newer desktop release when available. Compatible worker scripts update while the active queue is listening and idle. **Waiting → Worker updates** shows when custom changes or repository rules need a maintainer's review. [Update the app and worker scripts](docs/setup.md#update-the-app-and-worker-scripts)

### Use a YubiKey over Remote Desktop

Install the YubiKey Smart Card Minidriver on the client and enable **Smart cards or Windows Hello for Business** in the RDP connection's **Local Resources → More…** settings. On the remote host, install the minidriver from an elevated PowerShell with Yubico's RDP option.

```powershell
winget install Yubico.YubiKeySmartCardMinidriver --custom "INSTALL_LEGACY_NODE=1"
```

Open SignBouncer normally in the remote session. If Windows sees the certificate but **Digest sign** fails with `0x80100004`, check the host driver's registration. [Driver setup and repair](docs/setup.md#remote-desktop-minidriver)

## How a release is signed

| Where | What happens |
| --- | --- |
| Source repository, GitHub-hosted | The build keeps the unsigned executables and prepares Authenticode request files (`.p7u`). |
| Private coordinator, GitHub-hosted | Intake checks the allowed repository, workflow, commit, run attempt, producer job and artifact ID. It verifies the artifact hash, exact filenames and certificate, then extracts the digests for the worker. |
| Signing PC | The worker checks the approved round and active queue policy. After local file confirmation, SignTool uses the hardware key and returns a detached signature for each digest. |
| Source repository, GitHub-hosted | The workflow attaches and timestamps the signatures, then verifies the signed files. SignBouncer's own release also signs the uninstaller and installer, checks the installed payload and publishes verified downloads on a version tag. |

The source workflow determines which bytes get built. Protect its release workflow and tags, and review the commit before approving. Limit write access to the private coordinator to trusted signing maintainers. Any workflow it schedules on the signing PC runs as the interactive Windows user and can access that user's GitHub CLI credentials. For teams that need isolation, use separate coordinators, dispatch Apps and Windows accounts or PCs. [Trust between project owners](docs/setup.md#when-the-two-owners-differ) · [What SignBouncer records](docs/privacy.md)

## Build or adapt SignBouncer

Build on x64 Windows 11 with Rust 1.95 or newer, the Visual Studio C++ build tools and a Windows SDK. The desktop uses WinUI 3 through `windows-reactor`.

```powershell
cargo build --release --locked
.\target\release\SignBouncer.exe --demo
```

The source template includes a working single-executable release workflow. The coordinator template includes the private policy, hosted intake and attended Windows worker. [Source integration](template/source/README.md) · [Private coordinator](template/signer/README.md)

SignBouncer is dual-licensed under MIT or Apache 2.0. [MIT license](LICENSE-MIT) · [Apache 2.0 license](LICENSE-APACHE) · [GitHub screenshot credits](docs/setup.md#screenshot-credits)
