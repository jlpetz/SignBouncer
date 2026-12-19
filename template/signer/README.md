# Private release signer

Keep this repository private, set its default branch to `main`, and limit write access to trusted signing maintainers. Anyone who can change a workflow in this repository can schedule code on its Windows runner while it is connected. Protect `main` and review workflow and policy changes before merging them. A valid signature identifies the publisher of the bytes produced by the approved workflow. Review the source commit and build before approving those bytes.

## First setup

Use **Setup → Create or reuse a private coordinator**, then **Setup → Queue certificate** to publish the public signing certificate in a public repository dedicated to this queue. Connect each source through **Projects → Signing environment** using that same public repository address. At renewal, replace the certificate from the queue once. [Set up signing in the app](https://github.com/jlpetz/SignBouncer/blob/main/docs/setup.md#set-up-signing-in-the-app)

### Scripted coordinator setup

1. Create a private repository with an empty `main` branch or clone a new empty repository. From the public SignBouncer checkout, generate the private repository files. Set the executable names to the exact names your release produces. Omit `-InstallerFile` for an application without an installer.

   ```powershell
   .\tools\Initialize-Signer.ps1 -Destination ..\private-signer -Coordinator "example-owner/private-signer" -SourceRepository "example-owner/example-app" -AppFiles "example-app.exe" -InstallerFile "setup.exe" -CertificatePath .\public.cer
   ```

   You can pass `-CertificateSha256` with the 64-digit SHA-256 fingerprint of the public RSA code-signing leaf instead of `-CertificatePath`. Review the generated settings, commit them and push to private `main`. Your repository contains the PowerShell worker, its signing policy and project settings, the `signbouncer-worker.json` compatibility declaration and `.github/workflows/sign.yml`.

2. On GitHub, create a GitHub App with repository **Actions — Read and write** and **Contents — Read-only**. Leave webhooks disabled. Install the App only on the private coordinator. The source release job uses its short-lived installation token to dispatch a signing request, follow it and download the result. Each source owner should use an App dedicated to their trust relationship with the coordinator. The private signer owner authorizes its installation. [GitHub App settings](https://github.com/settings/apps)

3. Put a source reader in the private coordinator's Actions secrets. For the example, the secret name is `SIGNING_SOURCE_READ_TOKEN`. The token needs **Actions — Read-only** on the selected public application repository to download its signing templates. GitHub's mandatory metadata read is sufficient for repository metadata. A source owner or collaborator who can get this access can supply the value. Use the GitHub CLI's hidden input.

   ```powershell
   gh secret set SIGNING_SOURCE_READ_TOKEN --repo example-owner/private-signer
   ```

4. Use **Setup → Queue certificate** to publish the queue certificate first. In the application repository, integrate the public project's `template/source` workflow. Its owner runs `tools/Configure-Source.ps1` with the coordinator repository, App client ID, `-CertificateRepository 'example-owner/signing-certificates'` and App PEM. This configures the protected `signing` environment and reviewer. Keep the environment accessible only to reviewed `main` and release tags. For split ownership, the private owner may perform the secret-writing step using authorized access to that environment, or securely hand the dedicated App key to the source owner. Every holder of the App key can exercise its installed repository permissions.

## Connect a Windows worker

Use Windows x64, PowerShell 7.6+, Git and GitHub CLI. Windows Terminal provides a convenient CLI. Insert the provisioned YubiKey with the RSA code-signing certificate. Its certificate and private-key association must be visible under the current account's `Cert:\CurrentUser\My`. The Microsoft-signed Windows SDK SignTool and the YubiKey Smart Card Minidriver are required. YubiKey Manager CLI and Authenticator are optional.

```powershell
winget install --id Microsoft.PowerShell --exact
winget install --id Git.Git --exact
winget install --id GitHub.cli --exact
```

From a normal PowerShell 7.6+ desktop window, authenticate once and clone the private coordinator.

```powershell
gh auth login --hostname github.com --git-protocol https --web
gh repo clone example-owner/private-signer
cd private-signer
.\SigningWorker.ps1 -Mode Check
```

If SignTool or the minidriver is missing, run the following from that checkout in an **elevated** PowerShell 7.6+ window. Install checks the existing SDK first and downloads only the missing prerequisite, then verifies its publisher and pinned installer hash. Return to the normal desktop window afterward.

```powershell
.\SigningWorker.ps1 -Mode Install
```

In SignBouncer, open **Setup**, select the **private** local checkout and enter a runner name. The default is the Windows computer name. Save and check the worker. With a GitHub CLI login that can administer repository runners, the worker obtains its own short-lived registration token. Setup reuses a matching registration. For registration by an administrator other than the operator, the administrator can provide one registration token for the following interactive CLI command. The registration prompt masks the token. [Repository runner registration](https://docs.github.com/actions/hosting-your-own-runners/managing-self-hosted-runners/adding-self-hosted-runners)

```powershell
.\SigningWorker.ps1 -Mode Register -WorkerName $env:COMPUTERNAME
```

Registration and listener startup check the coordinator’s exact name and private visibility using the Windows account’s stored GitHub CLI login. If that login is missing or expired, the worker logs a warning and checks for GitHub’s anonymous 404 response. A permission error or rate limit stops the check.

The `storageDirectory` setting names the folder under `%LOCALAPPDATA%` that holds the runner registration. Use a distinct folder for each coordinator and match the runner label in `signing-host.json` and `.github/workflows/sign.yml`. Open SignBouncer in the Windows account that owns the registration and the token's certificate. In **Waiting**, select one or more releases from the active queue and choose **Approve…**. One attended listener handles that selection. The key signs one confirmed round at a time. Keep one signing PC active per coordinator when using the shared runner label. A CLI session can also select requests with `.\SigningWorker.ps1`.

On a replacement PC, clone this coordinator and register a new runner. Remove the former runner in the coordinator's **Settings → Actions → Runners** before reusing its name. Insert the existing YubiKey, check **Signing Key/Cert** and rehearse a source release from `main`. The queue's policy and source credentials are already in GitHub. Each PC has its own runner credentials and local archive.

## Maintain the private coordinator

Start SignBouncer and leave listening on. While the active worker is idle, the app compares its bundled worker files with private `main`. A maintainer's app applies compatible updates and syncs the checkout. Other PCs automatically download the accepted revision. Open **Setup → Worker script updates** to see the result. For a CLI-only worker, run `git pull --ff-only` in the checkout between signing sessions.

SignBouncer recognizes published versions of the managed scripts and signing workflow. It adds missing private settings that have documented defaults and preserves configured values. Your team owns the project allowlist, certificate choices, credentials and machine settings. If a GitHub rule requires review or your edits conflict with a managed file, the updates screen identifies the reason and provides the review action.

`signbouncer-worker.json` declares the template version, minimum compatible app and worker protocol. A desktop at least as new as the declared template and minimum app can use the worker when it supports that protocol. Older coordinators created without a declaration can still connect. After adapting worker scripts by hand, review your declaration alongside the code. The app checks both the local revision and private `main` before signing. [SignBouncer setup and update guide](https://github.com/jlpetz/SignBouncer/blob/main/docs/setup.md#update-the-app-and-worker-scripts)

### Move a customized coordinator to the bundled worker

1. **Check every source project’s signing request.** The bundled workflow expects `source_repository` to contain the exact `owner/repository`, plus the source run ID, attempt, batch, artifact ID and `digest-v1` format. The source polls the private run ID returned by dispatch and verifies the title `owner/repository RUN/ATTEMPT BATCH`. A source that omits its repository or expects a short project name needs a bridge update. [Source request example](https://github.com/jlpetz/SignBouncer/blob/main/template/source/SigningRequest.ps1)
2. **Finish releases started with the previous bridge.** Schedule the switch between releases. A release waiting for approval, or still packaging its installer, may dispatch another signing job using its original bridge. For a cancelled release, start a fresh rehearsal from the updated source revision.
3. **Review the complete worker in one private change.** Preserve `signing-host.json`, `signing-projects.json`, `signing-policy.json`, the runner labels, existing repository secrets and approvals. Check that the workflow, listener and signing scripts agree on the selected repository, run and attempt. If the operator approves in one Windows account and launches the listener under a second account, keep that launcher and its matching worker until you have tested the same account separation. The bundled GUI uses the interactive Windows account that starts it.
4. **Rehearse the handoff.** For the first test, use a rehearsal with the actual release stages. Confirm the chosen repository and files on the intended Windows desktop, verify the returned signatures, and include the installer round if the project has one. With a separate-account launcher, also check that the signing account receives only the selected release identity and the operator retains control of GitHub approval.

## Review and sign

The Waiting list shows matching live approval gates and recoverable signing failures for retained source builds from the preceding 30 days. It shows submission and waiting times, the expected filenames and links to the release run and changes. An approval covers the selected attempt's application batch and configured follow-up installer. With the desktop app, GitHub can prepare another selected release while it packages the first. The worker shows one local confirmation and uses the key for one batch at a time. **Cancel signing job…** applies to the named release. **Reject** declines a waiting GitHub approval.

When the signing digests are ready on the worker, a desktop dialog shows the source repository, branch or tag, run, attempt and all executable names in this batch. Choose **OK** or press **Enter** to start SignTool. Choose **Cancel** or press **Esc** to fail this step before key use. The packaged installer gets a separate dialog. Windows may reuse a PIN or prompt more than once. Enter the PIN in the Windows prompt and touch the key if requested.

The source's GitHub-hosted runner retains its original executables and unsigned Authenticode templates. Private hosted intake checks the source project, producer job, immutable artifact ID, checksum, exact file names, commit and attempt. It validates the certificate and signed attributes in each template, then supplies only the validated digests to the selected worker. The YubiKey signs those digests and the worker verifies the RSA signatures. The source receives only detached signatures, applies them to its own binaries, timestamps and verifies before publishing. During installer builds the listener waits while the source packages the signed application.

## Shared dismissals

In the desktop app, **Dismiss from Waiting** hides a failed signing attempt for every worker using this coordinator. To recover it later, choose **Archive → Retry signing**. GitHub can reuse the retained build for a new attempt within its 30-day rerun window. When it appears on **Waiting**, choose **Approve** in SignBouncer to grant its GitHub environment approval. The original attempt stays in Archive, and the new attempt gets its own file confirmation.

The first dismissal or change to the default retention settings creates the private `signbouncer-state` branch automatically. Its only file is `dismissals.json`. Reading it uses the coordinator's existing Contents read access. An operator who dismisses a request or changes retention needs Contents write access and permission to create and fast-forward this branch. Use your ordinary review and protection rules for `main`. Each dismissal commit records its author, time, source run and attempt.

**Setup → Archive retention** controls history and shared dismissal retention. The defaults keep every dismissal from the last 90 days and at least the most recent 120 dismissals. An entry is removed only when both limits are exceeded. The minimum of 31 days covers the queue's 30-day retry window for every dismissed attempt. This works across desktops even when one PC loses its local Archive. Dismissal age starts at dismissal. On each read the worker ignores expired, excess markers. The next change compacts the shared JSON file, and the branch's Git history preserves the audit record.

## Manage signing projects

Open **Projects** in SignBouncer to review which repositories and filenames the coordinator authorizes. **Revoke** removes one project from private `main` and preserves its signing history. The v0.2.3 worker checks this policy when it picks up a batch, after the operator confirms the files, and before it returns the signatures. The private job uses its own short-lived, read-only GitHub token for these checks.

When upgrading an existing coordinator, cancel any outstanding private signing runs dispatched under the previous workflow before revoking a project. GitHub runs the workflow version recorded at dispatch. A signature produced by an operation that already started cannot be withdrawn.

### Add another project

In **Projects → Add project**, enter the public repository and its exact executable names, then confirm **Add project to policy**. Open that project's **Signing environment** to connect its workflow to the queue's public certificate and dispatch App. Choose **Rehearse…** to test the integration. [Project setup](https://github.com/jlpetz/SignBouncer/blob/main/docs/setup.md#set-up-signing-in-the-app)

For manual configuration, add an entry in `signing-projects.json` on private `main` using the first project as an example. Set `repository` to its exact GitHub slug, `workflow` to its release workflow filename, and `batches.app` and optional `batches.setup` to flat executable names. Each project needs a compatible source workflow and protected environment.

With the 0.2.9 desktop and worker files, the hardware job asks the local controller for a fresh check after you confirm the files and again before returning signatures. The controller uses the operator’s stored GitHub CLI login to check the public repository, workflow run, attempt, tag and commit against its approved selection. The job receives the result for its round. A missing or expired login produces a warning in Trace and the job log, then the job performs the public checks anonymously. A moved tag, changed attempt, denied request or rate limit stops the check. Standalone launchers without the desktop controller use the anonymous path and record it in the job log.

For a source under another resource owner, create a separate least-privilege source-reader token. Set that project's `sourceTokenSecret` to a distinct name such as `SIGNING_SOURCE_READ_TOKEN_PARTNER` and save the value under the same name on this coordinator. The permission is scoped to selected repositories of that owner. Only hosted intake receives the selected secret.

```powershell
gh secret set SIGNING_SOURCE_READ_TOKEN_PARTNER --repo example-owner/private-signer
```

## Renew the source reader

Private intake reports the source reader's expiry when GitHub includes it in the response. It warns below 30 days; a missing expiration header reports an unknown date. If **Validate the public release and unpack allowlisted data** reports **GitHub rejected SIGNING_SOURCE_READ_TOKEN (HTTP 401 Bad credentials)**, the token's owner should regenerate it, replace the project's configured private repository secret and reopen the signing job from Waiting when eligible. The CLI's stored login and GitHub App key have separate lifecycles. [Fine-grained token settings](https://github.com/settings/personal-access-tokens)

## Renew the certificate

For a queue with managed certificates, open **Setup → Queue certificate**, review the new leaf from the key, then confirm the named queue. The app updates the private policy and the queue's published public certificate. The app updates its own clean checkout when it can. Other signing PCs synchronize while the queue is active, listening and idle. A source workflow that uses the queue's certificate repository automatically uses the new leaf for its next build. A legacy workflow that still reads a local certificate or per-project secret needs that copy updated or its workflow migrated. [Migration and renewal](https://github.com/jlpetz/SignBouncer/blob/main/docs/setup.md#check-a-key-and-renew-a-queue-certificate)

The worker checks validity at use, reports calendar age and time remaining, and requests a native acknowledgement after the configured age or expiry thresholds. An expired certificate blocks signing. The source's RFC 3161 timestamp records the signing time for later verification.
