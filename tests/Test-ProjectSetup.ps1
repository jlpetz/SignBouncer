#Requires -Version 7.6
# Offline setup contract. Git works against a temporary bare repository. GitHub responses and App key verification are fixtures.
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path "$PSScriptRoot/..").Path
. "$root/tools/ProjectSetup.ps1"
$appVersion = Get-BundledWorkerVersion
$fixture = [IO.Directory]::CreateTempSubdirectory('signbouncer-admin-test-')
$nativeGit = (Get-Command git.exe -CommandType Application | Select-Object -First 1).Source
$realGit = ${function:Invoke-SetupGit}
$oldAuthor = @{}
function Assert([bool]$Value, [string]$Message) { if (!$Value) { throw $Message } }
function Expect-Failure([scriptblock]$Action, [string]$Pattern) {
    try { & $Action; throw 'Unexpected success' } catch { if ($_.Exception.Message -notmatch $Pattern) { throw } }
}
function Run-TestGit([string[]]$Arguments) {
    $output = & $nativeGit @Arguments 2>$null
    if ($LASTEXITCODE) { throw "Fixture Git failed: $($Arguments -join ' ')" }
    return ($output -join [Environment]::NewLine).Trim()
}
$install = [pscustomobject]@{
    repository_selection='selected'
    permissions=[pscustomobject]@{ actions='write'; contents='read'; metadata='read' }
}
$warnings = @(Test-DispatchInstallation $install 3>&1 6>$null)
Assert ($warnings.Count -eq 0) 'Minimum dispatch permissions should pass quietly.'
$install.permissions.contents = 'write'
$install.repository_selection = 'all'
$warnings = (Test-DispatchInstallation $install 3>&1 6>$null) -join ' '
Assert ($warnings.Contains('contents write') -and $warnings.Contains('all repositories')) 'Setup missed excess dispatch access.'
$install.permissions.actions = 'read'
Expect-Failure { Test-DispatchInstallation $install } 'Actions write'

