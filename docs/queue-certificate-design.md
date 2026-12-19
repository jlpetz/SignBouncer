# Queue certificate readiness and renewal

A signing PC can connect to several private coordinators. Each queue authorizes its own release projects and has its own active certificate. Each project can adopt the queue’s public certificate location once, then pick up future renewals without changing its workflow or secrets. [Setup and renewal](setup.md#check-a-key-and-renew-a-queue-certificate)

## How the sidebar determines readiness

Windows keeps certificates after a card is removed. SignBouncer polls each reader in the worker’s interactive Windows session and reads the public certificates from cards currently present. It requests silent access and pauses polling for an approved signing operation. This also applies to readers redirected into a Remote Desktop session. [Windows reader status](https://learn.microsoft.com/en-us/windows/win32/api/winscard/nf-winscard-scardgetstatuschangew) · [Silent provider access](https://learn.microsoft.com/en-us/windows/win32/api/wincrypt/nf-wincrypt-cryptacquirecontextw)

| Sidebar status | What SignBouncer checked |
| --- | --- |
| No key detected | Windows reported no card in the session’s readers. |
| No signing certificate found | Windows could read the card and found no supported RSA code-signing leaf. |
| Queue certificate mismatch | Windows read a signing certificate and its SHA-256 fingerprint differs from the queue’s. Open **Signing Key/Cert** to compare the two fingerprints. |
| Key detected · certificate unreadable | Windows saw a card in the reader but could not read its signing certificate. **View reader diagnostic** shows the Windows error. |
| Smart-card reader unavailable | Windows could not establish the presence of a card. Open the reader diagnostic for details. |
| Certificate check incomplete | Windows read some certificates and a reader error prevented a complete comparison. |
| Ready to sign for queue | An inserted card matches the active certificate and its validity dates. The worker checks its registration, tools, local policy, Windows certificate association and connection. A managed queue also checks the published certificate. |

The sidebar shows the holder, abbreviated fingerprint and expiry of a certificate read from a key, including one issued to a different signer. With no readable certificate, the sidebar labels any available metadata **Expected by queue**. **Signing Key/Cert** opens the full expected fingerprint, the certificates detected in this Windows session, their validity dates, and any reader diagnostic. A queue with only a fingerprint can get matching public metadata from the signing user’s Windows certificate store. A current reader observation is required for readiness. Windows may still require a PIN or touch when an approved signing operation first uses the private key.

## Where the certificate lives

The private coordinator stores the active certificate and its SHA-256 fingerprint in `signing-policy.json`. Projects only need the public leaf to prepare signing inputs. The administrator chooses a public GitHub repository for that queue. Each publication contains the public DER certificate, fingerprint, a queue ID and a format version. The queue ID is derived from the coordinator repository’s GitHub ID, so a certificate renewal or a worker PC change preserves it.

A migrated source workflow reads the public repository name from its `SIGNING_CERTIFICATE_REPOSITORY` variable. For a new release, it resolves the repository’s `main` commit once and reads `signbouncer/certificate.json` at that exact commit. The release retains the public certificate with its build artifacts through signing, packaging and final verification. The private worker independently checks the allowlist and active fingerprint before using the key and before returning signatures. [Source workflow](../template/source/release.example.yml) · [Worker signing checks](../template/signer/Invoke-SigningBatch.ps1)

## What happens during renewal

1. The operator selects a certificate on the card or opens an exported public certificate. The GUI presents the queue, the current and proposed fingerprints, their validity dates when available, and the publication destination. It checks the inserted card again at confirmation.
2. Before replacing the active certificate, the coordinator lists open release and signing runs. Finish or cancel them using the normal release controls. A build that already prepared its requests with a retired certificate needs fresh inputs.
3. The tool stages the public certificate under its fingerprint, updates the private policy from the reviewed commit, then updates the public file read by builds. A concurrent change to the reviewed policy stops the update. Publication is verified against the active private fingerprint.
4. If the private policy changed successfully but publication was interrupted, review the same active certificate to finish. This repair can proceed while runs are waiting because it republishes the already-active certificate. Finish the initial migration with a rehearsal.

For a shared reissue, select the queues that will use the new certificate. Review each previous fingerprint, proposed certificate and destination before confirming the eligible queues. Each queue commits independently. Results identify the queues that completed, those that need attention and those skipped. Recheck remaining queues after resolving the issue. [Multi-queue setup](setup.md#work-with-several-signing-queues)
