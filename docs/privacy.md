# SignBouncer privacy statement

SignBouncer uses your GitHub account and signing workstation to show release requests, record decisions and sign the files you approve. The publisher operates no analytics or crash-reporting service for the app.

## On your signing PC

SignBouncer keeps these files under `%LOCALAPPDATA%\SignBouncer` for the Windows account running the app.

| File | What it contains and why |
| --- | --- |
| `queues.json` | The private coordinator names, local checkout paths, worker names, runner storage directory names, startup preference, app theme and sidebar style saved for this Windows user. When upgrading, SignBouncer imports the worker in the previous `settings.json`. |
| `archive.json` for the original queue, or `queues\…\archive.json` for other queues | Repository and release names, branch or tag, commit, run and attempt numbers, build links, filenames, outcome, failed step and available approval and completion times. **Archive** uses these to show what happened to a release and how long it took. |
| `logs\YYYY-MM-DD.log` | Timestamped worker activity, queue names and errors for troubleshooting. Logs can identify projects, builds, accounts or local paths. **Trace → Open log folder** shows the files. Review a log before sharing it with anyone. |

These JSON and text files are readable by anyone with access to them on the PC or in a backup.

## GitHub and other services

The sidebar reads public certificate details from smart cards visible to your Windows session. If you confirm a queue certificate change, SignBouncer writes the public leaf, fingerprint and queue identifier to the public GitHub repository you select and saves the active policy in the private coordinator. The public repository and its history can be read by anyone, including the holder details in the certificate. Local card detection does not publish a certificate.

- **GitHub.** Connecting a worker registers its name with your private coordinator. SignBouncer reads workflow runs and submits your decisions through GitHub. GitHub associates approvals and rejections with your account. The coordinator records shared dismissals so other workers can hide the same failed request. People with access to the relevant repositories can see their workflow records. Records in a public source repository may be visible to anyone. [GitHub privacy statement](https://docs.github.com/en/site-policy/privacy-policies/github-general-privacy-statement)
- **Signing.** The source workflow retains its executables and sends signing requests containing digests and file information through GitHub. The worker returns signatures. The source workflow sends a digest to its configured timestamp authority. Anyone who receives a signed file can inspect its public certificate, which may identify the signer by legal name, organization and locality. The hardware signing key stays on the YubiKey. Windows handles any PIN prompt.
- **Setup.** If you choose **Save verified App key**, GitHub CLI stores the selected GitHub App key as a secret in the source repository’s signing environment. You manage the original PEM file. **Save artifact reader** stores the supplied token as a secret in the private coordinator. Worker setup can download the runner from GitHub and missing signing tools from Microsoft or Yubico.
- **Update checks.** On a normal launch and every 24 hours while open, the app checks GitHub for a new SignBouncer release. GitHub receives the connection IP address and the `SignBouncer` user-agent. The update request contains no archive entries, logs or credentials. While the active signing queue is listening and idle, the app also checks its private coordinator. Depending on your GitHub permissions, it can publish compatible bundled worker files and missing settings defaults to that repository and download the accepted revision to this PC.

Choose **Waiting → Pause listening** to pause queue polling. You choose which releases to approve or reject. To explore a sample queue without connecting to GitHub, launch `SignBouncer.exe --demo`.

## Retention and deletion

Use **Setup → Archive retention** to change the defaults of **90 days and 120 records**. A completed entry is pruned only when it is both older than the age limit and outside the newest records. A quiet worker can therefore keep its last 120 entries indefinitely. The minimum age is 31 days. The same limits apply to the coordinator’s current shared dismissal list. Daily trace logs stay on disk until you delete them.

To erase a queue’s local history, close SignBouncer and delete its `archive.json`. The original queue’s file is directly under `%LOCALAPPDATA%\SignBouncer`. Other queues each have one under `queues`. Delete any daily logs you also want to remove. **Queues → Remove from this PC** forgets a queue but preserves its archive and checkout. To reset all local settings and history, delete `%LOCALAPPDATA%\SignBouncer`. If you used an early preview, also remove its `settings.json` and `logs` under `%LOCALAPPDATA%\SigningApp` to prevent the app from importing them again. Uninstalling leaves per-user data on the PC. Reconnecting can restore history still available on GitHub.

The private checkout, runner registration and credentials have separate lifetimes. To retire a worker, remove it under **Settings → Actions → Runners** in the private repository, then remove its local runner files and checkout when you no longer need them. Repository administrators manage GitHub workflow runs, artifacts, secrets and access there. Earlier Git commits can retain shared dismissals after they leave the current list. For a question about a particular signing record, contact the administrator of the repository that owns the run.