# Keep local worker locking in the fixture even when verifying the existing Setup connect/allowlist paths.
$hostReader = ${function:Get-SigningHost}
function Get-SigningHost([string]$Path) {
    $settings = & $hostReader $Path
    $settings.Root = Join-Path $fixture.FullName ([IO.Path]::GetFileName($settings.Root))
    $settings
}
function Invoke-SetupGit([string]$Directory, [string[]]$Arguments) {
    $copy = $Arguments.Clone()
    switch ($copy[0]) {
        'push' {
            if ($state.failPush) { throw 'Fixture push interrupted' }
            if ($copy[1] -eq '-u') { $copy = @('push',$bare,$copy[-1]) } else { throw 'Unexpected push' }
        }
        'fetch' { $copy[[Array]::IndexOf($copy,'origin')] = $bare }
        'pull' { $copy = @('pull','--ff-only',$bare,'main') }
        'ls-remote' { $copy[-1] = $bare }
    }
    return & $realGit $Directory $copy
}
function Invoke-GitHub([string[]]$Arguments, [string]$InputText, [switch]$AllowMissing) {
    switch ($Arguments[0]) {
        repo {
            if ($Arguments[1] -ceq 'create') {
                Assert (($Arguments -join ' ') -ceq 'repo create owner/signer --private') 'Unexpected repository creation'
                Assert (!$state.repo) 'Duplicated creation'
                $state.repo = $true; $state.create++
                return
            }
            if ($Arguments[1] -ceq 'clone') {
                $cloneOptions = if ($Arguments.Length -gt 4) { $Arguments[5..($Arguments.Length - 1)] }
                $null = Run-TestGit (@('clone') + @($cloneOptions | Where-Object { $_ }) + @($bare,$Arguments[3]))
                $null = Run-TestGit @('-C',$Arguments[3],'remote','set-url','origin','https://github.com/owner/signer.git')
                return
            }
        }
        api {
            if ($Arguments[1] -ceq 'graphql') {
                Assert (($Arguments -join ' ') -ceq 'api graphql --input -') 'Unexpected GraphQL request.'
                $payload = $InputText | ConvertFrom-Json
                $change = $payload.variables.input
                Assert ($payload.query -match 'createCommitOnBranch' -and $change.branch.repositoryNameWithOwner -ceq 'owner/signer' -and
                    $change.branch.branchName -ceq 'main' -and $change.expectedHeadOid -ceq (Run-TestGit @("--git-dir=$bare",'rev-parse','main')) -and
                    $change.fileChanges.additions.Count -eq 1 -and $change.fileChanges.additions[0].path -ceq 'signbouncer-worker.json') 'Unreviewed commit target, parent or files.'
                $bytes = [Convert]::FromBase64String($change.fileChanges.additions[0].contents)
                Assert ([Text.Encoding]::UTF8.GetString($bytes) -ceq (Read-WorkerTemplateText 'signbouncer-worker.json')) 'Installed bytes differ from the bundle.'
                if ($state.denyReview) {
                    $failure = [InvalidOperationException]::new('Fixture required check.')
                    $failure.Data['WorkerReviewRequired'] = $true
                    throw $failure
                }
                if ($state.compareAndSwapFails) { throw 'Fixture main changed after review; expectedHeadOid failed.' }
                $tempClone = Join-Path $fixture.FullName ("worker-" + [guid]::NewGuid())
                $null = Run-TestGit @('clone',$bare,$tempClone)
                [IO.File]::WriteAllBytes((Join-Path $tempClone 'signbouncer-worker.json'),$bytes)
                $null = Run-TestGit @('-C',$tempClone,'commit','-am','Install reviewed worker files')
                $null = Run-TestGit @('-C',$tempClone,'push','origin','main')
                $state.installs++
                $oid = Run-TestGit @('-C',$tempClone,'rev-parse','HEAD')
                return @{data=@{createCommitOnBranch=@{commit=@{oid=$oid;parents=@{nodes=@(@{oid=$change.expectedHeadOid})}}}}} | ConvertTo-Json -Depth 8
            }
            Assert (($Arguments -join ' ') -ceq 'api --method PUT repos/owner/signer/contents/signing-projects.json --input -') 'Unexpected API write'
            $payload = $InputText | ConvertFrom-Json
            Assert ($payload.sha -ceq (Run-TestGit @("--git-dir=$bare",'rev-parse','main:signing-projects.json'))) 'Missing expected prior policy blob'
            Assert ($payload.branch -ceq 'main') 'Wrong write branch'
            if ($state.rejectWrite) { throw 'Fixture: policy changed; retry after review' }
            $tempClone = Join-Path $fixture.FullName ("policy-" + [guid]::NewGuid())
            $null = Run-TestGit @('clone',$bare,$tempClone)
            [IO.File]::WriteAllBytes((Join-Path $tempClone 'signing-projects.json'),[Convert]::FromBase64String($payload.content))
            $null = Run-TestGit @('-C',$tempClone,'commit','-am',$payload.message)
            $null = Run-TestGit @('-C',$tempClone,'push','origin','main')
            $state.saves++
            $state.lastCommitMessage = $payload.message
            return (@{content=@{sha=(Run-TestGit @('-C',$tempClone,'rev-parse','HEAD:signing-projects.json'))}
                commit=@{sha=(Run-TestGit @('-C',$tempClone,'rev-parse','HEAD'));parents=@(@{sha=(Run-TestGit @('-C',$tempClone,'rev-parse','HEAD^'))})}} | ConvertTo-Json -Depth 5)
        }
        secret {
            Assert (($Arguments -join ' ') -ceq 'secret set SIGNING_SOURCE_READ_TOKEN_EXAMPLE --repo owner/signer') 'Wrong reader destination'
            Assert ($InputText -ceq 'fixture-read-token') 'Reader secret must use stdin only'
            $state.reader = $true
            return
        }
        workflow {
            Assert (($Arguments -join ' ') -ceq 'workflow run release.yml --repo source/next --ref main') 'Unexpected rehearsal dispatch'
            $state.rehearsals++
            return
        }
    }
    throw "Unexpected GitHub operation $($Arguments[0])"
}
function Get-Resource([string]$Path, [switch]$AllowMissing) {
    switch -Regex ($Path) {
        '\Arepos/owner/signer\z' {
            if ($state.repo) { return @{ full_name='owner/signer';private=$state.private;default_branch='main';permissions=@{admin=!$state.readOnly;push=!$state.readOnly} } }
            if ($AllowMissing) { return }
            throw 'Fixture coordinator missing'
        }
        '\Arepos/source/(demo|next|other)\z' { return @{full_name=$Path.Substring(6);private=$false;default_branch='main';permissions=@{admin=$true;push=$true}} }
        '\Arepos/owner/signer/git/ref/heads/main\z' {
            return @{ref='refs/heads/main'; object=@{type='commit'; sha=(Run-TestGit @("--git-dir=$bare",'rev-parse','main'))}}
        }
        '\Arepos/owner/signer/branches/main\z' {
            return @{name='main'; protected=[bool]$state.protected; commit=@{sha=(Run-TestGit @("--git-dir=$bare",'rev-parse','main'))}}
        }
        '\Arepos/owner/signer/rules/branches/main\z' { return @{type=$state.ruleType} }
        '\Arepos/owner/signer/branches/main/protection\z' {
            if ($state.hideRules) { throw 'Fixture permission failure reading branch protection.' }
            return @{allow_force_pushes=@{enabled=$false}}
        }
        '\Arepos/owner/signer/pulls\?state=open&base=main&sort=created&direction=asc&per_page=100&page=1\z' {
            if ($state.hasOverlaps) { foreach ($number in 5,6) { @{state='open';base=@{ref='main';repo=@{full_name='owner/signer'}};number=$number} } }
            return
        }
        '\Arepos/owner/signer/pulls/(5|6)/files\?per_page=100&page=1\z' {
            if ($state.identical) {
                if ($Matches[1] -ceq '5') { @{filename='team-extra.ps1';status='modified';sha=('c'*40)} }
                return @{filename='signbouncer-worker.json';status='modified';sha=$state.bundledBlob}
            }
            if ($Matches[1] -ceq '5') { @{filename='team.ps1'}; @{filename='moved-marker.json';previous_filename='signbouncer-worker.json'} }
            else { @{filename='signbouncer-worker.json'} }
            return
        }
        '\Arepos/owner/signer/compare/main\.\.\.([0-9a-f]{40})\?per_page=1\z' {
            $head = $Matches[1]
            $tip = Run-TestGit @("--git-dir=$bare",'rev-parse','main')
            $base = & $nativeGit "--git-dir=$bare" merge-base $tip $head 2>$null
            $status = if ($tip -ceq $head) { 'identical' } elseif ($base -ceq $head) { 'behind' } else { 'diverged' }
            return @{status=$status; merge_base_commit=@{sha=$base}; base_commit=@{sha=$tip}}
        }
        '\Arepos/owner/signer/branches\?per_page=1\z' {
            if (Run-TestGit @("--git-dir=$bare",'for-each-ref','--format=%(refname)','refs/heads/')) { return @{name='main'} }
            return
        }
        '\Arepos/owner/signer/contents/signing-projects.json\?ref=refs%2Fheads%2Fmain\z' {
            $policy = Run-TestGit @("--git-dir=$bare",'show','main:signing-projects.json')
            $bytes = [Text.Encoding]::UTF8.GetBytes($policy)
            return @{type='file';path='signing-projects.json';encoding='base64';size=$bytes.Length;sha=(Run-TestGit @("--git-dir=$bare",'rev-parse','main:signing-projects.json'))
                content=[Convert]::ToBase64String($bytes)}
        }
        '\Arepos/owner/signer/actions/secrets/SIGNING_SOURCE_READ_TOKEN_EXAMPLE\z' { if ($state.reader) { return @{name='SIGNING_SOURCE_READ_TOKEN_EXAMPLE'} } }
        '\Arepos/source/next/actions/workflows/release\.yml\z' { return @{state='active'} }
        '\Arepos/source/next/actions/workflows/release\.yml/runs\?per_page=100\z' {
            if ($state.unreadableRuns) { throw 'Fixture Actions read access refused.' }
            return @{total_count=101;workflow_runs=@(@{id=12;run_number=2;status='waiting'},@{id=11;run_number=1;status='completed'})}
        }
        '\Arepos/owner/signer/actions/workflows/sign\.yml/runs\?per_page=100\z' {
            return @{total_count=4;workflow_runs=@(
                @{id=33;run_number=3;status='queued';display_title='source/next 12/1 app'}
                @{id=32;run_number=2;status='in_progress';display_title='next 12/1 setup'}
                @{id=31;run_number=1;status='waiting';display_title='source/demo 11/1 app'}
                @{id=30;run_number=4;status='waiting';display_title='customized run name'})}
        }
        '\Arepos/owner/signer/actions/workflows/sign\.yml/runs\?status=([a-z_]+)&per_page=1\z' {
            if ($state.busySigning -and $Matches[1] -ceq 'in_progress') { return @{total_count=1;workflow_runs=@(@{id=42;status='in_progress'})} }
            return @{total_count=0;workflow_runs=@()}
        }
        '\Arepos/source/next/environments/signing\z' { return @{deployment_branch_policy=@{custom_branch_policies=$true};protection_rules=@(@{type='required_reviewers';reviewers=@(1)})} }
        '\Arepos/source/next/environments/signing/deployment-branch-policies\?per_page=100&page=1\z' { return @{branch_policies=@(@{type='branch';name='main'},@{type='tag';name='v*.*.*'})} }
        'SIGNING_APP_PRIVATE_KEY\z' { return }
        '(SIGNING_CERTIFICATE_BASE64|SIGNING_REPOSITORY|SIGNING_APP_CLIENT_ID)\z' { return @{name='fixture'} }
        default { throw "Unexpected fixture resource $Path" }
    }
}
try {
    foreach ($name in 'GIT_AUTHOR_NAME','GIT_AUTHOR_EMAIL','GIT_COMMITTER_NAME','GIT_COMMITTER_EMAIL') {
        $oldAuthor[$name] = [Environment]::GetEnvironmentVariable($name)
        [Environment]::SetEnvironmentVariable($name, $(if ($name.EndsWith('_EMAIL')) {'ci@example.invalid'} else {'Fixture'}))
    }
    $bare = Join-Path $fixture.FullName 'bare.git'
    $null = Run-TestGit @('init','--bare','--initial-branch=main',$bare)
    $state = @{repo=$false;private=$true;create=0;saves=0;rehearsals=0;failPush=$true}
    $rsa = [Security.Cryptography.RSA]::Create(2048)
    $request = [Security.Cryptography.X509Certificates.CertificateRequest]::new('CN=Setup fixture',$rsa,'SHA256',[Security.Cryptography.RSASignaturePadding]::Pkcs1)
    $oids = [Security.Cryptography.OidCollection]::new()
    $null = $oids.Add([Security.Cryptography.Oid]::new('1.3.6.1.5.5.7.3.3'))
    $request.CertificateExtensions.Add([Security.Cryptography.X509Certificates.X509EnhancedKeyUsageExtension]::new($oids,$true))
    $cert = $request.CreateSelfSigned([DateTimeOffset]::UtcNow.AddDays(-1),[DateTimeOffset]::UtcNow.AddDays(1))
    $certPath = Join-Path $fixture.FullName 'publisher.cer'
    try { [IO.File]::WriteAllBytes($certPath,$cert.RawData) } finally { $cert.Dispose(); $rsa.Dispose() }
    $target = Join-Path $fixture.FullName 'checkout with spaces'
    $form = @{action='coordinator';project='source/demo';coordinator='owner/signer';checkout=$target;certificatePath=$certPath;appVersion=$appVersion
        appFiles=@('app.exe','uninstaller.exe');installerFile='setup.exe';sourceTokenSecret='SIGNING_SOURCE_READ_TOKEN_EXAMPLE'}
    Expect-Failure { Invoke-ProjectSetup $form } 'Fixture push interrupted'
    Assert ($state.create -eq 1) 'Private coordinator creation failed'
    $reviewed = Run-TestGit @('-C',$target,'rev-parse','HEAD')
    $null = Run-TestGit @('-C',$target,'rm','SigningHost.ps1')
    $null = Run-TestGit @('-C',$target,'commit','--amend','--no-edit')
    Expect-Failure { Invoke-ProjectSetup $form } 'different file set'
    Assert (!(Run-TestGit @("--git-dir=$bare",'for-each-ref','--format=%(refname)','refs/heads/'))) 'Partial root published'
    $null = Run-TestGit @('-C',$target,'reset','--hard',$reviewed)
    $state.failPush = $false
    Invoke-ProjectSetup $form
    Assert ((Run-TestGit @("--git-dir=$bare",'rev-parse','main')) -ceq $reviewed) 'Greenfield bootstrap did not publish the reviewed root'
    Invoke-ProjectSetup $form
    Assert ($state.create -eq 1) 'Coordinator setup failed idempotence'
    $connect = $form.Clone()
    $connect.Remove('appVersion')
    $connect.checkout = Join-Path $fixture.FullName 'replacement host'
    Invoke-ProjectSetup $connect
    Assert ((Run-TestGit @('-C',$connect.checkout,'rev-parse','HEAD')) -ceq $reviewed) 'An existing coordinator could not be connected on a new host.'
    $form.action = 'allowlist'; $form.project = 'source/next'
    $state.rejectWrite = $true
    Expect-Failure { Invoke-ProjectSetup $form } 'policy changed'
    Assert (!(Invoke-SetupGit $target @('status','--porcelain'))) 'Failed policy publication dirtied the checkout'
    $state.rejectWrite = $false
    Invoke-ProjectSetup $form
    Invoke-ProjectSetup $form
    Assert ($state.saves -eq 1) 'Allowlist should update once'
    $form.installerFile = 'different-setup.exe'
    Expect-Failure { Invoke-ProjectSetup $form } 'different private policy'
    $form.action = 'reader'; $form.readerToken='fixture-read-token'
    $messages = (& { Invoke-ProjectSetup $form } 6>&1) -join ' '
    Assert ($state.reader -and !$messages.Contains('fixture-read-token')) 'Reader exposed or unsaved'
    $badField = $form.Clone(); $badField.clientId = $form.readerToken
    Expect-Failure { Invoke-ProjectSetup $badField } 'contains credential text'
    $form.action = 'rehearse'
    Invoke-ProjectSetup $form
    Assert ($state.rehearsals -eq 1) 'Missing rehearsal'
    $form.action = 'check'
    $messages = (& { Invoke-ProjectSetup $form } 6>&1) -join ' '
    Assert ($messages.Contains('Authorize this project')) 'Missing PEM remediation'
    $state.private = $false; $form.action='reader'
    Expect-Failure { Invoke-ProjectSetup $form } 'private repository'
    Assert ($state.saves -eq 1) 'Unexpected allowlist overwrite'
    $junction = Join-Path $fixture.FullName 'linked'
    $null = New-Item -Path $junction -ItemType Junction -Target $target
    try { Expect-Failure { Get-CheckoutTarget $junction $form.coordinator } 'junctions' } finally { [IO.Directory]::Delete($junction) }

    # A local reader may update to the exact reviewed remote main even without permission to publish changes.
    $state.private = $true
    $state.readOnly = $true
    $before = Run-TestGit @('-C',$target,'rev-parse','HEAD')
    $maker = Join-Path $fixture.FullName 'coordinator admin'
    $null = Run-TestGit @('clone',$bare,$maker)
    [IO.File]::WriteAllText((Join-Path $maker 'WorkerUpdate.txt'), 'Reviewed update')
    $null = Run-TestGit @('-C',$maker,'add','--','WorkerUpdate.txt')
    $null = Run-TestGit @('-C',$maker,'commit','-m','Update coordinator')
    $null = Run-TestGit @('-C',$maker,'push','origin','main')
    $after = Run-TestGit @('-C',$maker,'rev-parse','HEAD')
    $update = @{action='update-worker';coordinator='owner/signer';checkout=$target;checkoutHead=$before;coordinatorHead=$after;appVersion=$appVersion}
    Assert (!(Sync-LocalPolicyCommit $update @($before) $after 'signing-policy.json') -and
        (Run-TestGit @('-C',$target,'rev-parse','HEAD')) -ceq $before) 'Certificate automation pulled an unrelated checkout update.'
    $check = $update.Clone(); $check.action = 'check-template'
    $inspection = Invoke-ProjectSetup $check | ConvertFrom-Json
    Assert ($inspection.templateStatus -ceq 'current' -and !$inspection.files.Count -and !$inspection.canWrite -and
        $inspection.reviewId -cmatch '\A[a-f0-9]{64}\z' -and $inspection.bundleVersion -ceq $appVersion) 'A reader must be able to check private main without changing the local checkout.'
    $check.action = 'propose-template'
    Expect-Failure { Invoke-ProjectSetup $check } 'write access'
    $invalid = $update.Clone(); $invalid.Remove('appVersion')
    Expect-Failure { Invoke-ProjectSetup $invalid } 'application version'
    foreach ($invalidVersion in 'broken','0.1.0') {
        $invalid = $update.Clone(); $invalid.appVersion = $invalidVersion
        Expect-Failure { Invoke-ProjectSetup $invalid } 'application version'
    }
    $laterApp = $update.Clone()
    $laterApp.appVersion = ([version]$appVersion).ToString(2) + '.' + (([version]$appVersion).Build + 1)
    $laterApp.action = 'check-template'
    Assert ((Invoke-ProjectSetup $laterApp | ConvertFrom-Json).templateStatus -ceq 'current') 'A later GUI patch must accept a compatible bundled worker.'
    $invalid = $update.Clone(); $invalid.coordinator = ''
    Expect-Failure { Invoke-ProjectSetup $invalid } 'exact GitHub'
    $invalid = $update.Clone(); $invalid.checkout = ''
    Expect-Failure { Invoke-ProjectSetup $invalid } 'absolute local folder'
    $invalid = $update.Clone(); $invalid.checkoutHead = ''
    Expect-Failure { Invoke-ProjectSetup $invalid } 'Refresh the worker status'
    $invalid = $update.Clone(); $invalid.coordinatorHead = $before
    Expect-Failure { Invoke-ProjectSetup $invalid } 'changed or diverged'
    $invalid = $update.Clone(); $invalid.checkout = Join-Path $fixture.FullName 'missing'
    Expect-Failure { Invoke-ProjectSetup $invalid } 'existing private'
    Assert (!(Test-Path -LiteralPath $invalid.checkout)) 'Update created a missing checkout.'
    $null = Run-TestGit @('-C',$target,'remote','set-url','origin','https://github.com/owner/wrong.git')
    Expect-Failure { Invoke-ProjectSetup $update } 'remotes'
    $null = Run-TestGit @('-C',$target,'remote','set-url','origin','https://github.com/owner/signer.git')
    $scratch = Join-Path $target 'Untracked.txt'
    [IO.File]::WriteAllText($scratch,'operator edit')
    Expect-Failure { Invoke-ProjectSetup $update } 'pending changes'
    [IO.File]::Delete($scratch)
    $workerStore = [IO.Directory]::CreateDirectory((Get-SigningHost (Join-Path $target 'signing-host.json')).Root).FullName
    $lockProbe = [IO.File]::Open((Join-Path $workerStore 'worker.lock'),'OpenOrCreate','ReadWrite','None')
    try { Expect-Failure { Invoke-ProjectSetup $update } 'Another worker is active' } finally { $lockProbe.Dispose() }
    $null = Run-TestGit @('-C',$target,'commit','--allow-empty','-m','Operator local commit')
    $diverged = $update.Clone(); $diverged.checkoutHead = Run-TestGit @('-C',$target,'rev-parse','HEAD')
    Expect-Failure { Invoke-ProjectSetup $diverged } 'changed or diverged'
    $null = Run-TestGit @('-C',$target,'reset','--hard',$before)
    $hook = Join-Path $target '.git/hooks/post-merge'
    [IO.File]::WriteAllText($hook,"#!/bin/sh`necho unexpected > hook-ran.txt`n", [Text.UTF8Encoding]::new($false))
    $updated = Invoke-ProjectSetup $update | ConvertFrom-Json
    Assert ($updated.message -like "*$($after.Substring(0,7))*" -and (Run-TestGit @('-C',$target,'rev-parse','HEAD')) -ceq $after) 'Reader failed to fast-forward to the approved commit.'
    Assert (!(Test-Path -LiteralPath (Join-Path $target 'hook-ran.txt'))) 'A repository hook ran during the update.'
    Expect-Failure { Invoke-ProjectSetup $update } 'checkout revision'
    $update.checkoutHead = $after
    $unchanged = Invoke-ProjectSetup $update | ConvertFrom-Json
    Assert ($unchanged.message -eq $updated.message) 'An already updated checkout should be idempotent.'
    Assert ($state.create -eq 1 -and $state.saves -eq 1) 'Updating a local checkout created a repository or published policy.'
    $update.action = 'propose-template'
    Expect-Failure { Invoke-ProjectSetup $update } 'write access'
    $update.action = 'update-worker'
    # An ignored junction in the checkout must not turn a remote addition into a write elsewhere.
    $outside = [IO.Directory]::CreateDirectory((Join-Path $fixture.FullName 'outside')).FullName
    $alias = Join-Path $target 'extra'
    $null = New-Item -Path $alias -ItemType Junction -Target $outside
    [IO.File]::AppendAllText((Join-Path $target '.git/info/exclude'), "`nextra/`n")
    try {
        $added = [IO.Directory]::CreateDirectory((Join-Path $maker 'extra')).FullName
        [IO.File]::WriteAllText((Join-Path $added 'file.txt'),'fixture')
        $null = Run-TestGit @('-C',$maker,'add','extra/file.txt')
        $null = Run-TestGit @('-C',$maker,'commit','-m','Fixture directory change')
        $null = Run-TestGit @('-C',$maker,'push','origin','main')
        $update.coordinatorHead = Run-TestGit @('-C',$maker,'rev-parse','HEAD')
        Expect-Failure { Invoke-ProjectSetup $update } 'junctions|pending changes'
        Assert (!(Test-Path -LiteralPath (Join-Path $outside 'file.txt'))) 'Update followed an ignored junction.'
        Assert ((Run-TestGit @('-C',$target,'rev-parse','HEAD')) -ceq $after) 'Rejected update moved the local branch.'
    } finally { [IO.Directory]::Delete($alias) }
    $hostConfigPath = Join-Path $maker 'signing-host.json'
    $hostConfig = Get-Content -Raw -LiteralPath $hostConfigPath | ConvertFrom-Json -AsHashtable
    $hostConfig.coordinator = 'owner/other'
    [IO.File]::WriteAllText($hostConfigPath, ($hostConfig | ConvertTo-Json))
    $null = Run-TestGit @('-C',$maker,'commit','-am','Fixture invalid repository identity')
    $null = Run-TestGit @('-C',$maker,'push','origin','main')
    $update.coordinatorHead = Run-TestGit @('-C',$maker,'rev-parse','HEAD')
    Expect-Failure { Invoke-ProjectSetup $update } 'different private coordinator'
    $hostConfig.coordinator = 'owner/signer'
    $hostConfig.storageDirectory = 'new worker storage'
    [IO.File]::WriteAllText($hostConfigPath, ($hostConfig | ConvertTo-Json))
    $null = Run-TestGit @('-C',$maker,'commit','-am','Fixture move worker storage')
    $null = Run-TestGit @('-C',$maker,'push','origin','main')
    $update.coordinatorHead = Run-TestGit @('-C',$maker,'rev-parse','HEAD')
    $newRoot = [IO.Directory]::CreateDirectory((Get-SigningHost $hostConfigPath).Root).FullName
    $otherWorker = [IO.File]::Open((Join-Path $newRoot 'worker.lock'),'OpenOrCreate','ReadWrite','None')
    try { Expect-Failure { Invoke-ProjectSetup $update } 'Another worker is active' } finally { $otherWorker.Dispose() }
    Assert ((Run-TestGit @('-C',$target,'rev-parse','HEAD')) -ceq $after) 'New host policy or lock validation moved the approved checkout.'
    $markerPath = Join-Path $maker 'signbouncer-worker.json'
    $stock = Get-Content -LiteralPath $markerPath -Raw
    $olderVersion = '0.2.0'
    $newerVersion = ([version]$appVersion).ToString(2) + '.' + (([version]$appVersion).Build + 1)
    foreach ($case in 'minimumAppVersion','templateVersion','workerProtocol','schema','removed','loweredTemplate','loweredMinimum','malformed') {
        $marker = $stock | ConvertFrom-Json
        switch ($case) {
            'removed' { [IO.File]::Delete($markerPath) }
            'loweredTemplate' { $marker.templateVersion = $olderVersion }
            'loweredMinimum' { $marker.minimumAppVersion = $olderVersion }
            'malformed' { [IO.File]::WriteAllText($markerPath,'{') }
            'workerProtocol' { $marker.workerProtocol++ }
            'schema' { $marker.schema++ }
            default { $marker.$case = $newerVersion }
        }
        if ($case -cnotin 'removed','malformed') { [IO.File]::WriteAllText($markerPath,($marker | ConvertTo-Json)) }
        $null = Run-TestGit @('-C',$maker,'add','-A','--','signbouncer-worker.json')
        $null = Run-TestGit @('-C',$maker,'commit','-m',"Fixture $case compatibility record")
        $null = Run-TestGit @('-C',$maker,'push','origin','main')
        $update.coordinatorHead = Run-TestGit @('-C',$maker,'rev-parse','HEAD')
        Expect-Failure { Invoke-ProjectSetup $update } 'Update SignBouncer|compatibility|marker'
        Assert ((Run-TestGit @('-C',$target,'rev-parse','HEAD')) -ceq $after) "Incompatible target $case changed the checkout."
        if ($case -ceq 'templateVersion') {
            $connect.checkout = Join-Path $fixture.FullName 'incompatible remote'
            Expect-Failure { Invoke-ProjectSetup $connect } 'Update SignBouncer|compatibility'
            Assert (!(Test-Path -LiteralPath $connect.checkout)) 'A first-time connection installed incompatible worker files.'
            $connect.checkout = $target
            Expect-Failure { Invoke-ProjectSetup $connect } 'Update SignBouncer|compatibility'
            Assert ((Run-TestGit @('-C',$target,'rev-parse','HEAD')) -ceq $after) 'Existing setup fast-forward bypassed compatibility.'
        }
    }

    # The installed app compares against private main, including when a PC has not fetched its latest commit.
    $oldMarker = [ordered]@{schema=1; templateVersion='0.2.3'; minimumAppVersion='0.2.3'; workerProtocol=1}
    [IO.File]::WriteAllText($markerPath, ($oldMarker | ConvertTo-Json).Replace("`r`n","`n") + "`n")
    $null = Run-TestGit @('-C',$maker,'commit','-am','Fixture stock 0.2.3 worker declaration')
    $null = Run-TestGit @('-C',$maker,'push','origin','main')
    $target = Join-Path $fixture.FullName 'older stock worker'
    $null = Run-TestGit @('clone',$bare,$target)
    $null = Run-TestGit @('-C',$target,'remote','set-url','origin','https://github.com/owner/signer.git')
    $null = Run-TestGit @('-C',$maker,'commit','--allow-empty','-m','Independently reviewed private main')
    $null = Run-TestGit @('-C',$maker,'push','origin','main')
    $plan = $update.Clone()
    $plan.checkout = $target; $plan.checkoutHead = Run-TestGit @('-C',$target,'rev-parse','HEAD')
    $plan.action = 'check-template'; $plan.coordinatorHead = Run-TestGit @('-C',$maker,'rev-parse','HEAD')
    $state.readOnly = $false
    $inspection = Invoke-ProjectSetup $plan | ConvertFrom-Json
    Assert ($inspection.files.Count -eq 1 -and $inspection.files[0] -ceq 'signbouncer-worker.json' -and
        !$inspection.reviewRequired -and $inspection.canWrite -and (Run-TestGit @('-C',$target,'rev-parse','HEAD')) -ceq $plan.checkoutHead) 'Review must find the remote stock update before syncing the PC.'
    $apply = $plan.Clone(); $apply.action = 'apply-template'; $apply.reviewId = '0'*64
    Expect-Failure { Invoke-ProjectSetup $apply } 'differs from the reviewed'
    $apply.reviewId = $inspection.reviewId
    $state.protected = $true; $state.ruleType = 'pull_request'
    $blocked = Invoke-ProjectSetup $apply | ConvertFrom-Json
    Assert ($blocked.reviewRequired -and !$state.installs -and !$blocked.pullRequest) 'Protected main received a direct write or unrequested pull request.'
    $state.ruleType = 'non_fast_forward'; $state.hideRules = $true; $state.hasOverlaps = $true
    $covered = Invoke-ProjectSetup $apply | ConvertFrom-Json
    Assert ($covered.reviewRequired -and $covered.pullRequests.Count -eq 2 -and $covered.pullRequest -ceq 'https://github.com/owner/signer/pull/5' -and
        $covered.pullRequests[1] -ceq 'https://github.com/owner/signer/pull/6' -and !$state.installs) 'An existing review or rename was overlooked.'
    $manual = $apply.Clone(); $manual.action = 'propose-template'
    Assert ((Invoke-ProjectSetup $manual | ConvertFrom-Json).pullRequest -ceq $covered.pullRequest) 'Explicit review duplicated an existing change.'
    $state.identical = $true
    $state.bundledBlob = Run-TestGit @('-C',$root,'hash-object','template/signer/signbouncer-worker.json')
    $informational = Invoke-ProjectSetup $plan | ConvertFrom-Json
    Assert (!$informational.reviewRequired -and $informational.pullRequests.Count -eq 2 -and $informational.message -match 'same file contents') 'Matching bundled changes and extra team files on existing PRs unnecessarily blocked installation.'
    $state.hasOverlaps = $false; $state.denyReview = $true
    $denied = Invoke-ProjectSetup $apply | ConvertFrom-Json
    Assert ($denied.reviewRequired -and !$denied.pullRequest -and $denied.message -match 'GitHub requires' -and !$state.installs) 'A confirmed GitHub rejection should offer manual review.'
    $apply.checkoutHead = $plan.checkoutHead = $plan.coordinatorHead
    $inspection = Invoke-ProjectSetup $plan | ConvertFrom-Json
    Assert (!$inspection.reviewRequired) 'Force-push protection alone must allow an ordinary direct update.'
    $apply.reviewId = $inspection.reviewId
    $state.denyReview = $false; $state.busySigning = $true
    $busyResult = Invoke-ProjectSetup $apply | ConvertFrom-Json
    Assert ($busyResult.deferred -and !$busyResult.reviewRequired -and !$state.installs) 'An active private signing job should defer the worker update.'
    $state.busySigning = $false; $state.compareAndSwapFails = $true
    Expect-Failure { Invoke-ProjectSetup $apply } 'expectedHeadOid'
    Assert (!$state.installs -and (Run-TestGit @('-C',$target,'rev-parse','HEAD')) -ceq $plan.coordinatorHead) 'Failed coordinator update did not preserve the reviewed local sync.'
    $state.compareAndSwapFails = $false
    $installed = Invoke-ProjectSetup $apply | ConvertFrom-Json
    Assert ($installed.templateStatus -ceq 'current' -and $state.installs -eq 1 -and
        (Run-TestGit @('-C',$target,'rev-parse','HEAD')) -ceq (Run-TestGit @("--git-dir=$bare",'rev-parse','main'))) 'Direct install did not synchronize the reviewed commit.'
    $plan.checkoutHead = $plan.coordinatorHead = Run-TestGit @('-C',$target,'rev-parse','HEAD')
    $done = Invoke-ProjectSetup $plan | ConvertFrom-Json
    Assert ($done.templateStatus -ceq 'current' -and !$done.files.Count) 'A completed worker update was offered again.'
    $null = Run-TestGit @('-C',$maker,'pull','--ff-only','origin','main')

    # Use the real source setup control flow and redirect only its GitHub CLI / JWT transport in an isolated copy.
    $sourceFixture = [IO.Directory]::CreateDirectory((Join-Path $fixture.FullName 'source')).FullName
    Copy-Item -LiteralPath "$root/tools/Configure-Source.ps1","$root/tools/SetupGitHub.ps1" -Destination $sourceFixture
    $overrides = @'
function Get-SetupGitHubCli { 'isolated-fixture' }
function Test-DispatchKey([string]$Pem,[string]$ClientId,[string]$CoordinatorRepository) {
    if ($Pem -cne 'synthetic-pem-input' -or $ClientId -cne 'fixture-id' -or $CoordinatorRepository -cne 'owner/signer') { throw 'Wrong source key, App or installation' }
}
function Get-Resource([string]$Path,[switch]$AllowMissing) {
    switch -Regex ($Path) {
        '\Arepos/source/next\z' { return @{full_name='source/next';private=$false;permissions=@{admin=$true}} }
        '\Arepos/owner/signer\z' { if ($src.visibleQueue) { return @{full_name='owner/signer';private=$true} }; return }
        '\Arepos/owner/signer/contents/signing-policy\.json\?ref=refs%2Fheads%2Fmain\z' {
            $policy = @{certificateRepository='publisher/certificates';certificateSha256=(Get-FileHash $certPath).Hash;certificateQueueId=$src.queueId}
            return @{type='file';path='signing-policy.json';encoding='base64';content=[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($policy | ConvertTo-Json)))}
        }
        '\Auser\z' { return @{login='reviewer'} }
        '\Ausers/reviewer\z' { return @{id=7} }
        '/environments/signing\z' { if ($src.effects.Contains('environment')) { return @{deployment_branch_policy=@{custom_branch_policies=$true};protection_rules=@(@{type='required_reviewers';prevent_self_review=$true;reviewers=@(@{type='User';reviewer=@{id=7}})})} }; return }
        'branch-policies\?per_page=100&page=1\z' {
            if ($src.broad) { return @{branch_policies=@(1..100 | ForEach-Object { @{name='main';type='branch'} })} }
            return @{branch_policies=@($src.rules)}
        }
        'branch-policies\?per_page=100&page=2\z' { return @{branch_policies=@(@{name='*';type='branch'})} }
        'variables/SIGNING_APP_CLIENT_ID\z' { if ($src.effects.Contains('SIGNING_APP_CLIENT_ID')) { return @{value='fixture-id'} }; return }
        'variables/SIGNING_CERTIFICATE_REPOSITORY\z' { if ($src.effects.Contains('SIGNING_CERTIFICATE_REPOSITORY')) { return @{value='publisher/certificates'} }; return }
        '/secrets/([^/]+)\z' { if ($src.effects.Contains($Matches[1])) { return @{name=$Matches[1]} }; return }
        default { throw "Unexpected source fixture GET $Path" }
    }
}
function Invoke-GitHub([string[]]$Arguments,[string]$InputText) {
    if ($Arguments[0] -ceq 'api') {
        if ($Arguments[2] -ceq 'PUT') {
            $cfg = $InputText | ConvertFrom-Json
            if ($cfg.reviewers[0].id -ne 7 -or $cfg.can_admins_bypass -or !$cfg.deployment_branch_policy.custom_branch_policies) { throw 'Unexpected reviewer configuration' }
            $src.effects.Add('environment')
        } elseif ($Arguments[2] -ceq 'POST') { $src.rules.Add(($InputText | ConvertFrom-Json)) }
        else { throw 'Unexpected API write' }
        return
    }
    if ($Arguments[0] -cnotin 'secret','variable' -or $Arguments[1] -cne 'set') { throw 'Unexpected source fixture action' }
    if (($Arguments -join ' ').Contains('synthetic-pem-input')) { throw 'PEM appeared in command parameters' }
    if ($Arguments[2] -ceq 'SIGNING_APP_PRIVATE_KEY' -and ($InputText -cne 'synthetic-pem-input' -or $Arguments[-1] -cne 'signing')) { throw 'PEM input or destination incorrect' }
    $src.effects.Add($Arguments[2])
}
'@
    Add-Content -LiteralPath (Join-Path $sourceFixture 'SetupGitHub.ps1') -Value $overrides
    $src = @{effects=[Collections.Generic.List[string]]::new();rules=[Collections.Generic.List[object]]::new();broad=$false}
    $parameters = @{SourceRepository='source/next';CoordinatorRepository='owner/signer';ClientId='fixture-id';CertificatePath=$certPath;Reviewer='reviewer'}
    $sourceTool = Join-Path $sourceFixture 'Configure-Source.ps1'
    $pem = Join-Path $sourceFixture 'sample.pem'
    [IO.File]::WriteAllText($pem,'synthetic-pem-input')
    $key = @{SourceRepository='source/next';CoordinatorRepository='owner/signer';AppKeyPath=$pem;KeyOnly=$true}
    $null = & $sourceTool @key -VerifyOnly -ClientId 'fixture-id' 6>&1
    Assert ($src.effects.Count -eq 0) 'Checking an App on first setup must not require or alter an existing signing environment.'
    & $sourceTool @parameters 3>$null 6>$null
    Assert (($src.effects -join ',') -ceq 'environment,SIGNING_CERTIFICATE_BASE64,SIGNING_REPOSITORY,SIGNING_APP_CLIENT_ID') 'Unexpected source configuration writes'
    Assert ($src.rules.Count -eq 2) 'Missing source branch/tag restrictions'
    $null = & $sourceTool @key -VerifyOnly 6>&1
    Assert ($src.effects.Count -eq 4) 'Checking the selected dispatch PEM must not store a secret or change source settings.'
    $src.broad=$true
    Expect-Failure { & $sourceTool @key } 'also permits branch'
    $src.broad=$false
    Expect-Failure { & $sourceTool @key -ClientId 'another-id' } 'client ID'
    Assert ($src.effects.Count -eq 4) 'Rejected key setup changed state'
    $log = (& $sourceTool @key 6>&1) -join ' '
    Assert ($src.effects.Count -eq 5 -and $src.effects[-1] -ceq 'SIGNING_APP_PRIVATE_KEY' -and !$log.Contains('synthetic-pem-input')) 'PEM-only verification or write isolation failed'
    $sourceHelpers = [IO.Directory]::CreateDirectory((Join-Path $fixture.FullName 'template/source')).FullName
    $sourceHelper = Join-Path $sourceHelpers 'SigningEnvironment.ps1'
    Copy-Item -LiteralPath "$root/template/source/SigningEnvironment.ps1" -Destination $sourceHelper
    Add-Content -LiteralPath $sourceHelper -Value @'
