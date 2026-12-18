#Requires -Version 7.6
# Exercise real leaf parsing, queue/worker protocol checks and GitHub compare-and-swap logic with disposable public test certificates.
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../tools/ProjectSetup.ps1"
. "$PSScriptRoot/../tools/QueueCertificate.ps1"
function Assert($Check, [string]$Message) { if (!$Check) { throw $Message } }
function Expect-Error([scriptblock]$Action, [string]$Pattern) {
    try { & $Action } catch { if ($_.Exception.Message -notmatch $Pattern) { throw }; return }
    throw "Expected failure matching $Pattern."
}
function Make-Leaf([string]$Name, [string]$Purpose='1.3.6.1.5.5.7.3.3') {
    $rsa = [Security.Cryptography.RSA]::Create(2048)
    $cert = $null
    try {
        $request = [Security.Cryptography.X509Certificates.CertificateRequest]::new("CN=$Name",$rsa,'SHA256',[Security.Cryptography.RSASignaturePadding]::Pkcs1)
        $purposes = [Security.Cryptography.OidCollection]::new()
        $null = $purposes.Add([Security.Cryptography.Oid]::new($Purpose))
        $request.CertificateExtensions.Add([Security.Cryptography.X509Certificates.X509EnhancedKeyUsageExtension]::new($purposes,$true))
        $cert = $request.CreateSelfSigned([DateTimeOffset]::UtcNow.AddDays(-1),[DateTimeOffset]::UtcNow.AddMonths(2))
        return @{sha256=$cert.GetCertHashString('SHA256'); derBase64=[Convert]::ToBase64String($cert.RawData)}
    } finally { if ($cert) { $cert.Dispose() }; $rsa.Dispose() }
}
function Id([string]$Text) { [Convert]::ToHexStringLower([Security.Cryptography.SHA1]::HashData([Text.Encoding]::UTF8.GetBytes($Text))) }
$privateRepo = 'fixture/private'
$publicRepo = 'fixture/certificates'
$sourceRepo = 'example/app'
$first = Make-Leaf 'First signer'
$next = Make-Leaf 'Next signer'
$wrongPurpose = Make-Leaf 'TLS' '1.3.6.1.5.5.7.3.1'
$main = @{$privateRepo='1'*40; $publicRepo='2'*40}
$snap = @{}
$snap[$main[$privateRepo]] = @{
    'signing-policy.json'=(@{certificateSha256=$first.sha256; renewalReminder=@{afterMonths=9}; bespoke=@{keep='yes'}} | ConvertTo-Json -Depth 8)
    'signbouncer-worker.json'=(Get-Content -LiteralPath "$PSScriptRoot/../template/signer/signbouncer-worker.json" -Raw)}
foreach ($scriptName in 'Source-Request.ps1','SigningConfirmation.ps1','Invoke-SigningBatch.ps1') {
    $snap[$main[$privateRepo]][$scriptName] = Get-Content -LiteralPath "$PSScriptRoot/../template/signer/$scriptName" -Raw
}
$snap[$main[$publicRepo]] = @{}
$fixtureState = @{active=$false; allowPush=$true; rejectPointer=$false; projectSha=Id 'projects'; writes=@(); nextTree=@{}; nextCommit=@{}
    localHead=$main[$privateRepo]; dirty=$false; syncAttempts=0}
