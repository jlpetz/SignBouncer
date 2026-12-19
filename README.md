# SignBouncer

![SignBouncer](docs/images/signbouncer-banner.svg)

SignBouncer is a Windows 11 desktop app that brings release signing requests from multiple GitHub projects into shared signing queues. On the PC with your YubiKey, **Waiting** shows requests from all your saved queues, with the active queue first. Review the build and its changes, then approve one or more releases from that queue. Before each signing round, the app lists the files and asks you to confirm that it can use the key. Each project’s release workflow keeps its executables and receives a small signature file for each one.

![SignBouncer shows the queue’s expected certificate and the certificate detected on the signing key](docs/screenshots/queue-certificate.png)

## Get the app

Install the x64 Windows App Runtime 2 (2.6.4 or later) and the x64 Visual C++ runtime. The signing workstation also uses PowerShell 7.6+, Git, GitHub CLI, the YubiKey Smart Card Minidriver and the Windows SDK SignTool. An existing compatible SDK installation works. [Workstation setup](docs/setup.md#prepare-the-workstation)

```powershell
winget install --id Microsoft.WindowsAppRuntime.2 --exact --architecture x64 --source winget
winget install --id Microsoft.VCRedist.2015+.x64 --exact --source winget
```

Download the signed installer or portable ZIP from the latest release. Each release includes SHA-256 checksums. The **Build and test** workflow also publishes unsigned previews for testing. [Latest signed release](../../releases/latest) · [Windows preview builds](../../actions/workflows/ci.yml)

SignBouncer stores history on your PC and sends signing decisions to GitHub. You can review what it records and how to delete it in the [privacy statement](docs/privacy.md).

To explore the real interface with sample data, open PowerShell in the extracted directory.

```powershell
.\SignBouncer.exe --demo
```

The screenshots use sample projects and illustrative update notices from the desktop demo.

## Work with several signing queues

Open **Queues** to add a private coordinator’s local checkout, select the active queue or choose which one to open at startup. An existing installation picks up its original queue automatically. **Projects**, **Archive** and the sidebar’s **Signing Key/Cert** follow the active queue. **Waiting** shows the other saved queues as well. Choose **Use queue** to review their requests for signing. [Set up and switch queues](docs/setup.md#work-with-several-signing-queues)

![Queues showing two private coordinators with one active and a startup preference](docs/screenshots/queues.png)

## Set up signing once per queue

1. In **Setup → Create or reuse a private coordinator**, create the queue with your first project and the public certificate from your signing key. On the signing PC, use **Register this worker**.
2. Create a public GitHub repository for that queue’s certificate with an initial commit on `main`. In **Setup → Queue certificate**, select the certificate on your key, enter that repository, review the fingerprint and confirm publication. Anyone can read the published certificate, including the holder’s name. The private key stays on your YubiKey.
3. For each project, use **Projects → Add project** if it is new, then **Signing environment**. Check the prefilled public certificate repository (or enter its name), configure the GitHub App and use the queue-aware release workflow. Start a rehearsal from **main**. Each project keeps this same repository address through future renewals.

**When the certificate is reissued**, insert the key, open **Signing Key/Cert → Review replacement**, compare the old and new fingerprints for the selected queues, and confirm. New builds pick up the renewed certificate automatically. Compatible worker scripts also update automatically while the active queue is listening and idle. [First-time setup](docs/setup.md#set-up-signing-in-the-app) · [Renew or migrate an existing queue](docs/setup.md#check-a-key-and-renew-a-queue-certificate)

## Connect another signing PC

On the new PC, open **Setup → Create or reuse a private coordinator** to clone the existing queue. Insert the key, choose **Register this worker**, select that checkout and confirm the worker name. Open **Signing Key/Cert** to check the key against the queue. All existing projects use the same publication on the new PC. [Illustrated setup guide](docs/setup.md#set-up-signing-in-the-app)

![The signing worker registration form](docs/screenshots/setup.png)

### Use a YubiKey over Remote Desktop

On the **client PC**, install the YubiKey Smart Card Minidriver and plug in the key. Before connecting, open **Remote Desktop Connection → Show Options → Local Resources → More…** and select **Smart cards or Windows Hello for Business**.

On the **remote Windows host** where SignBouncer runs, open PowerShell as administrator and install the minidriver with Yubico’s Remote Desktop option.

```powershell
winget install Yubico.YubiKeySmartCardMinidriver --custom "INSTALL_LEGACY_NODE=1"
```

This creates the Windows device entry that loads Yubico’s driver for the forwarded key. With a default installation, Windows can show the certificate and accept the PIN through its generic driver, yet SignTool can still fail at **Digest sign** with `0x80100004`. If you already installed the package with its defaults, one way to apply the option is to run `winget uninstall Yubico.YubiKeySmartCardMinidriver` on the remote host, then run the install command above. [Yubico’s remote installation instructions](https://docs.yubico.com/software/yubikey/tools/minidriver/md_manual_install.html#md-command-line-msi-install-label)

Check which driver Windows registered on the remote host.

```powershell
Get-ItemPropertyValue -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Cryptography\Calais\SmartCards\YubiKey Smart Card' -Name '80000001'
```

The expected value is `ykmd.dll`. Open SignBouncer normally in your RDP session to register the worker or retry a signing request.

## Manage signing projects

**Signing Key/Cert** sits above the worker details in the left sidebar. It checks the card visible to this Windows session even when the queue is empty. Open **Setup → Queue certificate** to compare the queue’s expected SHA-256 fingerprint with each certificate Windows detected on the key. You can see the holder and expiry for a different key too. If the reader fails, the queue’s expected details and the reader diagnostic help you tell which side of the comparison is missing. [Check a key and renew a queue certificate](docs/setup.md#check-a-key-and-renew-a-queue-certificate)

Open **Projects** to see which repositories may request signatures from your coordinator. Each entry lists the exact application and installer filenames it can submit. **Add project** opens the existing setup form. For a listed project, you can check its GitHub setup, configure its signing environment or start a rehearsal with the repository already filled in.

**Revoke…** lets a maintainer review the project and remove its signing permission. The change is recorded on the private coordinator. [Project permissions and outstanding runs](docs/setup.md#review-or-revoke-a-project)

![Projects showing the permitted files and setup shortcuts for two example repositories](docs/screenshots/projects.png)

## Use the worker

**App updates.** The running version appears at the bottom left, below the worker and connection status. SignBouncer checks GitHub’s latest stable release at startup and every 24 hours. Use **Setup → Register this worker → Check for app updates** to check immediately. If a newer release is available, the title bar shows its version and the sidebar opens its GitHub release page. Download and install the signed update from that page.

**Worker updates.** While the active queue is listening and idle, SignBouncer automatically installs compatible worker files from this app release on the private coordinator and syncs this PC. Your existing settings carry forward. Open **Waiting → Worker updates** to see what changed or follow a review required by your team’s GitHub rules or custom code. [Worker update guide](docs/setup.md#update-the-app-and-worker-scripts)

**Waiting** reads the release workflows in your coordinator’s project list. Open **Build** for the exact GitHub run or **Changes** to inspect its source changes. With the current worker, select several releases from the active queue to let GitHub prepare, package and verify them concurrently. While GitHub packages one installer, your worker can sign another release. One round at a time owns the YubiKey, from the named file confirmation until SignTool finishes.

On **Waiting** and **Archive**, type or paste a release title, GitHub run ID, or commit SHA into the filter. Each tab remembers its own filter while the app is open. **Clear filter** restores the full list. Filtering Waiting deselects hidden requests before you approve or reject. Archive searches across every retained page.

![A failed demo request found by its run ID, with Project setup, Retry failed job and Dismiss from Waiting actions](docs/screenshots/failed-request.png)

Each active release stays on **Waiting** with its round, filenames, numbered **Current** and **Next** steps and elapsed time. **Your action needed** appears when the signing PC presents the file confirmation. If the key stops responding after confirmation, you can keep waiting or choose **Cancel signing attempt** for that release. Use **Dismiss from Waiting** to clear a completed, unsuccessful attempt from the queue. Its outcome remains in Archive. [PIN prompts and recovery](docs/setup.md#pin-prompts)

![An approved release shows its signing round, current and next numbered steps, files and elapsed time](docs/screenshots/signing-progress.png)

**Archive** keeps completed signing attempts, including failures and cancellations. To recover a signing job, choose **Retry signing** on its latest attempt. SignBouncer asks GitHub to reuse the retained build. When the new attempt appears in **Waiting**, click **Approve** in SignBouncer. That click submits the GitHub environment approval using your login. The local file confirmation and any Windows PIN prompt follow when the files are ready. Each attempt keeps its own row, elapsed time when known, and GitHub link.

Archive defaults keep every attempt from the last **90 days** and at least the newest **120 attempts**. An entry is removed only when it exceeds both thresholds. **Setup → Archive retention** applies the same policy to shared dismissals on the updated coordinator. The minimum age is 31 days to cover GitHub's 30-day rerun window. Archive history is stored on this PC and is available offline. [Timing and retention](docs/setup.md#find-an-earlier-signing-attempt)

![Archive showing a failed authorization and a successful retry as separate attempts](docs/screenshots/archive.png)

**Trace** shows the most recent 500 events in this session, oldest first. New messages appear at the bottom. Scroll up to read or copy a line in place, then return to the bottom to resume following. Keep **All session events** selected or filter by repository, run and attempt to follow one request during bulk signing. Select text in a message, timestamp or path and use **Ctrl+C** or right-click **Copy**. **Open log file** opens the current daily log. **Open log folder** opens `%LOCALAPPDATA%\SignBouncer\logs`, where you can also find earlier days.

![SignBouncer Trace with timestamped approval, worker and packaging events](docs/screenshots/trace.png)

Trace and the daily log use the PC’s local time and UTC offset, with three digits for milliseconds, for example `2026-12-19T15:51:05.763+11:00`. In the daily log the first timestamp is when SignBouncer recorded the line. The `event=` timestamp is when the event occurred. A whole-second GitHub time displays `.000`.

## How a release is signed

| Stage | Where | What happens |
| --- | --- | --- |
| Build | Source repository, GitHub-hosted | Build the app and prepare the unsigned Inno uninstaller. SignTool generates Authenticode requests from temporary copies. The source retains the originals. |
| Review | SignBouncer | Select the release and inspect its GitHub run. The private coordinator verifies the allowed project, ref, commit, producer job, artifact and signing templates. |
| Sign | Windows worker | Sign the approved digests with the hardware key. Return detached signatures. |
| Package | Source repository, GitHub-hosted | Verify the signatures against the retained digests, attach them, obtain RFC 3161 timestamps and build the installer. Request its signature through the same worker. |
| Verify and publish | Source repository, GitHub-hosted | Check the publisher and timestamps, compare the installed contents with the approved inputs, create checksums and publish on a version tag. A manual rehearsal stops after verification. |

The source workflow controls which code it builds. Protect the source release workflow and tags, restrict writers to the private coordinator, and assign signing review to the people who can authorize a release. A signed file names its certificate holder in Windows Properties.

Before each batch, a local dialog shows the repository, branch or tag, run, attempt and every file in that batch. Choose **OK** or press **Enter** to start SignTool. Enter your PIN in the Windows prompt if it appears. Choose **Cancel** or press **Esc** to decline that batch. The packaged installer gets its own dialog. [PIN behaviour and troubleshooting](docs/setup.md#pin-prompts)

## Build or adapt SignBouncer

Build on x64 Windows 11 with Visual Studio C++ build tools, a Windows SDK and Rust 1.95 or newer. The interface uses WinUI through `windows-reactor`.

```powershell
cargo build --release --locked
.\target\release\SignBouncer.exe --demo
```

The checked-in workflows build this application and can sign its own releases through your private worker. A small, single-executable source example and the private coordinator template are included. [Source workflow example](template/source/README.md) · [Setup and release rehearsal](docs/setup.md)

SignBouncer is available under the [MIT](LICENSE-MIT) or [Apache 2.0](LICENSE-APACHE) license. The GitHub documentation screenshots have [separate attribution](docs/setup.md#screenshot-credits).
