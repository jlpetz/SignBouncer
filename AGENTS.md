# SignBouncer development

Work on one change at a time directly on `main`. Create a feature branch only when the owner explicitly asks for one for a larger feature.

The operator chooses the Windows account for manual signing. They can use their existing development desktop with the YubiKey and keep it signed in afterward. If they choose a separate signing desktop, it shares the second RDP slot with GUI testing on this server. Check `quser` before opening it and wait for the current user of that slot to finish. Keep the separate session only for the signing batch, including any installer round. When the batch finishes or is cancelled and the worker exits, sign out of the session opened for signing and verify its removal with `quser`.

The [development checklist](TODO.md) tracks the current build and potential follow-ups.

## What the operator should be able to do

Several public source projects share one private signing queue, one project allowlist and one active certificate. From the Windows worker, an operator should be able to set up a queue, connect a project, rehearse the integration, approve a build, recover a failed attempt and renew a reissued certificate. Keep that path in the app. Reuse the active queue and project in setup forms, the operator's GitHub CLI login for authorized actions, and links to GitHub where a repository owner must act. [Workstation and project setup](docs/setup.md)

A PC can also serve several trusted queues. **Waiting** shows requests across saved queues. Signing decisions, project permissions, certificate checks and archive history belong to the active queue. Preserve queue identity across background work, switches, retries and cancellation. A replacement PC should be able to clone the coordinator, register its own runner, sign in and use the existing key. Queue policy and project enrollment live in the coordinator. Local settings, archive and trace have their own lifetime. [Queue setup](docs/setup.md#work-with-several-signing-queues) · [Local data](docs/privacy.md)

## Where changes belong

PowerShell grew out of the original CLI signer. Choose workstation implementations for the work they do today. Rust can own desktop state, background operations, Windows dialogs and child-process lifetimes. Call a companion tool directly when that removes a process or a duplicated protocol and preserves its authentication and cancellation behavior. Keep the working hosted workflows and signing checks through each migration. A coordinator needs its reviewed policy and workflow entry points. Duplicating the desktop implementation there adds maintenance for every queue.

| Area | Entry points and responsibilities |
| --- | --- |
| Desktop | Rust 2024 and `windows-reactor` drive the WinUI 3 interface. `src/main.rs` owns the `Console` component and message loop. `src/views.rs` and page-specific view files render state. Follow the page modules for messages, state transitions and background results. Keep GitHub, process and card I/O off the UI thread. |
| Desktop to worker | `src/backend.rs` runs the embedded PowerShell worker through a Windows job object. Pass operator input as JSON data, keep scripts separate from arguments, and preserve structured events and cancellation. `tools/GuiWorker.ps1` is the worker entry point. |
| Setup and updates | `tools/ProjectSetup.ps1` handles coordinator, source and worker setup. `build.rs` explicitly lists the helpers and template files shipped in the executable. When changing the stock worker, check the update file list and known revision hashes in `tools/WorkerTemplate.ps1` and `tools/worker-template-history.json`, and the protocol declaration in `template/signer/signbouncer-worker.json`. Upgrades must preserve operator settings and handle customized coordinators and older clients. |
| Release integration | `template/source/` contains the single-executable example and PowerShell helpers. The reusable dispatch workflow lives at `.github/workflows/request-signatures.yml` and calls `template/source/SigningRequest.ps1`. `template/signer/` becomes the private coordinator. The example uploads a verified executable. SignBouncer's own `.github/workflows/release.yml` and `packaging/Release.ps1` add the installer round and tag-gated publication. [Source contract](template/source/README.md) · [Private worker](template/signer/README.md) |

## Signing invariants

- The source's hosted build retains the executables. Private hosted intake receives the allowlisted `.p7u` Authenticode templates. It verifies the source repository, ref, commit, run attempt, producer job, immutable artifact, filenames and pinned certificate. The signing PC receives the validated `.dig` digests and returns `.dig.signed` detached signatures. The source attaches and timestamps the signatures and verifies the signed output.
- Separate GitHub environment approval from consent to use the hardware key. Keep a local file confirmation for each round and leave PIN handling to Windows. Overlap hosted preparation, packaging and verification across selected releases while serializing access to the key. Scope retry and cancellation to the intended release and attempt.
- After file confirmation and before returning signatures, the desktop controller checks the approved source run, tag and commit again with its GitHub CLI login. The hardware job receives a fresh result bound to its exact round. Keep the operator credential on the controller. If its login is unavailable, record the fallback and require fresh anonymous evidence for the same public source. Private policy and certificate checks use the job's own read credential.
- A coordinator workflow that schedules a job on the signing PC runs as the interactive worker account and can use its GitHub CLI credentials. Source project code belongs on hosted runners. Keep the source artifact reader scoped to the intended repositories and the dispatch App installation scoped to the coordinator. Handle secrets through the existing masked inputs and GitHub secret flows.
- For renewal, keep a stable public certificate repository per queue. New builds resolve its publication at one commit and retain the leaf through verification. The private policy independently pins the active SHA-256 fingerprint. Preserve the review of old and new fingerprints, the open-run check, and recovery from an interrupted publication. [Certificate design](docs/queue-certificate-design.md)
- Read card presence and public certificates silently in the worker's interactive Windows session. Windows can retain a certificate after the card is removed. The sidebar distinguishes the queue's expected certificate from what it detects in the reader. Keep polling out of an approved signing round.

## Build and verify

Use x64 Windows with the MSVC C++ toolchain, Windows SDK, and the Rust minimum in `Cargo.toml`. The GUI needs the Windows App Runtime and VC++ runtime. Worker scripts use PowerShell 7.6+. These are the Rust checks in CI. [CI workflow](.github/workflows/ci.yml) · [Workstation dependencies](docs/setup.md#prepare-the-workstation)

```powershell
cargo fmt --all -- --check
cargo clippy --all-targets --locked -- -D warnings
cargo test --all-targets --locked
cargo build --release --locked
```

For a worker or workflow change, run the corresponding `tests/Test-*.ps1` fixtures in PowerShell 7.6+. For example, `tests/Test-SigningRounds.ps1` covers overlapping releases and scoped cancellation, and `packaging/Test-Signing.ps1` exercises detached signing with disposable keys. A manual rehearsal on `main` exercises the connected repositories and real worker through verification. When reporting a hardware check, identify the worker revision used and whether the card was connected by USB or redirected over RDP.

For interactive review, launch the requested build with synthetic data, for example `.\target\release\SignBouncer.exe --demo --page waiting`. For README screenshots, run `.\tests\Save-DemoScreenshots.ps1 -CheckLayout` after building. It captures named demo states on a separate Win32 desktop in the same Windows session. [Screenshot capture](docs/screenshot-capture.md)