function Get-SetupRepository([string]$Name, [switch]$Private) {
    if ($Private -and $Name -ceq $privateRepo) { return @{id=11;full_name=$Name;private=$true;visibility='private';default_branch='main';permissions=@{push=$fixtureState.allowPush}} }
    if (!$Private -and $Name -ceq $publicRepo) { return @{id=22;full_name=$Name;private=$false;visibility='public';default_branch='main';permissions=@{push=$true}} }
    throw 'Unexpected repository.'
}
function Get-QueueWorkerStatus($Form,[string]$Sha) {
    Assert ($Form.coordinator -ceq $privateRepo -and $Form.checkout -ceq 'fixture-checkout') 'Mismatched worker checkout.'
    @{workerRegistered=$true; toolsReady=$true; localPolicyCurrent=($Sha -ceq (Id $snap[$fixtureState.localHead]['signing-policy.json'])); workerIssue=''}
}
function Invoke-WorkerMaintenance($Form) {
    $fixtureState.syncAttempts++
    $commit = $fixtureState.nextCommit[$Form.coordinatorHead]
    if ($fixtureState.dirty -or $Form.checkoutHead -cne $fixtureState.localHead -or $main[$privateRepo] -cne $Form.coordinatorHead -or
        !$commit -or $commit.parent -cne $Form.checkoutHead -or $commit.tree.path -cne 'signing-policy.json' -or
        $Form.expectedPolicyPath -cne $commit.tree.path -or $Form.appVersion -cne (Get-BundledWorkerVersion) -or
        $Form.coordinator -cne $privateRepo -or $Form.checkout -cne 'fixture-checkout') { throw 'Refused unreviewed local change.' }
    $fixtureState.localHead = $Form.coordinatorHead
}
function Get-RemoteSetupPolicy([string]$Coordinator) {
    Assert ($Coordinator -ceq $privateRepo) 'Wrong project policy.'
    return @{sha=$fixtureState.projectSha;projects=@(@{repository=$sourceRepo;workflow='release.yml'})}
}
function Get-Resource([string]$Path, [switch]$AllowMissing) {
    if ($Path -match '^repos/(.+?)/git/ref/heads/main$') { return @{ref='refs/heads/main';object=@{type='commit';sha=$main[$Matches[1]]}} }
    if ($Path -match '^repos/(.+?)/git/commits/([a-f0-9]{40})$') { return @{sha=$Matches[2];tree=@{sha=$Matches[2]}} }
    if ($Path -match '^repos/(.+?)/contents/(.+)\?ref=([a-f0-9]{40})$') {
        $pathName=$Matches[2]; $tree=$snap[$Matches[3]]
        if (!$tree.Contains($pathName)) { if ($AllowMissing) { return }; throw "Missing $pathName" }
        $contents=$tree[$pathName]; $bytes=[Text.Encoding]::UTF8.GetBytes($contents)
        return @{type='file';path=$pathName;sha=Id $contents;size=$bytes.Length;encoding='base64';content=[Convert]::ToBase64String($bytes)}
    }
    if ($Path -match '^repos/(.+?)/actions/workflows/(release|sign)\.yml/runs\?status=([a-z_]+)&per_page=100$') {
        if ($fixtureState.active -and $Matches[1] -ceq $sourceRepo -and $Matches[3] -ceq 'waiting') {
            return @{total_count=1;workflow_runs=@(@{id=777;run_attempt=3;status='waiting';display_title='Fixture v1'})}
        }
        return @{total_count=0;workflow_runs=@()}
    }
    throw "Unexpected read $Path"
}
function Invoke-GitHub([string[]]$Arguments, [string]$InputText) {
    $method=$Arguments[2]; $url=$Arguments[3]; $data=$InputText | ConvertFrom-Json -AsHashtable
    if ($url -match '^repos/(.+?)/git/trees$' -and $method -ceq 'POST') {
        $repoName=$Matches[1]; $entry=$data.tree[0]
        Assert ($data.tree.Count -eq 1 -and $entry.mode -ceq '100644' -and $entry.type -ceq 'blob') 'Mutation was not one ordinary file.'
        $tree=$snap[$data.base_tree].Clone()
        $tree[$entry.path]=$entry.content
        $treeId=Id ($InputText + $repoName)
        $fixtureState.nextTree[$treeId]=@{tree=$tree; path=$entry.path}
        return @{sha=$treeId} | ConvertTo-Json
    }
    if ($url -match '^repos/(.+?)/git/commits$' -and $method -ceq 'POST') {
        $revision=Id ($InputText + $Matches[1])
        $fixtureState.nextCommit[$revision]=@{parent=$data.parents[0]; tree=$fixtureState.nextTree[$data.tree]}
        return @{sha=$revision;parents=@(@{sha=$data.parents[0]})} | ConvertTo-Json -Depth 4
    }
    if ($url -match '^repos/(.+?)/git/refs/heads/main$' -and $method -ceq 'PATCH') {
        $repoName=$Matches[1]; $commit=$fixtureState.nextCommit[$data.sha]
        Assert ($data.force -eq $false -and $main[$repoName] -ceq $commit.parent) 'Stale revision or forced write.'
        if ($fixtureState.rejectPointer -and $commit.tree.path -ceq 'signbouncer/certificate.json') { throw 'Simulated public pointer conflict.' }
        $main[$repoName]=$data.sha; $snap[$data.sha]=$commit.tree.tree
        $fixtureState.writes += "$repoName/$($commit.tree.path)"
        return @{ref='refs/heads/main';object=@{sha=$data.sha}} | ConvertTo-Json
    }
    throw "Unexpected write $method $url"
}
function Request([string]$Action, $Candidate, $Review) {
    $form = @{action=$Action;coordinator=$privateRepo;checkout='fixture-checkout';workerName='WORKER';certificateRepository=$publicRepo;appVersion=(Get-BundledWorkerVersion)}
    if ($Candidate) { $form.derBase64=$Candidate.derBase64; $form.sha256=$Candidate.sha256 }
    if ($Review) { foreach ($field in 'policySha','projectsSha','publicationSha','coordinatorHead') { $form[$field]=$Review[$field] } }
    return Invoke-QueueCertificate $form
}

