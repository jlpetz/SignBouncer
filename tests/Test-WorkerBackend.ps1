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
    # Exercise the wire protocol through a child PowerShell. Fake Git and GH transport functions never make a network request.
    # The dedicated checkout holds synthetic queue/runner functions; the actual review guards above run against the real library.
    @'
param([string]$Adapter,[string]$Checkout,[string]$Action,[int]$SelectedAttempt)
function git {
    $global:LASTEXITCODE = 0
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
        'repos/fixture-owner/signer' { '{"full_name":"fixture-owner/signer","private":true,"default_branch":"main"}' }
        'repos/fixture-owner/signer/compare/*' { @{ status='identical'; merge_base_commit=@{sha='1'*40} } | ConvertTo-Json -Compress }
        'repos/other-owner/app/releases*' { '[{"draft":false,"tag_name":"v1.0.0","published_at":"2025-01-01T00:00:00Z"}]' }
        default { throw "Unexpected GitHub operation: $($args[-1])" }
    }
}
& $Adapter -Mode $Action -WorkerName Custom-Worker -WorkerCheckout $Checkout -Repository other-owner/app -RunId 777 -Attempt $SelectedAttempt
if (!$?) { exit 1 }
'@ | Set-Content -LiteralPath (Join-Path $temp.FullName 'mock.ps1')
    @'
function Get-SigningWaiting($Projects) {
    [pscustomobject]@{ Project=$Projects[0]; Repository='other-owner/app'; RunId=777; Attempt=2; Number=12; Ref='main'; Sha='a'*40
        CreatedAt=[DateTimeOffset]'2026-01-01T19:00:00Z'; WaitingSince=[DateTimeOffset]'2026-01-01T19:10:00Z'
        Url='https://github.com/other-owner/app/actions/runs/777'; Batch='app' }
}
'@ | Set-Content -LiteralPath (Join-Path $checkout 'SigningQueue.ps1')
    @'
param($Mode,$WorkerName,$EventSink,$SelectedRepository,$SelectedRun,$SelectedAttempt,$Decision)
if ($Mode -eq 'Register') { Write-Host 'Registration checked'; return }
if ($SelectedAttempt -ne 2) { throw 'Attempt changed. Refresh Waiting.' }
& $EventSink "Selected $SelectedRepository $SelectedRun $SelectedAttempt $Decision" '2026-01-01T19:11:00Z'
'@ | Set-Content -LiteralPath (Join-Path $checkout 'SigningWorker.ps1')
    function Invoke-AdapterFixture([string]$Action, [int]$Attempt = 2, [int]$ExitCode = 0) {
        $output = & pwsh -NoLogo -NoProfile -NonInteractive -File (Join-Path $temp.FullName 'mock.ps1') (Join-Path $root 'tools/GuiWorker.ps1') $checkout $Action $Attempt
        if ($LASTEXITCODE -ne $ExitCode) { throw "Unexpected exit code in $Action fixture $LASTEXITCODE. $output" }
        foreach ($line in $output) { $line | ConvertFrom-Json -DateKind String }
    }
    $status = Invoke-AdapterFixture Status
    Assert-Result ($status.type -ceq 'status' -and $status.connected -and $status.worker -ceq 'Custom-Worker') 'Invalid Status protocol.'
    $item = Invoke-AdapterFixture Queue
    Assert-Result ($item.type -ceq 'item' -and $item.runId -eq 777 -and $item.attempt -eq 2 -and $item.files.Count -eq 3 -and
        $item.waitingSince -cne $item.submittedAt -and $item.changesUrl -match '/compare/v1.0.0\.\.\.') 'Invalid Waiting row.'
    foreach ($action in 'Sign','Reject') {
        $trace = @(Invoke-AdapterFixture $action | Where-Object githubAt)
        Assert-Result ($trace.Count -eq 1 -and $trace[0].type -ceq 'trace' -and $trace[0].message -match 'other-owner/app 777 2') "Missing $action selection event."
    }
    $stale = @(Invoke-AdapterFixture Sign 1 1)
    Assert-Result ($stale[-1].message -match 'Attempt changed') 'Stale selection failed silently.'
    $setup = @(Invoke-AdapterFixture Setup)
    Assert-Result (($setup.message -contains 'Registration checked') -and ($setup[-1].message -match 'complete')) 'Setup trace lost preflight output.'
    Write-Host 'Private signer scaffold, selection checks and five GUI backend modes passed.'
} finally {
    if ($temp.Parent.FullName -eq [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetTempPath()) -and
        $temp.Name.StartsWith('worker-contract-')) { Remove-Item -LiteralPath $temp.FullName -Recurse -Force }
}
