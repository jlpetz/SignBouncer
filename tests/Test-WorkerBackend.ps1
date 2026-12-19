#requires -Version 7.6
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path "$PSScriptRoot/..").Path
$temp = [IO.Directory]::CreateTempSubdirectory('worker-contract-')
$checkout = Join-Path $temp.FullName 'checkout'
function Assert-Result($Condition, [string]$Message) { if (!$Condition) { throw $Message } }
try {
    $initializer = Join-Path $root 'tools/Initialize-Signer.ps1'
    $inputs = @{ Destination = $checkout; Coordinator = 'fixture-owner/signer'; SourceRepository = 'other-owner/app'
        CertificateSha256 = 'a' * 64; AppFiles = @('app.exe', 'uninstaller.exe'); InstallerFile = 'setup.exe'
        SourceTokenSecret = 'SIGNING_SOURCE_READ_TOKEN_PARTNER'; StorageDirectory = "Worker-$([guid]::NewGuid())" }
    & $initializer @inputs
    . (Join-Path $checkout 'SigningProjects.ps1')
    . (Join-Path $checkout 'SigningHost.ps1')
    . (Join-Path $checkout 'SigningTools.ps1')
    $project = @(Get-SigningProjects (Join-Path $checkout 'signing-projects.json'))
    Assert-Result ($project.Count -eq 1 -and $project[0].sourceTokenSecret -ceq 'SIGNING_SOURCE_READ_TOKEN_PARTNER') 'Cross-owner reader configuration failed.'
    Assert-Result ((Get-SigningHost (Join-Path $checkout 'signing-host.json')).Coordinator -ceq $inputs.Coordinator) 'Coordinator setup failed.'
    & {
        $repo = $inputs.Coordinator
        $fixture = @{login=$true; status=200; name=$repo.ToUpperInvariant(); visibility='private'; publicStatus=404; authenticated=0; anonymous=0}
        function Get-ControllerSourceCredential { if ($fixture.login) { ConvertTo-SecureString 'fixture' -AsPlainText -Force } }
        function Invoke-RestMethod($Uri, $Authentication, $Token, $MaximumRedirection) {
            $fixture.authenticated++
            Assert-Result ($Uri -ceq "https://api.github.com/repos/$repo" -and $Authentication -ceq 'Bearer' -and
                $Token -is [SecureString] -and $MaximumRedirection -eq 0) 'Invalid coordinator check parameters.'
            if ($fixture.status -ne 200) {
                throw [Microsoft.PowerShell.Commands.HttpResponseException]::new('private diagnostic', [Net.Http.HttpResponseMessage]::new($fixture.status))
            }
            @{full_name=$fixture.name; private=$fixture.visibility -cne 'public'; visibility=$fixture.visibility}
        }
        function Invoke-WebRequest($Uri,$MaximumRedirection,$Authentication,$Token) {
            $fixture.anonymous++
            Assert-Result ($Uri -ceq "https://api.github.com/repos/$repo" -and $MaximumRedirection -eq 0 -and !$Authentication -and !$Token) 'Invalid anonymous coordinator check.'
            @{StatusCode=$fixture.publicStatus}
        }
        Assert-PrivateWorkerCoordinator $repo
        $fixture.name = 'another-owner/signer'
        try { Assert-PrivateWorkerCoordinator $repo; throw 'accepted' } catch { if ($_.Exception.Message -notmatch 'canonical owner/name') { throw } }
        $fixture.name = $repo
        foreach ($visibility in 'public','internal') {
            $fixture.visibility = $visibility
            try { Assert-PrivateWorkerCoordinator $repo; throw 'accepted' } catch { if ($_.Exception.Message -notmatch 'canonical owner/name') { throw } }
        }
        foreach ($code in 403,404,429) {
            $fixture.status = $code
            try { Assert-PrivateWorkerCoordinator $repo; throw 'accepted' } catch { if ($_.Exception.Message -notmatch "HTTP $code") { throw } }
        }
        Assert-Result (!$fixture.anonymous -and $fixture.authenticated -eq 7) 'Private coordinator validation used the anonymous quota or discarded a refusal.'
        $fixture.status = 401
        $warning = @(Assert-PrivateWorkerCoordinator $repo 3>&1)
        Assert-Result ($fixture.anonymous -eq 1 -and $warning -match 'anonymously') 'Expired login did not warn before the unauthenticated visibility check.'
        $fixture.login = $false
        Assert-PrivateWorkerCoordinator $repo 3>$null
        $fixture.publicStatus = 429
        try { Assert-PrivateWorkerCoordinator $repo 3>$null; throw 'accepted' } catch { if ($_.Exception.Message -notmatch 'anonymous API status 429') { throw } }
    }
    $storageNames = foreach ($id in 'fixture-owner/a-b','fixture-owner-a/b') {
        $newQueue = $inputs.Clone()
        $newQueue.Remove('StorageDirectory')
        $newQueue.Coordinator = $id
        $newQueue.Destination = Join-Path $temp.FullName ($id.Replace('/','+'))
        & $initializer @newQueue 6>$null
        (Get-Content (Join-Path $newQueue.Destination 'signing-host.json') -Raw | ConvertFrom-Json).storageDirectory
    }
    Assert-Result ($storageNames.Count -eq 2 -and $storageNames[0] -cne $storageNames[1]) 'New queues shared runner storage.'
    Assert-Result ((Get-SigningPolicy (Join-Path $checkout 'signing-policy.json')).Sha256 -ceq ('A' * 64)) 'Fingerprint was not normalized.'
    try { & $initializer @inputs; throw 'overwritten' } catch { if ($_.Exception.Message -eq 'overwritten') { throw } }
    $invalid = $inputs.Clone()
    $invalid.Destination = Join-Path $temp.FullName 'invalid'
    $invalid.SourceTokenSecret = 'UNRELATED_SECRET'
    try { & $initializer @invalid; throw 'accepted' } catch { if ($_.Exception.Message -eq 'accepted') { throw } }
    Assert-Result (!(Test-Path -LiteralPath $invalid.Destination)) 'Invalid secret selection created a checkout.'
    $rsa = [Security.Cryptography.RSA]::Create(2048)
    $publicLeaf = $null
    try {
        $request = [Security.Cryptography.X509Certificates.CertificateRequest]::new('CN=Setup test', $rsa, 'SHA256', [Security.Cryptography.RSASignaturePadding]::Pkcs1)
        $purposes = [Security.Cryptography.OidCollection]::new()
        $null = $purposes.Add([Security.Cryptography.Oid]::new('1.3.6.1.5.5.7.3.3'))
        $request.CertificateExtensions.Add([Security.Cryptography.X509Certificates.X509EnhancedKeyUsageExtension]::new($purposes, $true))
        $publicLeaf = $request.CreateSelfSigned([DateTimeOffset]::UtcNow.AddDays(-1), [DateTimeOffset]::UtcNow.AddDays(1))
        $pem = Join-Path $temp.FullName 'public.pem'
        $publicLeaf.ExportCertificatePem() | Set-Content -LiteralPath $pem
        $withCert = $inputs.Clone()
        $withCert.Remove('CertificateSha256')
        $withCert.CertificatePath = $pem
        $withCert.Destination = Join-Path $temp.FullName 'empty-clone'
        $null = New-Item -ItemType Directory -Path (Join-Path $withCert.Destination '.git') -Force
        & $initializer @withCert
        Assert-Result ((Get-SigningPolicy (Join-Path $withCert.Destination 'signing-policy.json')).Sha256 -ceq $publicLeaf.GetCertHashString('SHA256')) 'Public certificate setup failed.'
        Assert-Result (Test-Path -LiteralPath (Join-Path $withCert.Destination '.github/workflows/sign.yml')) 'The generated signer is missing the workflow.'
    } finally { if ($publicLeaf) { $publicLeaf.Dispose() }; $rsa.Dispose() }
    . (Join-Path $checkout 'SigningQueue.ps1')
    function Invoke-QueueGitHub { [pscustomobject]@{ id = 777; run_attempt = 2 } }
    function Find-QueueItem { 'eligible' }
    Assert-Result ((Get-SelectedQueueItem $project 'other-owner/app' 777 2) -ceq 'eligible') 'Current selected release failed.'
    foreach ($identity in @(@('other-owner/app',777,1), @('other-owner/app',778,2), @('unknown/app',777,2))) {
        try { $null = Get-SelectedQueueItem $project @identity; throw 'accepted' } catch { if ($_.Exception.Message -eq 'accepted') { throw } }
    }
    & {
        $sha = 'a' * 40
        $run = @{ id=777; run_attempt=2; run_number=12; head_sha=$sha; head_branch='main'; updated_at=[DateTimeOffset]::UtcNow
            created_at=[DateTimeOffset]::UtcNow.AddHours(-1); repository=@{id=99} }
        $meta = @{ id=777; head_sha=$sha; repository_id=99; head_repository_id=99 }
        $artifacts = @(foreach ($entry in @(@(101,'input-app-777-1'),@(102,'build-777-1'))) {
            @{id=$entry[0];name=$entry[1];workflow_run=$meta;digest="sha256:$sha$('b'*24)";expired=$false;expires_at=[DateTimeOffset]::UtcNow.AddDays(20)}
        })
        function Get-QueuePages { $artifacts }
        $failed = @{id=81;name='sign-app / request';conclusion='failure';completed_at=$run.updated_at
            steps=@(@{name='Authorize the private signing request';conclusion='failure'},@{name='Request signing';conclusion='skipped'})}
        $jobs = @(@{name='build';conclusion='success';steps=@(@{name='Record signing input 101';conclusion='success'})},$failed)
        $row = Find-RetrySigningJob $project[0] $run $jobs -IncludeSetupFailures
        Assert-Result ($row.Kind -ceq 'SetupFailure' -and $row.FailedStep -ceq $failed.steps[0].name -and $row.JobId -eq 81) 'Unrecognized authorization failure.'
        Assert-Result (!(Find-RetrySigningJob $project[0] $run $jobs)) 'Earlier clients could confuse setup failure with signing approval.'
        $artifacts[1].expired = $true
        Assert-Result (!(Find-RetrySigningJob $project[0] $run $jobs -IncludeSetupFailures)) 'A setup failure with expired build state appeared in Waiting.'
        # A cancelled SignTool wait has one dispatched bridge and empty cancelled placeholders for downstream jobs.
        $artifacts[1].expired = $false
        $failed.conclusion = 'cancelled'
        $failed.steps = @(@{name='Request signing';conclusion='success'},@{name='Wait for this exact signing run 501';conclusion='cancelled'})
        $cancelledJobs = $jobs + @(@{name='package';conclusion='cancelled';steps=@()},@{name='verify';conclusion='cancelled';steps=@()})
        $row = Find-RetrySigningJob $project[0] $run $cancelledJobs
        Assert-Result ($row.Kind -ceq 'Retry' -and $row.Interrupted -eq $true -and $row.JobId -eq 81) 'A cancelled signing bridge could not be recovered.'
        $otherFailure = $cancelledJobs + @{name='test';conclusion='failure';steps=@(@{name='Test';conclusion='failure'})}
        Assert-Result (!(Find-RetrySigningJob $project[0] $run $otherFailure)) 'An independent failed job was ignored during cancellation recovery.'
        $artifacts[1].expired = $true
        Assert-Result (!(Find-RetrySigningJob $project[0] $run $cancelledJobs)) 'An interrupted bridge was recoverable with expired build state.'
        $artifacts[1].expired = $false
        $failed.steps = @()
        Assert-Result (!(Find-RetrySigningJob $project[0] $run $cancelledJobs -IncludeSetupFailures)) 'An unstarted approval gate appeared as an interrupted signing job.'
    }
    & {
        $attempt = @{Repository=$project[0].repository; Project=$project[0]; RunId=777; Attempt=2; Kind='Retry'; Batch='app'; JobId=81}
        $fixture = @{current=2; protected=$true; actualJob=81; writes=@()}
        function Get-SigningQueueRun { @{run_attempt=$fixture.current} }
        function Get-QueueDismissals { @{Records=@{'other-owner/app#777#2'=$true}} }
        function Find-QueueItem { @{Kind='Retry'; Batch='app'; JobId=$fixture.actualJob} }
        function Invoke-QueueGitHub($Path, $Method) {
            if ($Method -ceq 'POST') { $fixture.writes += $Path; return }
            Assert-Result ($Path -ceq "repos/other-owner/app/environments/$($project[0].environment)") 'The retry checked the wrong approval environment.'
            @{name=$project[0].environment; protection_rules=@(if ($fixture.protected) { @{type='required_reviewers';reviewers=@(42)} })}
        }
        function Expect-RetryError([scriptblock]$Action, [string]$Text) {
            try { & $Action } catch { if ($_.Exception.Message -like "*$Text*") { return }; throw }
            throw "Expected retry refusal: $Text"
        }
        Expect-RetryError { Restart-SigningQueueItem $attempt } 'dismissed'
        $fixture.protected = $false
        Expect-RetryError { Restart-SigningQueueItem $attempt -FromArchive } 'required reviewers'
        $fixture.protected = $true
        $fixture.current = 3
        Expect-RetryError { Restart-SigningQueueItem $attempt -FromArchive } 'attempt changed'
        $fixture.current = 2
        $fixture.actualJob = 82
        Expect-RetryError { Restart-SigningQueueItem $attempt -FromArchive } 'no longer eligible'
        Assert-Result (!$fixture.writes.Count) 'An ineligible retry wrote to GitHub.'
        $fixture.actualJob = 81
        Restart-SigningQueueItem $attempt -FromArchive
        Assert-Result ($fixture.writes.Count -eq 1 -and $fixture.writes[0] -ceq 'repos/other-owner/app/actions/jobs/81/rerun') 'An archive retry must restart only the specific signing job and leave approval to its reviewer.'
    }
    # Exercise the wire protocol through a child PowerShell. Fake Git and GH transport functions never make a network request.
    # The dedicated checkout holds synthetic queue/runner functions; the actual review guards above run against the real library.
    @'
param([string]$Adapter,[string]$Checkout,[string]$Action,[int]$SelectedAttempt,[switch]$WithRetention)
function git {
    $global:LASTEXITCODE = 0
    if ($args[0] -ceq '--no-replace-objects' -and $args[3] -ceq 'ls-tree') { return }
    if ($args[0] -ceq '--no-replace-objects' -and $args[3] -ceq 'rev-parse' -and $args[4] -like '*:signing-projects.json') { return '4' * 40 }
    if ($args[0] -ceq '--no-replace-objects' -and $args[3] -ceq 'rev-parse' -and $args[4] -like '*:signing-policy.json') { return '6' * 40 }
    switch ($args[2]) {
        'rev-parse' { if ($args[3] -eq '--show-toplevel') { $Checkout } else { '1' * 40 } }
        'remote' { 'https://github.com/fixture-owner/signer.git' }
        'branch' { 'main' }
        'status' {}
        'ls-files' {}
        default { throw 'Unexpected git operation.' }
    }
}
function gh {
    $global:LASTEXITCODE = 0
    switch -wildcard ($args[-1]) {
        'user' { '{"login":"fixture-operator"}' }
        'repos/fixture-owner/signer' { '{"full_name":"fixture-owner/signer","private":true,"default_branch":"main","permissions":{"push":true}}' }
        'repos/fixture-owner/signer/compare/main...*' { @{ status='behind'; base_commit=@{sha='2'*40}; merge_base_commit=@{sha='1'*40} } | ConvertTo-Json -Compress }
        'repos/fixture-owner/signer/git/trees/*' {
            $policySha = if ($env:SIGNBOUNCER_TEST_STALE_POLICY) { '5' * 40 } else { '4' * 40 }
            $tree = @(@{path='signing-projects.json';type='blob';mode='100644';sha=$policySha;size=100})
            $certSha = if ($env:SIGNBOUNCER_TEST_STALE_CERT) { '7' * 40 } else { '6' * 40 }
            $tree += @{path='signing-policy.json';type='blob';mode='100644';sha=$certSha;size=100}
            if ($env:SIGNBOUNCER_TEST_COMPAT) { $tree += @{path='signbouncer-worker.json';type='blob';mode='100644';sha='3'*40;size=100} }
            @{truncated=$false; tree=$tree} | ConvertTo-Json -Compress -Depth 4
        }
        'repos/fixture-owner/signer/git/blobs/*' {
            $data = [Text.Encoding]::UTF8.GetBytes('{"schema":1,"templateVersion":"88.0.0","minimumAppVersion":"88.0.0","workerProtocol":1}')
            @{sha='3'*40;encoding='base64';content=[Convert]::ToBase64String($data)} | ConvertTo-Json -Compress
        }
        'repos/*/releases*' {
            $global:releaseHistoryRequested = $true
            throw 'A queue refresh requested GitHub release history.'
        }
        default { throw "Unexpected GitHub operation: $($args[-1])" }
    }
}
$queue = if ($env:SIGNBOUNCER_TEST_DIFFERENT_QUEUE) { 'other-owner/signer' } else { 'fixture-owner/signer' }
$options = @{}
if ($env:SIGNBOUNCER_TEST_LEGACY_SELECTION) {
    $options.Selections = @(@{repository='other-owner/app'; runId=777; attempt=$SelectedAttempt; sha='a'*40; batch='app'})
}
& $Adapter @options -Mode $Action -WorkerName Custom-Worker -WorkerCheckout $Checkout -ExpectedCoordinator $queue -Repository other-owner/app -RunId 777 -Attempt $SelectedAttempt `
    -WithRetention:$WithRetention -ExpectedDays 90 -ExpectedRecords 120 -ArchiveDays 33 -ArchiveRecords 5
if (!$?) { exit 1 }
if ($global:releaseHistoryRequested) { throw 'A queue refresh attempted to resolve Changes.' }
'@ | Set-Content -LiteralPath (Join-Path $temp.FullName 'mock.ps1')
    @'
function Get-QueueDismissals { @{Days=90;Limit=120;Records=@{}} }
function Set-QueueRetention($Days,$Records,$ExpectedDays,$ExpectedRecords) {
    if ($Days -ne 33 -or $Records -ne 5 -or $ExpectedDays -ne 90 -or $ExpectedRecords -ne 120) { throw 'Wrong queue retention payload.' }
}
function Get-SigningWaiting($Projects, [switch]$IncludeSetupFailures, $DismissalState) {
    [pscustomobject]@{ Project=$Projects[0]; Repository='other-owner/app'; RunId=777; Attempt=2; Number=12; Ref='v1.2.0-rc.1'; Sha='a'*40
        CreatedAt=[DateTimeOffset]'2026-01-01T19:00:00Z'; WaitingSince=[DateTimeOffset]'2026-01-01T19:10:00Z'
        Url='https://github.com/other-owner/app/actions/runs/777'; Batch='app'; Kind='SetupFailure'
        FailedStep=if ($IncludeSetupFailures) { 'Authorize the private signing request' } }
}
function Get-SelectedQueueItem($Projects,$Repo,$Run,$Attempt,[switch]$IncludeSetupFailures) {
    if (!$IncludeSetupFailures) {
        if ($Attempt -ne 2) { throw 'Attempt changed. Refresh Waiting.' }
        return @{ Kind = 'Pending'; Sha='a'*40; Batch='app'; Repository=$Repo; RunId=$Run; Attempt=$Attempt }
    }
    if ($Repo -cne $Projects[0].repository -or $Run -ne 777 -or $Attempt -ne 2) { throw 'Stale setup failure.' }
    @{ Kind='SetupFailure'; JobId=123 }
}
function Get-SigningQueueRun($Item) {
    @{id=$Item.RunId; run_attempt=2; head_sha=$Item.Sha; status=$env:SIGNBOUNCER_TEST_LEGACY_SELECTION; conclusion='success'; updated_at='2026-01-01T19:12:00Z'}
}
function Hide-FailedSigningQueueItem($Projects,$Repo,$Run,$Attempt) {
    if ($Repo -cne $Projects[0].repository -or $Run -ne 777 -or $Attempt -ne 2) { throw 'Stale dismissal.' }
}
function Restart-SigningQueueItem($Item,[switch]$SetupFailure) {
    if (!$SetupFailure -or $Item.JobId -ne 123) { throw 'Unexpected retry.' }
}
'@ | Set-Content -LiteralPath (Join-Path $checkout 'SigningQueue.ps1')
    @'
param($Mode,$WorkerName,$EventSink,$SelectedRepository,$SelectedRun,$SelectedAttempt,$Decision)
if ($Mode -eq 'Register') { Write-Host 'Registration checked'; return }
if ($SelectedAttempt -ne 2) { throw 'Attempt changed. Refresh Waiting.' }
& $EventSink "Selected $SelectedRepository $SelectedRun $SelectedAttempt $Decision" '2026-01-01T19:11:00Z'
'@ | Set-Content -LiteralPath (Join-Path $checkout 'SigningWorker.ps1')
    function Invoke-AdapterFixture([string]$Action, [int]$Attempt = 2, [int]$ExitCode = 0, [switch]$WithRetention) {
        $output = & pwsh -NoLogo -NoProfile -NonInteractive -File (Join-Path $temp.FullName 'mock.ps1') (Join-Path $root 'tools/GuiWorker.ps1') $checkout $Action $Attempt -WithRetention:$WithRetention
        if ($LASTEXITCODE -ne $ExitCode) { throw "Unexpected exit code in $Action fixture $LASTEXITCODE. $output" }
        foreach ($line in $output) { $line | ConvertFrom-Json -DateKind String }
    }
    $status = Invoke-AdapterFixture Status
    Assert-Result ($status.coordinator -ceq 'fixture-owner/signer' -and $status.checkoutHead -ceq ('1'*40) -and $status.coordinatorHead -ceq ('2'*40)) 'Missing trusted private revision information.'
    Assert-Result ($status.type -ceq 'status' -and $status.connected -and $status.worker -ceq 'Custom-Worker') 'Invalid Status protocol.'
    $env:SIGNBOUNCER_TEST_DIFFERENT_QUEUE = '1'
    try {
        foreach ($mode in 'Queue','Sign','Setup','Reject','Retry','Dismiss','Archive','Retention') {
            $blocked = @(Invoke-AdapterFixture $mode 2 1)
            Assert-Result ($blocked[-1].message -match 'different signing queue') "A repurposed checkout accepted $mode."
        }
    } finally { Remove-Item Env:SIGNBOUNCER_TEST_DIFFERENT_QUEUE }
    $env:SIGNBOUNCER_TEST_COMPAT = '1'
    try {
        $blocked = Invoke-AdapterFixture Status
        Assert-Result ($blocked.connected -and $blocked.requiredAppVersion -ceq '88.0.0' -and $blocked.compatibilityError) 'Newer private main must pause signing even with an older local checkout.'
        $refusal = Invoke-AdapterFixture Sign 2 1
        Assert-Result ($refusal.message -match 'require SignBouncer v88.0.0') 'Selected signing bypassed the remote compatibility check.'
    } finally { Remove-Item Env:/SIGNBOUNCER_TEST_COMPAT }
    $item = Invoke-AdapterFixture Queue
    $queueWithSettings = @(Invoke-AdapterFixture Queue -WithRetention)
    Assert-Result ($queueWithSettings.Count -eq 2 -and $queueWithSettings[0].type -ceq 'retention' -and $queueWithSettings[0].days -eq 90 -and
        $queueWithSettings[0].records -eq 120 -and $queueWithSettings[0].canEdit -eq $true) 'Missing shared retention discovery.'
    $savedSettings = Invoke-AdapterFixture Retention
    Assert-Result ($savedSettings.type -ceq 'retention' -and $savedSettings.days -eq 33 -and $savedSettings.records -eq 5) 'Missing shared policy save acknowledgement.'
    Assert-Result ($item.batch -ceq 'app' -and $item.batches.app.Count -eq 2 -and $item.batches.setup.Count -eq 1 -and
        !$item.hasProgress -and $item.isTag) 'Legacy checkout lost the planned rounds or advertised unsupported live progress.'
    Assert-Result ($item.failedStep -ceq 'Authorize the private signing request') 'Setup failure did not reach the GUI.'
    $retry = Invoke-AdapterFixture Retry
    Assert-Result ($item.canDismiss -eq $true -and $item.kind -ceq 'SetupFailure') 'Missing shared dismissal action.'
    Assert-Result ((Invoke-AdapterFixture Dismiss).message -match 'Dismissed other-owner/app run 777 attempt 2') 'Missing dismissal confirmation.'
    Assert-Result ((Invoke-AdapterFixture Dismiss 1 1).message -eq 'Stale dismissal.') 'A stale dismissal was accepted.'
    Assert-Result ($retry.type -ceq 'trace' -and $retry.message -match 'accepted the retry') 'Setup recovery did not stop at a new approval.'
    try {
        $env:SIGNBOUNCER_TEST_STALE_POLICY = '1'
        Assert-Result ((Invoke-AdapterFixture Status).policyUpdateRequired -eq $true) 'A changed remote project policy was missed.'
        foreach ($action in 'Queue','Sign','Reject','Retry','Dismiss') {
            Assert-Result ((Invoke-AdapterFixture $action 2 1).message -match 'signing policy changed') "Stale policy accepted in $action."
        }
    } finally { Remove-Item Env:SIGNBOUNCER_TEST_STALE_POLICY -ErrorAction SilentlyContinue }
    $env:SIGNBOUNCER_TEST_STALE_CERT = '1'
    try {
        Assert-Result ((Invoke-AdapterFixture Sign 2 1).message -match 'signing policy changed') 'A stale certificate policy allowed signing.'
    } finally { Remove-Item Env:SIGNBOUNCER_TEST_STALE_CERT }
    $oldRetry = @(Invoke-AdapterFixture Retry 1 1)
    Assert-Result ($oldRetry[-1].message -match 'Stale setup failure') 'Stale setup failure was retried.'
    Assert-Result ($item.type -ceq 'item' -and $item.runId -eq 777 -and $item.sha -ceq ('a' * 40) -and $item.attempt -eq 2 -and $item.files.Count -eq 3 -and
        $item.waitingSince -cne $item.submittedAt -and [DateTimeOffset]$item.submittedAt -eq [DateTimeOffset]'2026-01-01T19:00:00Z' -and
        $item.reference -ceq 'v1.2.0-rc.1' -and $item.changesUrl -ceq "https://github.com/other-owner/app/commit/$('a' * 40)") 'Invalid Waiting row.'
    foreach ($action in 'Sign','Reject') {
        $trace = @(Invoke-AdapterFixture $action | Where-Object githubAt)
        Assert-Result ($trace.Count -eq 1 -and $trace[0].type -ceq 'trace' -and $trace[0].message -match 'other-owner/app 777 2') "Missing $action selection event."
    }
    $stale = @(Invoke-AdapterFixture Sign 1 1)
    Assert-Result ($stale[-1].message -match 'Attempt changed' -and $stale[-1].terminal) 'The failure banner lost the reason the worker stopped.'
    try {
        $env:SIGNBOUNCER_TEST_LEGACY_SELECTION='in_progress'
        $active = @(Invoke-AdapterFixture Sign | Where-Object type -CEQ 'progress')
        Assert-Result (!$active.Count) 'A legacy listener ending incorrectly archived an active public attempt.'
        $env:SIGNBOUNCER_TEST_LEGACY_SELECTION='completed'
        $finished = @(Invoke-AdapterFixture Sign | Where-Object type -CEQ 'progress')
        Assert-Result ($finished.Count -eq 1 -and $finished[0].phase -ceq 'complete' -and $finished[0].runId -eq 777 -and
            $finished[0].attempt -eq 2 -and $finished[0].finishedAt -and $finished[0].conclusion -ceq 'success') 'Legacy selection lost final status.'
    } finally { Remove-Item Env:SIGNBOUNCER_TEST_LEGACY_SELECTION -ErrorAction SilentlyContinue }
    $setup = @(Invoke-AdapterFixture Setup)
    Assert-Result (($setup.message -contains 'Registration checked') -and ($setup[-1].message -match 'complete')) 'Setup trace lost preflight output.'
    Write-Host 'Private signer scaffold, GUI worker modes and signing selection checks passed.'
    @'
param($Mode,$WorkerName,$EventSink,$SelectedRepository,$SelectedRun,$SelectedAttempt,$Decision,$ProgressSink,[switch]$RequirePending)
if (!$RequirePending) { throw 'Missing confirmation bound to an existing approval gate.' }
& $ProgressSink @{type='progress';repository=$SelectedRepository;runId=$SelectedRun;attempt=$SelectedAttempt;batch='app';phase='ready';at='2026-01-01T19:11:00Z'}
'@ | Set-Content -LiteralPath (Join-Path $checkout 'SigningWorker.ps1')
    $upgraded = Invoke-AdapterFixture Queue
    $signal = @(Invoke-AdapterFixture Sign | Where-Object type -CEQ 'progress')
    Assert-Result ($upgraded.hasProgress -and $signal.Count -eq 1 -and $signal[0].phase -ceq 'ready' -and $signal[0].attempt -eq 2) 'Upgraded checkout did not forward the verified progress record.'
} finally {
    if ($temp.Parent.FullName -eq [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetTempPath()) -and
        $temp.Name.StartsWith('worker-contract-')) { Remove-Item -LiteralPath $temp.FullName -Recurse -Force }
}
