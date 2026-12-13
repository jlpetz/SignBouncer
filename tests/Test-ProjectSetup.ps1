#Requires -Version 7.6
# Offline setup contract. Git works against a temporary bare repository. GitHub responses and App key verification are fixtures.
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path "$PSScriptRoot/..").Path
. "$root/tools/ProjectSetup.ps1"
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
function Invoke-SetupGit([string]$Directory, [string[]]$Arguments) {
    $copy = $Arguments.Clone()
    switch ($copy[0]) {
        'push' {
            if ($state.failPush) { throw 'Fixture push interrupted' }
            if ($copy[1] -eq '-u') { $copy = @('push',$bare,$copy[-1]) } else { throw 'Unexpected push' }
        }
        'fetch' { $copy[1] = $bare }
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
                $null = Run-TestGit @('clone',$bare,$Arguments[-1])
                $null = Run-TestGit @('-C',$Arguments[-1],'remote','set-url','origin','https://github.com/owner/signer.git')
                return
            }
        }
        api {
            Assert (($Arguments -join ' ') -ceq 'api --method PUT repos/owner/signer/contents/signing-projects.json --input -') 'Unexpected API write'
            $payload = $InputText | ConvertFrom-Json
            Assert ($payload.sha -ceq (Run-TestGit @("--git-dir=$bare",'rev-parse','main:signing-projects.json'))) 'Missing expected prior policy blob'
            Assert ($payload.branch -ceq 'main') 'Wrong write branch'
            if ($state.rejectWrite) { throw 'Fixture: policy changed; retry after review' }
            $tempClone = Join-Path $fixture.FullName ("policy-" + [guid]::NewGuid())
            $null = Run-TestGit @('clone',$bare,$tempClone)
            [IO.File]::WriteAllBytes((Join-Path $tempClone 'signing-projects.json'),[Convert]::FromBase64String($payload.content))
            $null = Run-TestGit @('-C',$tempClone,'commit','-am','Fixture policy update')
            $null = Run-TestGit @('-C',$tempClone,'push','origin','main')
            $state.saves++
            return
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
            if ($state.repo) { return @{ full_name='owner/signer';private=$state.private;default_branch='main';permissions=@{admin=$true;push=$true} } }
            if ($AllowMissing) { return }
            throw 'Fixture coordinator missing'
        }
        '\Arepos/source/(demo|next|other)\z' { return @{full_name=$Path.Substring(6);private=$false;default_branch='main';permissions=@{admin=$true;push=$true}} }
        '\Arepos/owner/signer/branches\?per_page=1\z' {
            if (Run-TestGit @("--git-dir=$bare",'for-each-ref','--format=%(refname)','refs/heads/')) { return @{name='main'} }
            return
        }
        '\Arepos/owner/signer/contents/signing-projects.json\?ref=main\z' {
            $policy = Run-TestGit @("--git-dir=$bare",'show','main:signing-projects.json')
            return @{type='file';encoding='base64';size=$policy.Length;sha=(Run-TestGit @("--git-dir=$bare",'rev-parse','main:signing-projects.json'))
                content=[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($policy))}
        }
        '\Arepos/owner/signer/actions/secrets/SIGNING_SOURCE_READ_TOKEN_EXAMPLE\z' { if ($state.reader) { return @{name='SIGNING_SOURCE_READ_TOKEN_EXAMPLE'} } }
        '\Arepos/source/next/actions/workflows/release\.yml\z' { return @{state='active'} }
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
    $form = @{action='coordinator';project='source/demo';coordinator='owner/signer';checkout=$target;certificatePath=$certPath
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
        '\Arepos/owner/signer\z' { return } # Different source administrator has no read access to the coordinator.
        '\Auser\z' { return @{login='reviewer'} }
        '\Ausers/reviewer\z' { return @{id=7} }
        '/environments/signing\z' { if ($src.effects.Contains('environment')) { return @{deployment_branch_policy=@{custom_branch_policies=$true};protection_rules=@(@{type='required_reviewers';prevent_self_review=$true;reviewers=@(@{type='User';reviewer=@{id=7}})})} }; return }
        'branch-policies\?per_page=100&page=1\z' {
            if ($src.broad) { return @{branch_policies=@(1..100 | ForEach-Object { @{name='main';type='branch'} })} }
            return @{branch_policies=@($src.rules)}
        }
        'branch-policies\?per_page=100&page=2\z' { return @{branch_policies=@(@{name='*';type='branch'})} }
        'variables/SIGNING_APP_CLIENT_ID\z' { if ($src.effects.Contains('SIGNING_APP_CLIENT_ID')) { return @{value='fixture-id'} }; return }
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
    & $sourceTool @parameters 3>$null 6>$null
    Assert (($src.effects -join ',') -ceq 'environment,SIGNING_CERTIFICATE_BASE64,SIGNING_REPOSITORY,SIGNING_APP_CLIENT_ID') 'Unexpected source configuration writes'
    Assert ($src.rules.Count -eq 2) 'Missing source branch/tag restrictions'
    $pem = Join-Path $sourceFixture 'sample.pem'
    [IO.File]::WriteAllText($pem,'synthetic-pem-input')
    $key = @{SourceRepository='source/next';CoordinatorRepository='owner/signer';AppKeyPath=$pem;KeyOnly=$true}
    $src.broad=$true
    Expect-Failure { & $sourceTool @key } 'also permits branch'
    $src.broad=$false
    Expect-Failure { & $sourceTool @key -ClientId 'another-id' } 'client ID'
    Assert ($src.effects.Count -eq 4) 'Rejected key setup changed state'
    $log = (& $sourceTool @key 6>&1) -join ' '
    Assert ($src.effects.Count -eq 5 -and $src.effects[-1] -ceq 'SIGNING_APP_PRIVATE_KEY' -and !$log.Contains('synthetic-pem-input')) 'PEM-only verification or write isolation failed'
    Write-Host 'Offline coordinator creation, interrupted bootstrap, exact root verification, policy update, source onboarding, PEM-only repair and reader tests passed.'
} finally {
    foreach ($name in $oldAuthor.Keys) { [Environment]::SetEnvironmentVariable($name,$oldAuthor[$name]) }
    if ($fixture.Parent.FullName -ne [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetTempPath()) -or !$fixture.Name.StartsWith('signbouncer-admin-test-')) { throw 'Unexpected fixture directory.' }
    Remove-Item -LiteralPath $fixture.FullName -Recurse -Force
}