& {
    $expected = [Security.Cryptography.X509Certificates.X509CertificateLoader]::LoadCertificate([Convert]::FromBase64String($first.derBase64))
    $unrelated = [Security.Cryptography.X509Certificates.X509CertificateLoader]::LoadCertificate([Convert]::FromBase64String($next.derBase64))
    function Get-ChildItem([string]$LiteralPath) {
        Assert ($LiteralPath -ceq 'Cert:\CurrentUser\My') 'Unexpected certificate store.'
        if ($cacheUnavailable) { throw 'Fixture store unavailable.' }
        $cachedLeaves
    }
    function Get-QueueWorkerStatus {
        @{workerRegistered=$false; toolsReady=$false; localPolicyCurrent=$true; workerIssue='Fixture worker unavailable.'}
    }
    try {
        $cacheUnavailable = $false
        $cachedLeaves = @($unrelated, $expected)
        $status = Request certificate-status
        Assert ($status.legacy -and !$status.published -and $status.certificateRepository -ceq '' -and $status.certificateSha256 -ceq $first.sha256) 'Legacy queue lost its expected fingerprint.'
        Assert ($status.holder -ceq 'First signer' -and $status.notBefore -ceq $expected.NotBefore.ToUniversalTime().ToString('o') -and
            $status.notAfter -ceq $expected.NotAfter.ToUniversalTime().ToString('o')) 'Legacy status omitted public details for the matching fingerprint.'
        Assert (!$status.toolsReady -and !$status.workerRegistered -and $status.workerIssue -ceq 'Fixture worker unavailable.') 'A cached public certificate overrode worker diagnostics.'
        $cachedLeaves = @($unrelated)
        foreach ($cacheUnavailable in $false,$true) {
            $status = Request certificate-status
            Assert ($status.certificateSha256 -ceq $first.sha256 -and !$status.holder -and !$status.notAfter -and !$status.notBefore) 'An absent or inaccessible matching leaf must preserve the queue fingerprint without inventing public details.'
        }
    } finally { $expected.Dispose(); $unrelated.Dispose() }
}
Expect-Error { Request review-certificate @{derBase64=$first.derBase64;sha256=$next.sha256} } 'fingerprint'
Expect-Error { Request review-certificate $wrongPurpose } 'RSA code-signing'
$fixtureState.active=$true
$busy = Request review-certificate $first
Assert (!$busy.canApply -and $busy.activeRuns.Count -eq 1 -and $busy.activeRuns[0].attempt -eq 3 -and
    $busy.activeRuns[0].url -ceq "https://github.com/$sourceRepo/actions/runs/777/attempts/3") 'Waiting run or attempt was not shown.'
