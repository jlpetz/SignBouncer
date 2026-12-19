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
    foreach ($name in 'Source-Request.ps1','LiveSourceRun.ps1','SigningProjects.ps1') {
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

    & {
        $admissionFile = Join-Path $fixture.FullName 'SigningAdmission.ps1'
        'function Assert-HardwareRoundAdmission([switch]$Wait,[switch]$CheckStop) { if ($CheckStop) { $events.Add("check-stop") } }' | Set-Content -LiteralPath $admissionFile
        'function Request-ControllerSourceCheck { $events.Add("controller"); $reply }' | Add-Content -LiteralPath $admissionFile
        Set-FixtureEnvironment SIGNBOUNCER_REVIEW_SESSION ('f' * 32)
        Set-FixtureEnvironment SIGNBOUNCER_SOURCE_CHECK '1'
        Set-FixtureEnvironment SOURCE_RUN '141'
        Set-FixtureEnvironment SOURCE_ATTEMPT '2'
        Set-FixtureEnvironment SOURCE_REF 'main'
        Set-FixtureEnvironment SOURCE_RUN_NUMBER '41'
        Set-FixtureEnvironment REQUEST_DEADLINE ([DateTimeOffset]::UtcNow.AddMinutes(3).ToUnixTimeSeconds())
        $events = [Collections.Generic.List[string]]::new()
        function Get-SourceData([string]$Resource, [switch]$Anonymous) {
            Assert-Result $Anonymous.IsPresent 'Fallback attempted to use a credential.'
            $events.Add('anonymous')
            if ($Resource -ceq 'actions/runs/141') {
                $repo = @{full_name=$project.repository; private=$false}
                return @{id=141; run_attempt=2; run_number=41; head_sha=$env:SOURCE_SHA; head_branch='main'; event='workflow_dispatch'
                    status='in_progress'; path='.github/workflows/release.yml'; repository=$repo; head_repository=$repo}
            }
            Assert-Result ($Resource -ceq "compare/$($env:SOURCE_SHA)...main?per_page=1") 'Unexpected fallback request.'
            @{status='identical'; merge_base_commit=@{sha=$env:SOURCE_SHA}}
        }
        $reply='verified'
        Confirm-LiveRequest
        Assert-Result (($events -join ',') -ceq 'controller') 'A verified controller reply read the anonymous API.'
        $events.Clear()
        $reply='anonymous'
        $notice = @(Confirm-LiveRequest 3>&1)
        Assert-Result (($events -join ',') -ceq 'controller,anonymous,anonymous,check-stop' -and $notice -like '*anonymously*') 'Login fallback bypassed fresh evidence, cancellation or its warning.'
        foreach ($reply in 'denied','unknown',$null) {
            $events.Clear()
            $failure=$null
            try { Confirm-LiveRequest } catch { $failure=$_.Exception.Message }
            Assert-Result ($failure -and ($events -join ',') -ceq 'controller') 'An invalid controller response permitted anonymous fallback.'
        }
        'function Assert-HardwareRoundAdmission { }' | Set-Content -LiteralPath $admissionFile
        $events.Clear()
        $failure=$null
        try { Confirm-LiveRequest } catch { $failure=$_.Exception.Message }
        Assert-Result ($failure -and !$events.Count) 'Missing advertised controller helper permitted fallback.'
        Set-FixtureEnvironment SIGNBOUNCER_REVIEW_SESSION ''
        Set-FixtureEnvironment SIGNBOUNCER_SOURCE_CHECK ''
    }

    # Use an isolated kernel job and harmless process. Even when reporting breaks after launch,
    # the caller retains its handle and another worker cannot claim the key while that process lives.
    & {
        $testName = 'SignBouncer-NativeTest-' + [Guid]::NewGuid().ToString('N')
        $job = Open-NativeSigningJob $testName
        $process = $null
        try {
            $start = [Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
            $start.UseShellExecute = $false
            $start.RedirectStandardError = $start.RedirectStandardOutput = $true
            foreach ($arg in '-NoProfile','-NonInteractive','-Command','Start-Sleep -Seconds 60') { $start.ArgumentList.Add($arg) }
            $process = [Diagnostics.Process]::Start($start)
            [SignBouncerNativeJob]::Attach($job,$process)
            function Set-LocalSigningProgress { throw 'Fixture IPC disconnect.' }
            $failure = $null
            $limit = [DateTimeOffset]::UtcNow.AddSeconds(10)
            try { Wait-ConfirmedSigningProcess $process app $limit.ToUnixTimeSeconds() $limit.UtcDateTime }
            catch { $failure = $_.Exception.Message }
            Assert-Result ($failure -like '*IPC disconnect*' -and !$process.HasExited) 'The waiting caller lost the process after IPC failure.'
            $failure = $null
            try { $other = Open-NativeSigningJob $testName; $other.Dispose() }
            catch { $failure = $_.Exception.Message }
            Assert-Result ($failure -like '*still releasing*') 'Another hardware round acquired a live native job.'
            $job.Dispose()
            Assert-Result ($process.WaitForExit(3000)) 'Closing the native job failed to stop its process.'
            $next = Open-NativeSigningJob $testName
            $next.Dispose()
        } finally {
            $job.Dispose()
            if ($process) { $process.Dispose() }
        }
    }

    # Simulate Windows acknowledging termination while a driver is still unwinding pending I/O.
    foreach ($attached in $true,$false) {
        $native = [pscustomobject]@{ HasExited=$false; Waits=0; Kills=0 }
        $native | Add-Member ScriptMethod Kill { $this.Kills++ }
        $native | Add-Member ScriptMethod WaitForExit {
            param($milliseconds)
            if ($milliseconds -ne 1000) { throw 'Unbounded termination wait.' }
            $this.Waits++; return $this.Waits -ge 3
        }
        $channel = New-SigningProgressChannel
        try {
            Set-FixtureEnvironment SIGNBOUNCER_PROGRESS_CHANNEL $channel.Name
            Stop-SigningProcess $native app $attached 3>$null
            Assert-Result ($native.Kills -eq 1 -and $channel.View.ReadUInt32(64) -eq 7) 'Missing pending kernel-cleanup diagnostic.'
            Assert-Result ($native.Waits -eq $(if ($attached) { 1 } else { 3 })) 'An unguarded child outlived the token mutex, or a guarded child blocked the GUI.'
        } finally { $channel.View.Dispose(); $channel.Map.Dispose() }
    }

    # Exercise the production child-process boundary without consulting this PC's card or certificate store.
    foreach ($name in 'SigningProgress.ps1','SigningConfirmation.ps1') {
        Copy-Item -LiteralPath (Join-Path $SignerRoot $name) -Destination $fixture.FullName
    }
    & {
        . (Join-Path $fixture.FullName 'SigningConfirmation.ps1')
        $probePath = Join-Path $fixture.FullName 'Test-SigningCard.ps1'
        $probe = 'param($sha); if ($sha -cne ("F" * 64)) { exit 99 }; '
        foreach ($case in @(@(0,''), @(10,'No signing key'), @(11,'expected queue certificate'), @(12,'could not read'),
                @(-2146893815,'NTE_BAD_FLAGS, 0x80090009'), @(-2146435043,'0x8010001D'))) {
            [IO.File]::WriteAllText($probePath, $probe + "exit $($case[0])")
            $failure = $null
            try { Assert-LocalSigningCard ('F' * 64) app ([DateTimeOffset]::UtcNow.AddMinutes(1).ToUnixTimeSeconds()) }
            catch { $failure = $_.Exception.Message }
            Assert-Result ($(if ($case[0]) { $failure -like "*$($case[1])*" } else { !$failure })) "Wrong reader diagnostic for exit $($case[0]): $failure"
        }
        $pidPath = Join-Path $fixture.FullName 'reader-pid.txt'
        [IO.File]::WriteAllText($probePath, $probe + '[IO.File]::WriteAllText("$PSScriptRoot/reader-pid.txt", [string]$PID); Start-Sleep -Seconds 60')
        $failure = $null
        try { Assert-LocalSigningCard ('F' * 64) app ([DateTimeOffset]::UtcNow.AddSeconds(4).ToUnixTimeSeconds()) }
        catch { $failure = $_.Exception.Message }
        Assert-Result ($failure -like '*reader check timed out*' -and (Test-Path -LiteralPath $pidPath)) "A blocked reader did not produce a recovery diagnostic: $failure"
        $readerPid = [int][IO.File]::ReadAllText($pidPath)
        Assert-Result (!(Get-Process -Id $readerPid -ErrorAction SilentlyContinue)) 'A timed-out reader helper remained alive.'
    }

    # Exercise selection, liveness, expiry and renewal checks with a fixture clock, API replies and desktop dialog.
    function Get-SourceData([string]$Resource, [switch]$Anonymous) {
        Assert-Result $Anonymous.IsPresent 'Standalone signing used a credential for a public fallback.'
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
    function Assert-LocalSigningCard([string]$Fingerprint, [string]$Batch, [long]$Deadline) {
        Assert-Result ($Fingerprint -ceq ('F' * 64)) 'The public reader used another queue fingerprint.'
        $events.Add('public-reader')
        if ($Scenario -eq 'unavailable-reader' -or ($Scenario -eq 'removed-after-confirmation' -and $events.Contains('ready'))) {
            throw 'The signing key is unavailable.'
        }
    }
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
            repository = @{ full_name = $project.repository; private = $false }; head_repository = @{ full_name = $project.repository; private = $false } }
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
            Assert-Result (!$localChannel.View.ReadInt64($offset + 16)) 'Signing was reported before the calling worker acquired the native process handle.'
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
            Assert-Result ($events.Contains('ready') -eq ($Scenario -ne 'unavailable-reader')) "Unexpected file-dialog state for $Scenario."
        } else {
            Assert-Result (!$caught) "Consent failed for $Batch on run $Run attempt $Attempt ($caught)."
            Assert-Result (($events -join ',') -ceq 'public-reader,ready,run,policy,certificate-policy,public-reader') 'Expected a present card before consent and card/queue checks after consent.'
            Assert-Result ($process -and [IO.File]::ReadAllText($marker) -ceq 'started') 'No real child launched after consent.'
        }
    }
    Test-Confirmation app 141 1
    Test-Confirmation setup 141 1
    Test-Confirmation app 142 1
    Test-Confirmation app 142 2
    Test-Confirmation app 141 1 decline 'cancelled|declined'
    Test-Confirmation app 141 1 unavailable-reader 'key is unavailable'
    Test-Confirmation app 141 1 removed-after-confirmation 'key is unavailable'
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
