# Connect a release workflow

A source repository builds and retains the original x64 Windows executables. Its protected GitHub environment requests hardware signatures from the coordinator. The source workflow attaches each signature to a copy of the same executable, adds an RFC 3161 timestamp, verifies the certificate and checks that the underlying executable bytes are intact.

## Add the source workflow

### Use the queue’s public certificate

In **Projects → Signing environment**, set the **Queue’s public certificate repository** to the repository where the queue administrator published the public certificate. This sets the source repository's Actions variable `SIGNING_CERTIFICATE_REPOSITORY`. During the build the template resolves its `main` revision, reads `signbouncer/certificate.json` at that revision and verifies the public leaf's fingerprint. Retain `public.cer` and its source record with the unsigned build state for all subsequent rounds. The private signer independently enforces its current policy. Ordinary source builds need no credential for the private coordinator.

For an existing integration, adopt the updated `SigningEnvironment.ps1` and the preparation and verification steps in `release.example.yml` before setting the variable. Existing integrations use their `SIGNING_CERTIFICATE_BASE64` secret until explicitly switched. A configured queue publication must succeed. A failed fetch or fingerprint mismatch stops that build. After a cutover, prepare fresh inputs for releases that used the retired leaf.

### Install the workflow

1. Copy `Authenticode.ps1`, `SigningEnvironment.ps1` and `SigningRequest.ps1` into `template/source/` in the application repository. Keep this path so the sample bridge can find its script.
2. Copy `request-signatures.yml` to `.github/workflows/request-signatures.yml`. In a SignBouncer source checkout the original already lives in `.github/workflows/`. It ships beside this guide in a packaged download.
3. Copy `release.example.yml` to `.github/workflows/release.yml`. It is a working single-binary example for a Rust package with an x64 binary named `example-app`. Substitute your build commands and executable name in the build and verify jobs. A successful signing rehearsal leaves a verified executable in the workflow artifacts. Add your own publication job behind `needs: verify` and restrict publication to version tags.
4. In the coordinator's private `signing-projects.json`, add the canonical source repository name, workflow filename, environment, display name and batch names. The example uses the following entry in the top-level JSON array. The filename and capitalization must match the upload exactly.

```json
{
  "repository": "example-owner/example-app",
  "displayName": "Example App",
  "workflow": "release.yml",
  "environment": "signing",
  "batches": { "app": ["example-app.exe"] }
}
```

5. Follow SignBouncer's setup guide to protect the source environment and provision the GitHub App. Choose the queue’s public certificate repository during setup. For a project still using its own public certificate, setup stores the DER leaf in the `SIGNING_CERTIFICATE_BASE64` repository secret. The `signing` environment holds the `SIGNING_REPOSITORY` and `SIGNING_APP_PRIVATE_KEY` secrets and the `SIGNING_APP_CLIENT_ID` variable. Configure the coordinator's read credential for the new source repository. The source owner can be different from the signing owner.
6. Start the worker, then dispatch **Release Build** from `main`. Approve the selected request on the worker. Check the verified artifact before tagging a production release.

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

The coordinator checks the producer job, immutable artifact ID, exact filenames, source repository, commit, workflow path and run attempt. Preserve the job IDs `build` or `package`, the step named `Record signing input <artifact-id>`, the state and input artifact names, and the called job name `request`. The state includes both the original executable and its `.dig` and `.p7u` files for verification and retries. Only the allowlisted `.p7u` templates cross to the coordinator. Only `.dig.signed` signatures come back. The certificate pin in the private policy and the public certificate provisioned on the source must identify the same leaf.

Protect who can modify the release workflow, create release tags, and approve the environment. The signing service validates the association between an approved run and its signing template. Determining whether the contents of that build should ship still depends on the source repository and reviewer.
