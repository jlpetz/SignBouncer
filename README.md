# SignBouncer

![SignBouncer](docs/images/signbouncer-banner.svg)

A Windows 11 desktop app for signing GitHub releases with a YubiKey. Open **Waiting**, review the build and its changes, select one or more releases, then approve. When a signing request is ready on your PC, the worker shows which files will use the key. The application repository keeps its executables and receives a small signature file for each one.

![SignBouncer Waiting queue with two projects, separate waiting and submission times, and build links](docs/screenshots/waiting.png)

## Get the app

Install the x64 Windows App Runtime 2 (2.6.4 or later) and the x64 Visual C++ runtime. The signing workstation also uses PowerShell 7.6+, Git, GitHub CLI, the YubiKey Smart Card Minidriver and the Windows SDK SignTool. An existing compatible SDK installation works. [Workstation setup](docs/setup.md#prepare-the-workstation)

```powershell
winget install --id Microsoft.WindowsAppRuntime.2 --exact --architecture x64 --source winget
winget install --id Microsoft.VCRedist.2015+.x64 --exact --source winget
```

Versioned releases provide a signed installer, a portable ZIP and SHA-256 checksums. Before the first hardware-signed release, the **Build and test** workflow provides an explicitly unsigned preview. Download its artifact, extract the inner ZIP, and keep the `tools` folder beside `signbouncer.exe`. [Releases](../../releases) · [Windows preview builds](../../actions/workflows/ci.yml)

To explore the real interface with sample data, open PowerShell in the extracted directory.

```powershell
.\signbouncer.exe --demo
```

## Connect a worker

If your team already has a compatible private coordinator, open **Setup**, select its trusted local checkout, keep the suggested computer name or enter a worker name, and connect. Use the Windows account that has the certificate, runner and GitHub CLI login. To bring a new project or workstation online, follow the [illustrated setup guide](docs/setup.md).

![SignBouncer Setup showing the private checkout path and editable worker name](docs/screenshots/setup.png)

**Waiting** includes new signing requests and failed signing jobs whose original build can still be reused. Open **Build** for the exact GitHub run or **Changes** to inspect its source changes. Review the selected repository, release and attempt before confirming a batch. The worker processes the selected releases in sequence. Rejecting a request records a failed review on GitHub. Leaving it in Waiting lets you decide later.

**Trace** shows approval, GitHub dispatch, the hardware step, packaging and the final result. The signing computer writes the trace under `%LOCALAPPDATA%\SignBouncer\logs`. **Setup** stores the worker name and checkout path in `%LOCALAPPDATA%\SignBouncer\settings.json`.

![SignBouncer Trace with timestamped approval, worker and packaging events](docs/screenshots/trace.png)

## How a release is signed

| Stage | Where | What happens |
| --- | --- | --- |
| Build | Source repository, GitHub-hosted | Build the app and prepare the unsigned Inno uninstaller. SignTool generates Authenticode requests from temporary copies. The source retains the originals. |
| Review | SignBouncer | Select the release and inspect its GitHub run. The private coordinator verifies the allowed project, ref, commit, producer job, artifact and signing templates. |
| Sign | Windows worker | Sign the approved digests with the hardware key. Return detached signatures. |
| Package | Source repository, GitHub-hosted | Verify the signatures against the retained digests, attach them, obtain RFC 3161 timestamps and build the installer. Request its signature through the same worker. |
| Verify and publish | Source repository, GitHub-hosted | Check the publisher and timestamps, compare the installed contents with the approved inputs, create checksums and publish on a version tag. A manual rehearsal stops after verification. |

The source workflow controls which code it builds. Protect the source release workflow and tags, restrict writers to the private coordinator, and assign signing review to the people who can authorize a release. A signed file names its certificate holder in Windows Properties.

Before each batch, a local dialog shows the repository, branch or tag, run, attempt and every file in that batch. Choose **OK** or press **Enter** to start SignTool. Enter your PIN in the Windows prompt if it appears. Choose **Cancel** or press **Esc** to stop before using the key. For a bulk approval, cancellation also stops the remaining selections. The packaged installer gets its own dialog. [PIN behaviour and troubleshooting](docs/setup.md#pin-prompts)

## Build or adapt SignBouncer

Build on x64 Windows 11 with Visual Studio C++ build tools, a Windows SDK and Rust 1.95 or newer. The interface uses WinUI through `windows-reactor`.

```powershell
cargo build --release --locked
.\target\release\signbouncer.exe --demo
```

The checked-in workflows build this application and can sign its own releases through your private worker. A small, single-executable source example and the private coordinator template are included. [Source workflow example](template/source/README.md) · [Setup and release rehearsal](docs/setup.md)

SignBouncer is available under the [MIT](LICENSE-MIT) or [Apache 2.0](LICENSE-APACHE) license. The GitHub documentation screenshots have [separate attribution](docs/setup.md#screenshot-credits).