Expect-Error { Request replace-certificate $first $busy } 'Finish or cancel'
$fixtureState.active=$false
$declared=$snap[$main[$privateRepo]]['signbouncer-worker.json']
$newer=$declared | ConvertFrom-Json -AsHashtable
$newer.minimumAppVersion='77.0.0'
$snap[$main[$privateRepo]]['signbouncer-worker.json']=$newer | ConvertTo-Json
Expect-Error { Request review-certificate $first } '77.0.0'
$snap[$main[$privateRepo]]['signbouncer-worker.json']=$declared
$scriptBefore=$snap[$main[$privateRepo]]['SigningConfirmation.ps1']
$snap[$main[$privateRepo]]['SigningConfirmation.ps1']='# Assert-LiveSigningCertificate'
$legacy = Request review-certificate $first
Assert (!$legacy.canApply -and $legacy.message -match 'live queue certificate') 'A comment passed as an executable guard.'
$snap[$main[$privateRepo]]['SigningConfirmation.ps1']=$scriptBefore
$fixtureState.allowPush=$false
Assert (!(Request review-certificate $first).canApply) 'Read-only account could change the policy.'
$fixtureState.allowPush=$true
$review = Request review-certificate $first
Assert ($review.canApply -and $review.activeRuns.Count -eq 0) 'Clean queue could not bootstrap the active public leaf.'
$fixtureState.projectSha=Id 'changed'
Expect-Error { Request replace-certificate $first $review } 'changed after review'
Assert (!$fixtureState.writes.Count) 'Wrote before the review was current.'
$review = Request review-certificate $first
$success = Request replace-certificate $first $review
Assert ($success.published -and !$success.legacy -and $success.holder -ceq 'First signer') 'Did not bootstrap the queue.'
Assert ($success.localSynced -and $success.localPolicyCurrent -and $success.message -match 'Updated the worker checkout' -and
    $fixtureState.localHead -ceq $main[$privateRepo] -and $fixtureState.syncAttempts -eq 1) 'Clean checkout did not receive the exact reviewed activation.'
Assert (($fixtureState.writes -join '|') -ceq "$publicRepo/signbouncer/certificates/$($first.sha256).json|$privateRepo/signing-policy.json|$publicRepo/signbouncer/certificate.json") 'Unexpected publication order.'
$public=$snap[$main[$publicRepo]]['signbouncer/certificate.json'] | ConvertFrom-Json -AsHashtable
Assert ($public.Count -eq 4 -and $public.certificateBase64 -ceq $first.derBase64 -and !($public.Values -contains $privateRepo)) 'Published private metadata.'
$review = Request review-certificate $next
$fixtureState.active=$true
Expect-Error { Request replace-certificate $next $review } 'Finish or cancel'
$fixtureState.active=$false
$fixtureState.rejectPointer=$true
Expect-Error { Request replace-certificate $next $review } 'private queue was activated'
$partial=Request certificate-status
Assert (!$partial.published -and $partial.certificateSha256 -ceq $next.sha256 -and $fixtureState.syncAttempts -eq 1) 'Partial activation was reported as synchronized.'
$fixtureState.rejectPointer=$false
$fixtureState.active=$true
$ready=Request review-certificate $next
Assert ($ready.canApply -and $ready.publishingOnly -and $ready.activeRuns.Count -eq 1 -and $ready.message -match 'Resume') 'An old-input release blocked pointer-only recovery.'
$success=Request replace-certificate $next $ready
$fixtureState.active=$false
Assert ($success.published -and $success.holder -ceq 'Next signer' -and $fixtureState.writes.Count -eq 6) 'Retry duplicated private activation or failed to publish.'
Assert (!$success.localSynced -and !$success.localPolicyCurrent -and $success.message -match 'update the checkout in Setup' -and $fixtureState.syncAttempts -eq 1) 'Pointer-only repair advanced an unreviewed checkout.'
$final=$snap[$main[$privateRepo]]['signing-policy.json'] | ConvertFrom-Json -AsHashtable
Assert ($final.renewalReminder.afterMonths -eq 9 -and $final.bespoke.keep -ceq 'yes' -and $final.certificatePreviousSha256 -ceq $first.sha256) 'Lost existing private policy or rotation history.'
$fixtureState.localHead=$main[$privateRepo]
$previousHead=$fixtureState.localHead
$fixtureState.dirty=$true
$review=Request review-certificate $first
$result=Request replace-certificate $first $review
Assert ($result.published -and !$result.localPolicyCurrent -and !$result.localSynced -and $fixtureState.syncAttempts -eq 2 -and
    $fixtureState.localHead -ceq $previousHead -and $result.message -match 'update the checkout in Setup') 'Dirty checkout obscured successful publication or advanced locally.'
$other=$snap[$main[$publicRepo]]['signbouncer/certificate.json'] | ConvertFrom-Json -AsHashtable
$other.queueId='e'*32
$snap[$main[$publicRepo]]['signbouncer/certificate.json']=$other | ConvertTo-Json
Expect-Error { Request review-certificate $next } 'different queue'
Write-Host 'Queue bootstrap, active run refusal, reviewed revisions, private policy preservation, interrupted publication and local checkout synchronization tests passed.'
