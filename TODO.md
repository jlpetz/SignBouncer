# SignBouncer development checklist

## Built for 0.2.9

- [x] **Theme.** The sidebar offers System, Light and Dark. The per-user choice persists in `queues.json` across restarts and queue changes.
- [x] **Readable timestamps.** Trace and Archive show local time to seconds using the Windows 12/24-hour preference. Daily logs retain milliseconds and UTC offsets.
- [x] **Sidebar fit.** A compact two-column navigation layout, shorter key statuses and a scrollable sidebar keep the worker, certificate, version and theme accessible on a short display.
- [x] **Demo screenshots.** One command captures four named demo states on an isolated Windows desktop. It checks the window size and can exercise the theme selector and minimum sidebar layout. [Capture the screenshots](docs/screenshot-capture.md)
- [x] **Dispatch-App permission check.** With a PEM selected, **Check project** verifies the App installation and reports excess permissions before the operator chooses to save the key.
- [x] **Setup handoffs.** After coordinator creation or cloning, Setup opens worker registration with the checkout selected. After adding a project, it opens the signing environment and prefills the queue certificate location when known.
- [x] **Native file and folder pickers.** Setup, queue registration and certificate renewal use app-owned Windows dialogs for the checkout, PEM and public certificate.
- [x] **Hosted build.** Independent PowerShell checks run alongside the Rust release build. The first signing request depends on both jobs passing.
- [x] **Waiting → Changes.** Rust looks up the previous published release in the background when the operator opens **Changes**, using the signed-in GitHub CLI. If the lookup fails or no earlier release qualifies, the app opens the selected build’s exact commit. Queue refreshes skip the release-history request.

## Potential follow-ups

- [ ] **Getting started and worker replacement.** Guide the operator from prerequisites and GitHub sign-in through a successful rehearsal. Include old-runner retirement on replacement and show which local history needs a backup.
- [ ] **Connecting projects.** Prepare a reviewable workflow change. Guide App installation, artifact access and rehearsal from SignBouncer using supported GitHub APIs and CLI actions, with browser handoffs for account consent and credential issuance.
- [ ] **Busy queues.** Measure authenticated queue polling, runner pickup and hosted packaging during multi-project signing. The hardware job rechecks the public source run, tag and commit after file confirmation and before returning signatures. Those reads share GitHub’s anonymous quota for the worker’s IP. Evaluate using the signed-in controller for fresh source checks while keeping its credentials out of the signing job.
- [ ] **Rust workstation operations.** Move individual operations into Rust where that eliminates wrapper processes, reduces update work or improves cancellation. Keep existing coordinators compatible. Validate admission, revocation and hardware confirmation before changing the signing path.