function Get-PublishedSigningCertificate([string]$Repository) {
    if ($Repository -cne 'publisher/certificates') { throw 'Unexpected certificate repository.' }
    return @{CertificateBase64=[Convert]::ToBase64String([IO.File]::ReadAllBytes($certPath)); Sha256=(Get-FileHash $certPath).Hash; QueueId='a'*32}
}
'@
    $managed = $parameters.Clone()
    $managed.Remove('CertificatePath')
    $managed.CertificateRepository = 'publisher/certificates'
    & $sourceTool @managed 6>$null
    Assert (($src.effects.GetRange(5,3) -join ',') -ceq 'SIGNING_CERTIFICATE_REPOSITORY,SIGNING_REPOSITORY,SIGNING_APP_CLIENT_ID') 'Queue certificate setup rewrote the project certificate or GitHub App PEM.'
    $src.visibleQueue = $true
    $src.queueId = 'b'*32
    Expect-Failure { & $sourceTool @managed } 'does not match the selected private queue'
    Assert ($src.effects.Count -eq 8) 'A mismatched public queue changed the source settings.'
    $src.queueId = 'a'*32
    & $sourceTool @managed -VerifyOnly 6>$null
    Expect-Failure { & $sourceTool @parameters } 'takes its certificate from the queue'
    # Exercise remote-first administration with a stale/dirty checkout, including revoking the final project and granting again.
    $state.readOnly = $false
    [IO.File]::WriteAllText($markerPath,$stock)
    $policyPath = Join-Path $maker 'signing-projects.json'
    $policy = @(Get-SigningProjects $policyPath)
    $policy[0].custom = [ordered]@{issued='2025-01-02T03:04:05Z';nested=@{a=@{b=@{c=@{d=@('preserve this')}}}}}
    [IO.File]::WriteAllText($policyPath, (ConvertTo-Json -InputObject $policy -Depth 16))
    $null = Run-TestGit @('-C',$maker,'commit','-am','Set valid policy with custom metadata')
    $null = Run-TestGit @('-C',$maker,'push','origin','main')
    $adminCheckout = Join-Path $fixture.FullName 'project administrator'
    $null = Invoke-GitHub @('repo','clone','owner/signer',$adminCheckout)
    $state.readOnly = $true
    $admin = @{action='list-projects';coordinator='owner/signer';checkout=$adminCheckout;appVersion=$appVersion}
    $snapshot = Invoke-ProjectSetup $admin | ConvertFrom-Json
    Assert (!$snapshot.canRevoke -and $snapshot.projects.Count -eq 2 -and $snapshot.policySha -ceq (Run-TestGit @('-C',$maker,'rev-parse','HEAD:signing-projects.json'))) 'List must use remote main with read-only access.'
    $shown = $snapshot.projects[1]
    Assert ($shown.repository -ceq 'source/next' -and $shown.displayName -ceq 'next' -and $shown.workflow -ceq 'release.yml' -and
        $shown.environment -ceq 'signing' -and ($shown.batches.app -join ',') -ceq 'app.exe,uninstaller.exe' -and
        [string]$shown.batches.setup -ceq 'setup.exe' -and !$shown.sourceTokenSecret) 'Projects returned the wrong signing policy.'
    $admin.action='revoke-project'; $admin.project='source/next'; $admin.policySha=$snapshot.policySha
    Expect-Failure { Invoke-ProjectSetup $admin } 'write access'
    $admin.action='review-revocation'
    $review = Invoke-ProjectSetup $admin | ConvertFrom-Json
    Assert ($review.sourceCheck -ceq 'recent' -and $review.sourceRuns.Count -eq 1 -and $review.sourceRuns[0].url -ceq 'https://github.com/source/next/actions/runs/12' -and
        ($review.coordinatorRuns.id -join ',') -ceq '33,32' -and $review.unidentifiedCoordinatorRuns -eq 1 -and $review.coordinatorCheck -ceq 'recent') 'Wrong outstanding run review.'
    $otherAlias = @{repository='source/other';displayName=$shown.displayName}
    $ambiguous = Get-ProjectOutstandingRuns 'owner/signer' 'sign.yml' $shown (@($snapshot.projects) + $otherAlias)
    Assert ($ambiguous.unidentified -eq 2 -and ($ambiguous.runs.id -join ',') -ceq '33') 'A shared display name misattributed an active private run.'
    $state.unreadableRuns = $true
    $review = Invoke-ProjectSetup $admin | ConvertFrom-Json
    Assert ($review.sourceCheck -ceq 'unavailable' -and $review.sourceWorkflowUrl -ceq 'https://github.com/source/next/actions/workflows/release.yml') 'Failed lookup reported a clean source workflow.'
    $state.readOnly=$false; $admin.action='revoke-project'; $admin.policySha='0' * 40
    Expect-Failure { Invoke-ProjectSetup $admin } 'policy has changed'
    $admin.policySha=$snapshot.policySha; $admin.project='source/Next'
    Expect-Failure { Invoke-ProjectSetup $admin } 'absent'
    $admin.project='source/next'; $state.rejectWrite=$true
    Expect-Failure { Invoke-ProjectSetup $admin } 'policy changed'
    $state.rejectWrite=$false
    $removed = Invoke-ProjectSetup $admin | ConvertFrom-Json
    Assert ($removed.revoked -ceq $admin.project -and $removed.localSynced -and $removed.commitSha -ceq (Run-TestGit @('-C',$adminCheckout,'rev-parse','HEAD')) -and
        $removed.projects.Count -eq 1 -and $state.lastCommitMessage -ceq 'Revoke release signing for source/next') 'Conditional removal did not commit and sync only the selected project.'
    $unchanged = @(Get-SigningProjects (Join-Path $adminCheckout 'signing-projects.json'))[0]
    Assert ($unchanged.custom.issued -ceq '2025-01-02T03:04:05Z' -and $unchanged.custom.nested.a.b.c.d[0] -ceq 'preserve this') 'Revocation damaged independent private metadata.'
    Expect-Failure { Invoke-ProjectSetup $admin } 'policy has changed'
    $admin.project='source/demo'; $admin.policySha=$removed.policySha
    $dirty = Join-Path $adminCheckout 'operator-edit'
    [IO.File]::WriteAllText($dirty,'operator edit')
    $empty = Invoke-ProjectSetup $admin | ConvertFrom-Json
    Assert (!$empty.localSynced -and $empty.message -match 'update the checkout' -and $empty.projects.Count -eq 0 -and
        $empty.projects -is [array] -and (Test-Path -LiteralPath $dirty) -and (Run-TestGit @('-C',$adminCheckout,'rev-parse','HEAD')) -ceq $removed.commitSha) 'Failed local sync hid the remote outcome or changed a dirty checkout.'
    $admin.action='list-projects'
    $listed = Invoke-ProjectSetup $admin | ConvertFrom-Json
    Assert ($listed.projects.Count -eq 0 -and $listed.policySha -ceq $empty.policySha -and $listed.canRevoke) 'Empty coordinator must be readable from stale hosts.'
    [IO.File]::Delete($dirty)
    $grant = $form.Clone(); $grant.action='allowlist'; $grant.checkout=$adminCheckout; $grant.project='source/next'; $grant.installerFile='setup.exe'
    Invoke-ProjectSetup $grant
    $restored = Invoke-ProjectSetup $admin | ConvertFrom-Json
    Assert ($restored.projects.Count -eq 1 -and $restored.projects[0].repository -ceq 'source/next') 'Failed to grant access after revoking the last project.'
    Write-Host 'Coordinator setup, worker maintenance, source onboarding, project review, conditional revocation, and empty policy tests passed.'
} finally {
    foreach ($name in $oldAuthor.Keys) { [Environment]::SetEnvironmentVariable($name,$oldAuthor[$name]) }
    if ($fixture.Parent.FullName -ne [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetTempPath()) -or !$fixture.Name.StartsWith('signbouncer-admin-test-')) { throw 'Unexpected fixture directory.' }
    Remove-Item -LiteralPath $fixture.FullName -Recurse -Force
}
