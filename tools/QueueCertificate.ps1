#Requires -Version 7.6
# Loaded by the embedded ProjectSetup entry point. Only the GUI's reviewed public DER is accepted here.
. "$PSScriptRoot/../template/signer/SigningTools.ps1"

function Read-QueueLeaf([string]$Encoded, [string]$Sha256) {
    if ($Sha256 -cnotmatch '\A[0-9A-Fa-f]{64}\z' -or !$Encoded -or $Encoded.Length -gt 87384) { throw 'Invalid public certificate or fingerprint.' }
    try {
        $bytes = [Convert]::FromBase64String($Encoded)
        if ($bytes.Length -gt 64KB) { throw 'Public leaf too large.' }
        $leaf = [Security.Cryptography.X509Certificates.X509CertificateLoader]::LoadCertificate($bytes)
    } catch { throw 'Choose a public DER-encoded code-signing certificate.' }
    try {
        $hash = $leaf.GetCertHashString('SHA256')
        if ([Convert]::ToBase64String($leaf.RawData) -cne $Encoded -or $hash -ine $Sha256) {
            throw 'The public certificate bytes do not match the reviewed SHA-256 fingerprint.'
        }
        $rsa = [Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPublicKey($leaf)
        try {
            if (!$rsa -or $rsa.KeySize -lt 2048 -or
                '1.3.6.1.5.5.7.3.3' -notin @($leaf.Extensions['2.5.29.37'].EnhancedKeyUsages.Value) -or
                $leaf.Extensions['2.5.29.19'].CertificateAuthority) {
                throw 'Choose the public leaf certificate of an RSA code-signing key.'
            }
        } finally { if ($rsa) { $rsa.Dispose() } }
        return @{sha256=$hash; holder=$leaf.GetNameInfo('SimpleName',$false)
            notBefore=$leaf.NotBefore.ToUniversalTime().ToString('o'); notAfter=$leaf.NotAfter.ToUniversalTime().ToString('o')}
    } finally { $leaf.Dispose() }
}

function Get-QueueFile([string]$Repo, [string]$Path, [string]$Revision, [switch]$AllowMissing) {
    $item = Get-Resource "repos/$Repo/contents/${Path}?ref=$Revision" -AllowMissing:$AllowMissing
    if (!$item -and $AllowMissing) { return }
    if ($item.type -cne 'file' -or $item.path -cne $Path -or $item.sha -cnotmatch '\A[a-f0-9]{40}\z' -or
        $item.encoding -cne 'base64' -or $item.size -le 0 -or $item.size -gt 256KB) {
        throw "Expected an ordinary file at $Repo/$Path."
    }
    $bytes = [Convert]::FromBase64String($item.content)
    if ($bytes.Length -ne $item.size) { throw "Incomplete $Path received from GitHub." }
    $content = [Text.UTF8Encoding]::new($false,$true).GetString($bytes).TrimStart([char]0xfeff)
    return @{sha=$item.sha; text=$content}
}

function Get-QueueMain([string]$Repo) {
    $ref = Get-Resource "repos/$Repo/git/ref/heads/main"
    if ($ref.ref -cne 'refs/heads/main' -or $ref.object.type -cne 'commit' -or $ref.object.sha -cnotmatch '\A[a-f0-9]{40}\z') {
        throw "Cannot verify the main revision of $Repo."
    }
    return $ref.object.sha
}

# Commit one ordinary text file against the EXACT reviewed main revision. A concurrent push or protected branch rejects the ref update.
function Write-QueueCommit([string]$Repo, [string]$Head, [string]$Path, [string]$Content, [string]$Message) {
    $api = "repos/$Repo/git"
    $base = Get-Resource "$api/commits/$Head"
    if ($base.sha -cne $Head -or $base.tree.sha -cnotmatch '\A[a-f0-9]{40}\z') { throw 'Could not verify the reviewed Git tree.' }
    $body = @{base_tree=$base.tree.sha; tree=@(@{path=$Path; type='blob'; mode='100644'; content=$Content})} | ConvertTo-Json -Compress -Depth 5
    $tree = Invoke-GitHub @('api','--method','POST',"$api/trees",'--input','-') $body | ConvertFrom-Json
    if ($tree.sha -cnotmatch '\A[a-f0-9]{40}\z') { throw 'Could not create the reviewed certificate tree.' }
    $body = @{parents=@($Head); tree=$tree.sha; message=$Message} | ConvertTo-Json -Compress
    $commit = Invoke-GitHub @('api','--method','POST',"$api/commits",'--input','-') $body | ConvertFrom-Json
    if ($commit.sha -cnotmatch '\A[a-f0-9]{40}\z' -or $commit.parents.Count -ne 1 -or $commit.parents[0].sha -cne $Head) {
        throw 'Could not verify the reviewed certificate commit.'
    }
    $body = @{sha=$commit.sha; force=$false} | ConvertTo-Json -Compress
    $ref = Invoke-GitHub @('api','--method','PATCH',"$api/refs/heads/main",'--input','-') $body | ConvertFrom-Json
    if ($ref.ref -cne 'refs/heads/main' -or $ref.object.sha -cne $commit.sha) {
        throw 'Could not verify the certificate change on main. Refresh the queue before retrying.'
    }
    return $commit.sha
}

function Get-QueueWorkerStatus($Form, [string]$Sha, [string]$Fingerprint) {
    $path = Get-CheckoutTarget $Form.checkout $Form.coordinator
    Test-CoordinatorPolicy $path $Form.coordinator
    if ((Invoke-SetupGit $path @('branch','--show-current')) -cne 'main') { throw 'Use the private worker checkout on main.' }
    $validLocal = $Sha -ceq (Invoke-SetupGit $path @('rev-parse','HEAD:signing-policy.json')) -and
        !(Invoke-SetupGit $path @('status','--porcelain','--','signing-policy.json','signing-host.json'))
    $settings = Get-SigningHost (Join-Path $path 'signing-host.json')
    $registration = Join-Path $settings.Root 'actions-runner/.runner'
    $registered = $false
    if (Test-Path -LiteralPath $registration -PathType Leaf) {
        $identity = Get-Content -LiteralPath $registration -Raw | ConvertFrom-Json
        $registered = $identity.gitHubUrl -is [string] -and $identity.gitHubUrl.TrimEnd('/') -ieq "https://github.com/$($Form.coordinator)" -and
            $identity.agentName -ieq $Form.workerName
    }
    $issue = ''
    try {
        Assert-SigningPlatform
        Assert-SigningSession
        if (!(Find-WindowsSignTool)) { throw 'Install the Windows SDK SignTool on this PC.' }
        $driver = Find-YubicoMinidriver
        if (!$driver) { throw 'Install the YubiKey Smart Card Minidriver on this PC.' }
        Assert-RdpYubicoMinidriver $driver
        # SignTool selects its certificate in this account's My store. Get-WorkerCertificate reads only public
        # attributes and the private-key association. The native reader probe checks for a currently inserted card.
        $null = Get-WorkerCertificate $Fingerprint 6>$null
    } catch { $issue = $_.Exception.Message }
    return @{localPolicyCurrent=$validLocal; workerRegistered=$registered; toolsReady=!$issue; workerIssue=$issue}
}

function Test-QueueWorkerProtocol([string]$Repo, [string]$Head, [string]$AppVersion) {
    $marker = Get-QueueFile $Repo 'signbouncer-worker.json' $Head -AllowMissing
    if (!$marker) { return $false }
    $declaration = Read-WorkerMarker $marker.text
    if ($declaration.queueCertificateProtocol -ne 1) { return $false }
    $compatibility = Get-WorkerCompatibility $declaration $AppVersion
    if (!$compatibility.Compatible) { throw $compatibility.Reason }
    # Customized coordinators may keep their own worker scripts. The declaration and both live enforcement entry points are required.
    foreach ($name in 'Source-Request.ps1','SigningConfirmation.ps1','Invoke-SigningBatch.ps1') {
        $file = Get-QueueFile $Repo $name $Head -AllowMissing
        if (!$file) { return $false }
        $errors = $null
        $ast = [Management.Automation.Language.Parser]::ParseInput($file.text, [ref]$null, [ref]$errors)
        if ($errors.Count) { return $false }
        $matchesGuard = if ($name -ceq 'Source-Request.ps1') {
            { param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -ieq 'Assert-LiveSigningCertificate' }
        } else {
            { param($n) $n -is [Management.Automation.Language.CommandAst] -and $n.GetCommandName() -ieq 'Assert-LiveSigningCertificate' }
        }
        $minimum = if ($name -ceq 'Invoke-SigningBatch.ps1') { 2 } else { 1 }
        if ($ast.FindAll($matchesGuard,$true).Count -lt $minimum) { return $false }
    }
    return $true
}

# Query each nonterminal GitHub state explicitly so a long-waiting approval cannot be hidden by recent completed builds.
function Get-QueueActiveRuns([string]$Repo, [string]$Workflow) {
    $seen = [Collections.Generic.HashSet[long]]::new()
    foreach ($state in 'waiting','in_progress','queued','pending','requested') {
        $page = Get-Resource "repos/$Repo/actions/workflows/$Workflow/runs?status=$state&per_page=100"
        if ($page.workflow_runs -isnot [array] -or $null -eq $page.total_count -or $page.total_count -ne $page.workflow_runs.Count) {
            throw "Cannot establish all outstanding $Workflow runs for $Repo. Check Actions before replacing a certificate."
        }
        foreach ($run in $page.workflow_runs) {
            if ($run.status -ceq 'completed') { continue }
            if ([string]$run.id -cnotmatch '\A[1-9][0-9]*\z' -or [string]$run.run_attempt -cnotmatch '\A[1-9][0-9]*\z' -or
                $run.status -cnotmatch '\A[a-z_]+\z') { throw "GitHub returned an incomplete active run for $Repo." }
            if ($seen.Add($run.id)) {
                @{repository=$Repo; runId=[long]$run.id; attempt=[int]$run.run_attempt; status=$run.status
                    title=[string]$run.display_title; url="https://github.com/$Repo/actions/runs/$($run.id)/attempts/$($run.run_attempt)"}
            }
        }
    }
}

function Get-QueuePublication([string]$Repo, [string]$Path, [string]$Revision) {
    $file = Get-QueueFile $Repo $Path $Revision -AllowMissing
    if (!$file) { return }
    $doc = $file.text | ConvertFrom-Json -AsHashtable -DateKind String
    if ($doc -isnot [Collections.IDictionary] -or $doc.Count -ne 4 -or $doc.schema -isnot [long] -or $doc.schema -ne 1 -or
        $doc.queueId -cnotmatch '\A[a-f0-9]{32}\z') { throw "Unrecognized certificate record in $Repo at $Path." }
    $null = Read-QueueLeaf $doc.certificateBase64 $doc.certificateSha256
    return @{sha=$file.sha; queueId=$doc.queueId; fingerprint=$doc.certificateSha256.ToUpperInvariant()}
}

function Invoke-QueueCertificate($Form) {
    $repo = Get-SetupRepository $Form.coordinator -Private
    if ($repo.default_branch -cne 'main' -or [string]$repo.id -cnotmatch '\A[1-9][0-9]*\z') { throw 'Use the private coordinator with default branch main.' }
    $head = Get-QueueMain $repo.full_name
    $file = Get-QueueFile $repo.full_name 'signing-policy.json' $head
    $policy = $file.text | ConvertFrom-Json -AsHashtable -DateKind String
    if ($policy -isnot [Collections.IDictionary] -or $policy.certificateSha256 -isnot [string] -or
        $policy.certificateSha256 -cnotmatch '\A[0-9a-fA-F]{64}\z') { throw 'Invalid queue certificate policy on private main.' }
    $active = $policy.certificateSha256.ToUpperInvariant()
    $managed = $policy.Contains('certificateRepository') -or $policy.Contains('certificateBase64') -or $policy.Contains('certificateQueueId')
    $old = if ($managed) {
        if ($policy.certificateRepository -isnot [string] -or $policy.certificateQueueId -cnotmatch '\A[a-f0-9]{32}\z' -or
            $policy.certificatePreviousSha256 -cnotmatch '\A[A-Fa-f0-9]{64}\z') { throw 'The managed queue certificate policy is incomplete.' }
        Read-QueueLeaf $policy.certificateBase64 $active
    } else {
        # A fingerprint-only queue can display the public details from an exact match in this account's
        # Windows certificate store. A cached leaf is never evidence that the key is inserted or usable.
        try {
            $cached = Get-ChildItem -LiteralPath Cert:\CurrentUser\My -ErrorAction Stop |
                Where-Object { $_.GetCertHashString('SHA256') -ceq $active } | Select-Object -First 1
            if ($cached) {
                @{holder=$cached.GetNameInfo('SimpleName',$false)
                    notBefore=$cached.NotBefore.ToUniversalTime().ToString('o'); notAfter=$cached.NotAfter.ToUniversalTime().ToString('o')}
            }
        } catch {
            # Keep showing the configured fingerprint when Windows cannot supply the optional public details.
        }
    }
    $publicationPath = 'signbouncer/certificate.json'
    $local = Get-QueueWorkerStatus $Form $file.sha $active
    $status = @{coordinator=$repo.full_name; coordinatorHead=$head; policySha=$file.sha; certificateSha256=$active
        certificateRepository=[string]$policy.certificateRepository; holder=[string]$old.holder; notBefore=$old.notBefore; notAfter=$old.notAfter
        canWrite=($repo.permissions.push -eq $true); published=$false; legacy=!$managed
        toolsReady=$local.toolsReady; workerRegistered=$local.workerRegistered; workerIssue=$local.workerIssue; localPolicyCurrent=$local.localPolicyCurrent}
    $isStatus = $Form.action -ceq 'certificate-status'
    if ($isStatus -and !$managed) { return $status }

    $destination = if ($managed) { $policy.certificateRepository } else { [string]$Form.certificateRepository }
    if ($managed -and $Form.certificateRepository -and $Form.certificateRepository -cne $destination) {
        throw 'The chosen distribution repository differs from the configured queue. Refresh the review.'
    }
    $distribution = Get-SetupRepository $destination
    if ($distribution.visibility -cne 'public' -or $distribution.default_branch -cne 'main' -or
        $distribution.archived -or $distribution.disabled) { throw 'Choose a public, active certificate repository with default branch main.' }
    $publicHead = Get-QueueMain $destination
    $pointer = Get-QueuePublication $destination $publicationPath $publicHead
    # A stable non-secret identifier prevents another queue from accidentally adopting or overwriting this publication.
    $queueId = if ($managed) { $policy.certificateQueueId } else {
        [Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData(
            [Text.Encoding]::UTF8.GetBytes("SignBouncer queue github.com/$($repo.id)"))).Substring(0,32)
    }
    if ($pointer -and $pointer.queueId -cne $queueId) { throw 'The public certificate location belongs to a different queue. Select a separate public repository.' }
    $status.published = $managed -and $pointer -and $pointer.fingerprint -ceq $active
    if ($isStatus) { return $status }

    $next = Read-QueueLeaf $Form.derBase64 $Form.sha256
    $now = [DateTimeOffset]::UtcNow
    if ($now -lt [DateTimeOffset]$next.notBefore -or $now -ge [DateTimeOffset]$next.notAfter) {
        throw 'Only a currently valid code-signing certificate can be activated.'
    }
    $projects = Get-RemoteSetupPolicy $repo.full_name
    $runs = @(
        Get-QueueActiveRuns $repo.full_name 'sign.yml'
        foreach ($project in $projects.projects) { Get-QueueActiveRuns $project.repository $project.workflow }
    )
    $status.projectsSha = $projects.sha
    $status.publicationSha = [string]$pointer.sha
    $status.activeRuns = $runs
    # A public pointer repair may be needed because stale builds have started after activation. It cannot change the private key policy.
    $status.publishingOnly = $managed -and $next.sha256 -ceq $active -and !$status.published
    $status.canApply = $false
    $status.message = if (!$status.canWrite -or !$distribution.permissions.push) {
        'Certificate replacement requires write access to the private coordinator and the public certificate repository.'
    } elseif ($runs.Count -and !$status.publishingOnly) {
        'Finish or cancel the listed runs before changing the queue certificate, then refresh this review.'
    } elseif (!(Test-QueueWorkerProtocol $repo.full_name $head $Form.appVersion)) {
        'Update the coordinator worker template to the version with live queue certificate checks before activating certificate management.'
    } elseif ($pointer -and $pointer.fingerprint -cne $active -and !($managed -and
        $pointer.fingerprint -ieq $policy.certificatePreviousSha256 -and $next.sha256 -ceq $active)) {
        'The public certificate differs from the current queue. Resume the interrupted publication with the active certificate or review the public repository.'
    } elseif ($status.published -and $next.sha256 -ceq $active) {
        'This certificate is already active and published for the queue.'
    } else {
        $status.canApply = $true
        if (!$managed) { "Publish the reviewed certificate in $destination and enable queue-managed certificates." }
        elseif ($next.sha256 -ceq $active) { "Resume publishing the active certificate in $destination. Runs prepared with the previous certificate need fresh signing inputs." }
        else { "Replace the active queue certificate and publish its public certificate in $destination." }
    }
    if ($Form.action -ceq 'review-certificate') { return $status }
    if ($Form.action -cne 'replace-certificate') { throw 'Unknown certificate action.' }
    if (!$status.canApply) { throw $status.message }
    if ($Form.coordinatorHead -cne $head -or $Form.policySha -cne $file.sha -or $Form.projectsSha -cne $projects.sha -or
        !$Form.Contains('publicationSha') -or $Form.publicationSha -cne $status.publicationSha) {
        throw 'The private queue or its published certificate changed after review. Review the current settings again.'
    }

    $document = [ordered]@{schema=1; queueId=$queueId; certificateSha256=$next.sha256; certificateBase64=$Form.derBase64}
    $json = (ConvertTo-Json $document) + "`n"
    $immutable = "signbouncer/certificates/$($next.sha256).json"
    $staged = Get-QueuePublication $destination $immutable $publicHead
    if ($staged) {
        if ($staged.queueId -cne $queueId -or $staged.fingerprint -cne $next.sha256) {
            throw 'The immutable public certificate path contains a different record.'
        }
    } else { $publicHead = Write-QueueCommit $destination $publicHead $immutable $json 'Stage public signing certificate' }

    $activationCommit = $null
    if (!$managed -or $active -cne $next.sha256) {
        $policy.certificateRepository = $destination
        $policy.certificateQueueId = $queueId
        $policy.certificatePreviousSha256 = $active
        $policy.certificateSha256 = $next.sha256
        $policy.certificateBase64 = $Form.derBase64
        $encodedPolicy = ($policy | ConvertTo-Json -Depth 100 -WarningAction Stop) + "`n"
        $head = Write-QueueCommit $repo.full_name $head 'signing-policy.json' $encodedPolicy 'Activate reviewed queue signing certificate'
        $activationCommit = $head
    }
    try {
        if (!$pointer -or $pointer.fingerprint -cne $next.sha256) {
            $expectedPolicy = Get-QueueFile $repo.full_name 'signing-policy.json' $head
            $currentPolicy = Get-QueueFile $repo.full_name 'signing-policy.json' (Get-QueueMain $repo.full_name)
            if ($currentPolicy.sha -cne $expectedPolicy.sha) { throw 'The private policy revision changed.' }
            $null = Write-QueueCommit $destination $publicHead $publicationPath $json 'Publish active queue signing certificate'
        }
        $checkForm = $Form.Clone()
        $checkForm.action = 'certificate-status'
        $checked = Invoke-QueueCertificate $checkForm
        if (!$checked.published -or $checked.certificateSha256 -cne $next.sha256) { throw 'The publication did not match the active certificate.' }
    } catch {
        throw "The private queue was activated. Refresh the certificate review with the active key to verify or retry publication to $destination. $($_.Exception.Message)"
    }
    $checked.message = 'The active certificate is published.'
    $checked.localSynced = $false
    # A pointer-only repair has no new private commit of its own. Any catch-up then needs an ordinary Setup review.
    if ($activationCommit -and $checked.coordinatorHead -ceq $activationCommit) {
        $checked.localSynced = Sync-LocalPolicyCommit $Form @($Form.coordinatorHead) $activationCommit 'signing-policy.json'
    }
    if ($checked.localSynced) {
        $checked.localPolicyCurrent = $true
        $checked.message += ' Updated the worker checkout on this PC to the reviewed certificate commit.'
    } elseif ($checked.localPolicyCurrent) {
        $checked.message += ' This PC already has the published certificate policy.'
    } else {
        $checked.message += ' This PC still needs the new policy. Review and update the checkout in Setup.'
    }
    $checked.message += ' Refresh other signing PCs in Setup and rehearse each migrated project.'
    return $checked
}
