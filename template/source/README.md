# Connect a release workflow

Use this template to connect a public project to an existing SignBouncer queue. The example builds one x64 Windows executable, requests a signature through the project's protected GitHub environment, then attaches it, adds an RFC 3161 timestamp and verifies the signed executable. The unsigned executable stays in the source project's workflow artifacts.

## Add the source workflow

### Use the queue’s public certificate

The queue owner first publishes its public certificate through **Setup → Queue certificate**. Each project connects to that publication once. Renewals then happen on the queue. In **Projects → Signing environment**, check the prefilled **Queue’s public certificate repository** or enter the repository where the queue administrator published the certificate. This sets the source repository's Actions variable `SIGNING_CERTIFICATE_REPOSITORY`. During the build the template resolves its `main` revision, reads `signbouncer/certificate.json` at that revision and verifies the public leaf's fingerprint. Retain `public.cer` and its source record with the unsigned build state for all subsequent rounds. The private signer independently enforces its current policy. Ordinary source builds need no credential for the private coordinator.

For an existing integration, adopt the updated `SigningEnvironment.ps1` and the preparation and verification steps in `release.example.yml` before setting the variable. Existing integrations use their `SIGNING_CERTIFICATE_BASE64` secret until explicitly switched. A configured queue publication must succeed. A failed fetch or fingerprint mismatch stops that build. After a cutover, prepare fresh inputs for releases that used the retired leaf.

### Install the workflow

1. Copy `Authenticode.ps1`, `SigningEnvironment.ps1` and `SigningRequest.ps1` into `template/source/` in the application repository. Keep this path so the sample bridge can find its script.
2. Copy `request-signatures.yml` to `.github/workflows/request-signatures.yml`. In a SignBouncer source checkout the original already lives in `.github/workflows/`. It ships beside this guide in a packaged download.
3. Copy `release.example.yml` to `.github/workflows/release.yml`. It is a working single-binary example for a Rust package with an x64 binary named `example-app`. Substitute your build commands and executable name in the build and verify jobs. A successful signing rehearsal leaves a verified executable in the workflow artifacts. Add your own publication job behind `needs: verify` and restrict publication to version tags.
4. In **Projects → Add project**, enter the source repository and its exact executable names, then confirm **Add project to policy**. The private coordinator records an entry like the following. The filenames and capitalization must match the upload exactly.

   ```json
   {
     "repository": "example-owner/example-app",
     "displayName": "Example App",
     "workflow": "release.yml",
     "environment": "signing",
     "batches": { "app": ["example-app.exe"] }
   }
   ```

5. In **Projects → Signing environment**, configure the source's reviewer, queue certificate repository and dispatch App. The `signing` environment holds the `SIGNING_REPOSITORY` and `SIGNING_APP_PRIVATE_KEY` secrets and the `SIGNING_APP_CLIENT_ID` variable. Give the coordinator's artifact reader Actions read access to the source. [GitHub setup and permissions](https://github.com/jlpetz/SignBouncer/blob/main/docs/setup.md#connect-github)
6. From **Projects**, choose **Rehearse… → Start rehearsal on main**, or dispatch **Release Build** from `main` on GitHub. On the signing PC, inspect the build, approve it in **Waiting**, then confirm the filenames when the local dialog opens. Check the verified artifact before tagging a production release.

From the SignBouncer installation, extracted ZIP or source checkout, this PowerShell block copies the sample into a new application checkout. Set the destination first. Existing workflow files cause the copy to stop so you can merge them by hand.

```powershell
$application = (Resolve-Path 'C:\src\example-app').Path
$source = (Resolve-Path '.\template\source').Path
$bridge = Join-Path $source 'request-signatures.yml'
if (!(Test-Path -LiteralPath $bridge)) { $bridge = (Resolve-Path '.\.github\workflows\request-signatures.yml').Path }
$workflows = [IO.Directory]::CreateDirectory((Join-Path $application '.github/workflows')).FullName
$helpers = [IO.Directory]::CreateDirectory((Join-Path $application 'template/source')).FullName
$copies = @(
    @{ From = $bridge; To = Join-Path $workflows 'request-signatures.yml' }
    @{ From = Join-Path $source 'release.example.yml'; To = Join-Path $workflows 'release.yml' }
)
foreach ($name in 'Authenticode.ps1','SigningEnvironment.ps1','SigningRequest.ps1') {
    $copies += @{ From = Join-Path $source $name; To = Join-Path $helpers $name }
}
foreach ($copy in $copies) { if (Test-Path -LiteralPath $copy.To) { throw "Review existing file $($copy.To) before merging the example." } }
foreach ($copy in $copies) { [IO.File]::Copy($copy.From, $copy.To) }
```

## Application and installer signing

SignBouncer's own `.github/workflows/release.yml` and `packaging/Release.ps1` implement both batches. The `build` job prepares app and uninstaller requests. After `sign-app / request`, `package` assembles the installer using those timestamped binaries. After `sign-setup / request`, `verify` checks the final installer, performs a silent installation and compares the installed payload with the staged files. A tag may publish after verification. The optional repository variable `SIGNING_TIMESTAMP_URL` selects the RFC 3161 service for SignBouncer releases. The default is DigiCert's public time-stamping service.

The coordinator checks the producer job, immutable artifact ID, exact filenames, source repository, commit, workflow path and run attempt. Preserve the job IDs `build` or `package`, the step named `Record signing input <artifact-id>`, the state and input artifact names, and the called job name `request`. The state includes both the original executable and its `.dig` and `.p7u` files for verification and retries. Only the allowlisted `.p7u` templates cross to the coordinator. Only `.dig.signed` signatures come back. The certificate pin in the private policy and the public certificate retained by the source build must identify the same leaf.

Protect who can modify the release workflow, create release tags, and approve the environment. The signing service validates the association between an approved run and its signing template. Determining whether the contents of that build should ship still depends on the source repository and reviewer.
