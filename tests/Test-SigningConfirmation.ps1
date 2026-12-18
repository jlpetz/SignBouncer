#requires -Version 7.6
# Synthetic source runs and an in-memory certificate record. A successful confirmation launches a child that writes only a test marker.
param([string]$SignerRoot = "$PSScriptRoot/../template/signer")
$ErrorActionPreference = 'Stop'
$fixture = [IO.Directory]::CreateTempSubdirectory('signing-confirmation-')
$selection = 'SIGNING_SELECTED_'
$originalEnvironment = @{}
function Set-FixtureEnvironment([string]$Name, [string]$Value) {
    if (!$originalEnvironment.ContainsKey($Name)) { $originalEnvironment[$Name] = [Environment]::GetEnvironmentVariable($Name) }
    [Environment]::SetEnvironmentVariable($Name, $Value)
}
function Assert-Result([bool]$Condition, [string]$Failure) {
    if (!$Condition) { throw $Failure }
}
try {
    $project = @{ repository = 'example-owner/example-project'; displayName = 'Example Project'; environment = 'signing'; workflow = 'release.yml'
        batches = @{ app = @('example-app.exe', 'uninstaller.exe'); setup = @('example-setup.exe') } }
    foreach ($name in 'Source-Request.ps1','SigningProjects.ps1') {
        Copy-Item -LiteralPath (Join-Path $SignerRoot $name) -Destination $fixture.FullName
    }
    ConvertTo-Json -InputObject @($project) -Depth 6 | Set-Content -LiteralPath (Join-Path $fixture.FullName 'signing-projects.json')
    Set-FixtureEnvironment SOURCE_REPOSITORY $project.repository
    Set-FixtureEnvironment GITHUB_REPOSITORY 'example-owner/private-signer'
    Set-FixtureEnvironment COORDINATOR_POLICY_TOKEN 'fixture-policy-reader'
    Set-FixtureEnvironment ("${selection}REPOSITORY") $project.repository
    Set-FixtureEnvironment SOURCE_SHA ('a' * 40)
    Set-FixtureEnvironment SIGNING_FORMAT 'digest-v1'
    . (Join-Path $fixture.FullName 'Source-Request.ps1')
    $coordinatorPolicyToken = Read-CoordinatorPolicyToken
    Assert-Result (!$env:COORDINATOR_POLICY_TOKEN) 'The private job credential remained in the native process environment.'
    . (Join-Path $SignerRoot 'SigningTools.ps1')
    . (Join-Path $SignerRoot 'SigningConfirmation.ps1')

    # Exercise selection, liveness, expiry and renewal checks with a fixture clock, API replies and desktop dialog.
    function Get-SourceData([string]$Resource) {
        if ($Resource -ceq "actions/runs/$env:SOURCE_RUN") { $events.Add('run'); return $runData }
        if ($Resource -ceq "compare/${env:SOURCE_SHA}...main?per_page=1") {
            return @{ status = 'identical'; merge_base_commit = @{ sha = $env:SOURCE_SHA } }
        }
        if ($Resource -ceq "git/ref/tags/$($runData.head_branch)") {
            return @{ ref = "refs/tags/$($runData.head_branch)"; object = @{ type = 'commit'; sha = $env:SOURCE_SHA } }
        }
        throw "Unexpected fixture API request $Resource."
    }
    function Invoke-RestMethod($Uri, $Headers, $Authentication, $Token, $MaximumRedirection, $ConnectionTimeoutSeconds, $OperationTimeoutSeconds, $ErrorAction) {
        if ($Uri -ceq 'https://api.github.com/repos/example-owner/private-signer/contents/signing-policy.json?ref=refs%2Fheads%2Fmain') {
            $events.Add('certificate-policy')
            $pin = if ($Scenario -eq 'certificate-replaced') { 'B' * 64 } else { 'F' * 64 }
            $bytes = [Text.Encoding]::UTF8.GetBytes((@{certificateSha256=$pin} | ConvertTo-Json -Compress))
            return @{type='file';path='signing-policy.json';encoding='base64';sha='a'*40;size=$bytes.Length;content=[Convert]::ToBase64String($bytes)}
        }
        $events.Add('policy')
        Assert-Result ($Uri -ceq 'https://api.github.com/repos/example-owner/private-signer/contents/signing-projects.json?ref=refs%2Fheads%2Fmain' -and
            $Authentication -ceq 'Bearer' -and (ConvertFrom-SecureString $Token -AsPlainText) -ceq 'fixture-policy-reader' -and
            $MaximumRedirection -eq 0) 'Wrong endpoint or authorization for the private policy.'
        if ($Scenario -eq 'policy-unavailable') { throw 'Simulated unavailable private repository.' }
        $current = $project | ConvertTo-Json -Depth 6 | ConvertFrom-Json -AsHashtable
        $other = $current.Clone()
        $other.repository = 'other-owner/unrelated'
        $other.displayName = 'Unrelated project'
        $projects = @($other, $current)
        switch ($Scenario) {
            'policy-revoked' { $projects = @($other) }
            'policy-empty' { $projects = @() }
            'policy-files' { $current.batches.app = @('different.exe') }
            'policy-workflow' { $current.workflow = 'another.yml' }
            'policy-environment' { $current.environment = 'another-environment' }
            'policy-reader' { $current.sourceTokenSecret = 'SIGNING_SOURCE_READ_TOKEN_OTHER' }
        }
        $content = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $projects -Depth 6))
        if ($Scenario -eq 'policy-bom') { $content = [Text.UTF8Encoding]::new($true).GetPreamble() + $content }
        return @{ type='file'; path='signing-projects.json'; encoding='base64'; sha='a'*40; size=$content.Length; content=[Convert]::ToBase64String($content) }
    }
    function Show-RenewalDialog { throw 'Unexpected renewal acknowledgement.' }
    function Show-SigningReadyDialog([string]$Message, [int]$Seconds) {
        $events.Add('ready')
        $offset = if ($Batch -ceq 'setup') { 32 } else { 0 }
        Assert-Result ($localChannel.View.ReadInt64($offset) -gt 0 -and $localChannel.View.ReadInt64($offset + 16) -eq 0) 'The local readiness event must precede SignTool.'
        Assert-Result ($Seconds -ge 1 -and $Seconds -le 120) 'The dialog timeout exceeded the signing window.'
        Assert-Result (![IO.File]::Exists($marker)) 'The child launched before the file confirmation.'
        foreach ($detail in @($project.repository, "#$($runData.run_number)", "ID $env:SOURCE_RUN", $runData.head_branch, "attempt $env:SOURCE_ATTEMPT",
                $env:SOURCE_SHA.Substring(0, 7), 'PIN')) {
            Assert-Result ($Message.Contains($detail)) "The ready dialog omitted '$detail'."
        }
        foreach ($stage in $project.batches.Keys) {
            foreach ($name in $project.batches[$stage]) {
                Assert-Result ($Message.Contains($name) -eq ($stage -ceq $Batch)) "The dialog showed the wrong files for $Batch ($name)."
            }
        }
        Assert-Result (!$Message.Contains('.dig')) 'The dialog displayed a digest filename.'
        switch ($Scenario) {
            'decline' { return $false }
            'broken-dialog' { throw 'Desktop dialog unavailable.' }
            'cancelled' { $runData.status = 'completed' }
            'new-attempt' { $runData.run_attempt++ }
            'different-run-number' { $runData.run_number++ }
            'certificate-expired' { $certificate.NotAfter = [DateTime]::UtcNow.AddSeconds(-1) }
            'request-expired' { $clock.Elapsed += 121 }
        }
        return $true
    }
    $policy = @{ Sha256 = 'F' * 64; AfterMonths = 12; BeforeExpiryDays = 75 }
    $events = [Collections.Generic.List[string]]::new()
    $realRequestTime = ${function:Assert-RequestTime}
    function Assert-RequestTime([long]$Deadline) { & $realRequestTime ($Deadline - $clock.Elapsed) }
    function Test-Confirmation([string]$Batch, [int]$Run, [int]$Attempt, [string]$Scenario = 'accept', [string]$Failure) {
        Set-FixtureEnvironment SOURCE_RUN $Run
        Set-FixtureEnvironment SOURCE_ATTEMPT $Attempt
        Set-FixtureEnvironment ("${selection}RUN") $Run
        Set-FixtureEnvironment ("${selection}ATTEMPT") $Attempt
        $runData = @{ id = $Run; run_number = $Run - 100; run_attempt = $Attempt; head_sha = $env:SOURCE_SHA; status = 'in_progress'
            head_branch = 'main'; event = 'workflow_dispatch'; path = ".github/workflows/$($project.workflow)"
            repository = @{ full_name = $project.repository }; head_repository = @{ full_name = $project.repository } }
        if ($Run -eq 142) { $runData.event = 'push'; $runData.head_branch = 'v2.0.0' }
        Set-FixtureEnvironment SOURCE_RUN_NUMBER $runData.run_number
        Set-FixtureEnvironment SOURCE_REF $runData.head_branch
        $clock = @{ Elapsed = 0 }
        $deadline = [DateTimeOffset]::UtcNow.AddSeconds(120).ToUnixTimeSeconds()
        Set-FixtureEnvironment REQUEST_DEADLINE $deadline
        $certificate = @{ NotBefore = [DateTime]::UtcNow.AddDays(-1); NotAfter = [DateTime]::UtcNow.AddDays(200)
            Subject = 'CN=Fixture'; Thumbprint = 'A' * 40 }
        $marker = Join-Path $fixture.FullName ([guid]::NewGuid().ToString('N'))
        $start = [Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
        $start.UseShellExecute = $false
        $start.Environment['SIGNING_TEST_MARKER'] = $marker
        foreach ($arg in '-NoLogo','-NoProfile','-NonInteractive','-Command','if ($env:COORDINATOR_POLICY_TOKEN) { exit 9 }; [IO.File]::WriteAllText($env:SIGNING_TEST_MARKER, "started")') {
            $start.ArgumentList.Add($arg)
        }
        $events.Clear()
        $options = @{ StartInfo = $start; Certificate = $certificate; Policy = $policy; Deadline = $deadline; Receipts = $fixture.FullName; Batch = $Batch }
        $caught = $null
        $process = $null
        $localChannel = New-SigningProgressChannel
        try {
            Set-FixtureEnvironment SIGNBOUNCER_PROGRESS_CHANNEL $localChannel.Name
            try { $process = Start-ConfirmedSigningProcess @options 6>$null }
            catch { $caught = $_.Exception.Message }
            $offset = if ($Batch -ceq 'setup') { 32 } else { 0 }
            Assert-Result (($localChannel.View.ReadInt64($offset + 16) -ne 0) -eq [bool]$process) 'Signing was reported before the child process actually started.'
            if ($Scenario -in 'decline','broken-dialog') {
                Assert-Result ($localChannel.View.ReadInt64($offset + 24) -gt 0 -and !$localChannel.View.ReadInt64($offset + 8)) 'Cancelled dialog remained ready or emitted consent.'
            }
        } finally { $localChannel.View.Dispose(); $localChannel.Map.Dispose() }
        if ($process) {
            try {
                Assert-Result ($process.WaitForExit(15000)) 'The marker child did not exit.'
                Assert-Result ($process.ExitCode -eq 0) 'The marker child failed.'
            } finally {
                if (!$process.HasExited) { $process.Kill($true); $process.WaitForExit() }
                $process.Dispose()
            }
        }
        if ($Failure) {
            Assert-Result ($caught -match $Failure) "Expected '$Failure' for $Scenario, got '$caught'."
            Assert-Result (!$process -and ![IO.File]::Exists($marker)) "The child launched despite $Scenario."
            Assert-Result ($events.Contains('ready')) "The $Scenario fixture never reached the dialog."
        } else {
            Assert-Result (!$caught) "Consent failed for $Batch on run $Run attempt $Attempt ($caught)."
            Assert-Result (($events -join ',') -ceq 'ready,run,policy,certificate-policy') 'Expected public identity, project policy and current certificate checks after local consent.'
            Assert-Result ($process -and [IO.File]::ReadAllText($marker) -ceq 'started') 'No real child launched after consent.'
        }
    }
    Test-Confirmation app 141 1
    Test-Confirmation setup 141 1
    Test-Confirmation app 142 1
    Test-Confirmation app 142 2
    Test-Confirmation app 141 1 decline 'cancelled|declined'
    Test-Confirmation app 141 1 broken-dialog 'Desktop dialog unavailable'
    Test-Confirmation app 141 1 cancelled 'no longer active'
    Test-Confirmation app 141 1 new-attempt 'no longer active'
    Test-Confirmation app 141 1 different-run-number 'identity changed'
    Test-Confirmation app 141 1 request-expired 'expired'
    Test-Confirmation app 141 1 certificate-expired 'expired'
    Test-Confirmation app 141 1 certificate-replaced 'Prepare fresh signing inputs'
    Test-Confirmation app 141 1 policy-revoked 'no longer authorized'
    Test-Confirmation app 141 1 policy-empty 'no longer authorized'
    Test-Confirmation app 141 1 policy-unavailable 'Could not verify'
    Test-Confirmation app 141 1 policy-bom
    foreach ($scenario in 'policy-files','policy-workflow','policy-environment','policy-reader') {
        Test-Confirmation app 141 1 $scenario 'project authorization changed'
    }
    Write-Host 'Attended signing confirmation, launch ordering and invalidation checks passed.'
} finally {
    foreach ($pair in $originalEnvironment.GetEnumerator()) { [Environment]::SetEnvironmentVariable($pair.Key, $pair.Value) }
    $tempRoot = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetTempPath())
    if ($fixture.Parent.FullName -ne $tempRoot -or !$fixture.Name.StartsWith('signing-confirmation-')) { throw 'Unexpected test directory.' }
    Remove-Item -LiteralPath $fixture.FullName -Recurse -Force
}
