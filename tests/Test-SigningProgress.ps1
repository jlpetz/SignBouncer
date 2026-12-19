#requires -Version 7.6
# Test the production state transitions using synthetic source runs and the real, per-selection Windows IPC.
param([string]$SignerRoot = "$PSScriptRoot/../template/signer")
$ErrorActionPreference = 'Stop'
. (Join-Path $SignerRoot 'WaitingConsole.ps1')
. (Join-Path $SignerRoot 'SigningConfirmation.ps1')

function Assert-Progress($Condition, [string]$Message) { if (!$Condition) { throw $Message } }
& {
    $consoleTrace = @{Path=[IO.Path]::GetTempFileName()}
    $originalCulture=[CultureInfo]::CurrentCulture
    $culture=[CultureInfo]::GetCultureInfo('th-TH').Clone()
    $culture.DateTimeFormat.TimeSeparator='.'
    try {
        [CultureInfo]::CurrentCulture=$culture
        foreach ($source in '2026-12-18T22:00:01Z','2026-12-18T22:00:01.1234567Z') {
            $received=[Collections.Generic.List[string]]::new()
            $EventSink={ param($message,$at) $received.Add($at) }
            Write-SigningEvent 'Reviewed' $source
            $local=[DateTimeOffset]::Parse($source,[CultureInfo]::InvariantCulture).ToLocalTime()
            $rendered=$local.ToString("yyyy-MM-dd'T'HH:mm:ss.fffzzz",[CultureInfo]::InvariantCulture)
            $line=Get-Content -LiteralPath $consoleTrace.Path -Tail 1
            Assert-Progress ($line -cmatch '^\[\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}[+-]\d{2}:\d{2}\] Reviewed ' -and
                $line.EndsWith("(GitHub $rendered)") -and $received[0] -ceq $source) 'Local trace timestamps or the original event instant changed.'
        }
    } finally {
        [CultureInfo]::CurrentCulture=$originalCulture
        Remove-Item -LiteralPath $consoleTrace.Path
    }
}
$events = [Collections.Generic.List[hashtable]]::new()
$frames = [Collections.Generic.Queue[hashtable]]::new()
$ProgressSink = { param($record) $events.Add($record) }
$traceLines = [Collections.Generic.List[string]]::new()
$EventSink = { param($message, $at) $traceLines.Add($message) }
function Start-Sleep { if (!$frames.Count) { throw 'Worker kept polling after the final fixture.' } }
function Restart-SigningQueueItem {}
function Submit-SigningGate {}
function Get-SigningQueueRun {
    $script:current = $frames.Dequeue()
    if ($current.LocalPhases) {
        foreach ($phase in $current.LocalPhases) { Set-LocalSigningProgress $current.LocalBatch $phase }
    }
    return $current
}
function Get-SigningGate { if ($current.Gate) { return @{ Batch=$current.Gate } } }
function Get-PrivateSigningProgress { return @{ Message='Preparing local inputs'; Phase='prepare' } }
$fixtureRunner = [pscustomobject]@{ HasExited=$false; Stopped=$false }
$fixtureRunner | Add-Member ScriptMethod Stop { $this.Stopped = $true }
$fixtureRunner | Add-Member ScriptMethod Dispose { }
$startRunner = { param($s) $env:SIGNBOUNCER_PROGRESS_CHANNEL=$s.ProgressChannelName; $fixtureRunner.Stopped=$false; return $fixtureRunner }
$selected = [pscustomobject]@{ Repository='fixture/source'; RunId=42; Attempt=1; Number=3; Ref='v1.2.0'; Sha='a'*40; Batch='app'; Kind='Retry'
    Project=@{ displayName='Example'; batches=@{app=@('example.exe','uninstaller.exe'); setup=@('setup.exe')} }; Url='https://example.invalid/42' }
$oldChannel = $env:SIGNBOUNCER_PROGRESS_CHANNEL
try {
    $frames.Enqueue(@{run_attempt=1; status='completed'; conclusion='failure'})
    $frames.Enqueue(@{run_attempt=2; status='waiting'; Gate='app'})
    $frames.Enqueue(@{run_attempt=2; status='in_progress'; Stage='sign-app / request'; PrivateRunId=88})
    $frames.Enqueue(@{run_attempt=2; status='in_progress'; Stage='package, lint'; ReleasePhase='package'; LocalBatch='app'; LocalPhases=@('ready','recheck','sign')})
    $frames.Enqueue(@{run_attempt=2; status='waiting'; Gate='setup'})
    $frames.Enqueue(@{run_attempt=2; status='in_progress'; Stage='sign-setup / request'; PrivateRunId=89})
    $frames.Enqueue(@{run_attempt=2; status='in_progress'; Stage='verify'; ReleasePhase='verify'; LocalBatch='setup'; LocalPhases=@('ready','recheck','sign')})
    $frames.Enqueue(@{run_attempt=2; status='in_progress'; VerificationConclusion='success'; Stage='publish'; ReleasePhase='publish'})
    $frames.Enqueue(@{run_attempt=2; status='completed'; conclusion='failure'; updated_at=[DateTimeOffset]::UtcNow.AddSeconds(12)})
    Invoke-SigningSelection $selected approved $startRunner
    Assert-Progress ($events[0].phase -ceq 'check' -and !($events | Where-Object { $_.attempt -ne 2 })) 'Progress leaked to the original failed attempt.'
    Assert-Progress ($events[-1].conclusion -ceq 'failure' -and $events[-1].finishedAt -and $fixtureRunner.Stopped) 'Failed publication was reported as successful verification.'
    Assert-Progress (($events.phase -join ',') -match 'package,.+,verify,publish,complete$') 'A parallel sibling job masked a known release stage.'
    foreach ($batch in 'app','setup') {
        $seen = @($events | Where-Object { $_.batch -ceq $batch })
        Assert-Progress (($seen.phase -join ',') -match 'dispatch,prepare,ready,recheck,sign') "Missing local events on $batch."
    }
    Assert-Progress (@($events.approvedAt | Where-Object { $_ } | Sort-Object -Unique).Count -eq 1) 'Installer review replaced the original approval time.'

    foreach ($firstGate in $false,$true) {
        $events.Clear()
        $selected.Kind='Pending'; $selected.Batch='setup'
        $frames.Enqueue(@{run_attempt=1; status='waiting'; Gate='setup'; FirstApprovalIsSetup=$firstGate})
        $frames.Enqueue(@{run_attempt=1; status='completed'; conclusion='success'; updated_at=[DateTimeOffset]::UtcNow})
        Invoke-SigningSelection $selected approved $startRunner
        Assert-Progress (([bool]$events[-1].approvedAt) -eq $firstGate) 'Installer resume claimed an unobserved app approval.'
    }

    # GitHub may report stopping before the local HRESULT arrives. Send the new detail to the same round once.
    $events.Clear(); $traceLines.Clear()
    $channel = New-SigningProgressChannel
    try {
        $env:SIGNBOUNCER_PROGRESS_CHANNEL = $channel.Name
        $state = @{ lastRank=-1; channel=$channel }
        Send-SigningProgress $state $selected stopping
        Set-LocalSigningProgress $selected.Batch stopping -DiagnosticCode 0x80100004u
        Read-LocalSigningProgress $state $selected
        Read-LocalSigningProgress $state $selected
        Assert-Progress (($events.phase -join ',') -ceq 'stopping,stopping' -and !$events[0].diagnostic -and $events[1].diagnostic -match '0x80100004' -and $traceLines.Count -eq 1) 'Initial stopping update masked a later diagnostic.'
    } finally { $channel.View.Dispose(); $channel.Map.Dispose() }

    # Only the confirmed round sees a delayed native operation or its recovery stop. Retried polling emits the signal once.
    $events.Clear(); $traceLines.Clear()
    $channel = New-SigningProgressChannel
    try {
        $selected.Batch = 'app'
        $state = @{ lastRank=-1; channel=$channel }
        $env:SIGNBOUNCER_PROGRESS_CHANNEL = $channel.Name
        Set-LocalSigningProgress app sign
        Set-LocalSigningProgress app delayed
        Read-LocalSigningProgress $state $selected
        Read-LocalSigningProgress $state $selected
        Assert-Progress (($events.phase -join ',') -ceq 'sign,delayed' -and $events[-1].diagnostic -like '*still running after 60 seconds*') 'A delayed SignTool failed to provide the scoped recovery hint.'
        Assert-Progress (!(Test-StopSigningRound $channel.View 'app')) 'Time alone stopped a signing operation.'
        Set-StopSigningRound $channel 'setup'
        Assert-Progress (!(Test-StopSigningRound $channel.View 'app') -and (Test-StopSigningRound $channel.View 'setup')) 'Stop crossed hardware round boundaries.'
        $selected.Batch = 'setup'
    } finally { $channel.View.Dispose(); $channel.Map.Dispose() }

    # An old desktop creates a 64-byte map. It can still see a newer hardware job stop at its original offset.
    $name = 'SignBouncer-Progress-' + [guid]::NewGuid().ToString('N')
    $legacyMap = [IO.MemoryMappedFiles.MemoryMappedFile]::CreateNew($name, 64)
    $legacyView = $legacyMap.CreateViewAccessor(0, 64)
    try {
        $env:SIGNBOUNCER_PROGRESS_CHANNEL = $name
        Set-LocalSigningProgress setup stopping -DiagnosticCode 0x80100004u
        Assert-Progress ($legacyView.ReadInt64(56) -gt 0 -and !$legacyView.ReadInt64(24)) 'A newer hardware job missed the legacy stopping slot.'
    } finally { $legacyView.Dispose(); $legacyMap.Dispose() }

    # A genuinely slow process remains alive after the delay notice. An explicit stop ends only its own wait.
    foreach ($stop in $false,$true) {
        $channel = New-SigningProgressChannel
        try {
            $env:SIGNBOUNCER_PROGRESS_CHANNEL = $channel.Name
            $start = [Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
            $start.UseShellExecute = $false
            $start.RedirectStandardError = $start.RedirectStandardOutput = $true
            foreach ($arg in '-NoProfile','-NonInteractive','-Command','Start-Sleep -Milliseconds 700') { $start.ArgumentList.Add($arg) }
            if ($stop) { Set-StopSigningRound $channel app }
            $process = [Diagnostics.Process]::Start($start)
            try {
                $limit = [DateTimeOffset]::UtcNow.AddSeconds(15)
                $failure = $null
                try {
                    Wait-ConfirmedSigningProcess $process app $limit.ToUnixTimeSeconds() $limit.UtcDateTime ([TimeSpan]::FromMilliseconds(50))
                } catch { $failure = $_.Exception.Message }
                if ($stop) {
                    Assert-Progress ($failure -like '*operator stopped*' -and $channel.View.ReadUInt32(64) -eq 6) 'Cancellation did not discard this native wait.'
                } else {
                    Assert-Progress (!$failure -and $process.HasExited -and $channel.View.ReadInt64(72) -gt 0) 'The slow process was terminated or never reported to the operator.'
                }
            } finally {
                if (!$process.HasExited) { $process.Kill($true); $process.WaitForExit() }
                $process.Dispose()
            }
        } finally { $channel.View.Dispose(); $channel.Map.Dispose() }
    }

    # A runner exits just before the next local poll. The exit reason and final diagnostic must both survive.
    $events.Clear(); $traceLines.Clear()
    $frames.Enqueue(@{run_attempt=1; status='waiting'; Gate='setup'})
    $failure = $null
    try {
        Invoke-SigningSelection $selected approved {
            param($s)
            $env:SIGNBOUNCER_PROGRESS_CHANNEL = $s.ProgressChannelName
            Set-LocalSigningProgress $s.Batch sign
            Set-LocalSigningProgress $s.Batch stopping -DiagnosticCode 0x80100004u
            $exited = [pscustomobject]@{ HasExited=$true }
            $exited | Add-Member ScriptMethod Dispose { }
            return $exited
        }
    } catch { $failure = $_.Exception.Message }
    Assert-Progress ($failure -like '*runner could not start*' -and $events[-1].diagnostic -match '0x80100004' -and $traceLines[-1] -ceq $events[-1].diagnostic) 'Lost the diagnostic or the original listener error during cleanup.'

    # A harmless child emits the native error format seen in SignTool. The IPC & JSON must never carry private output.
    $fixtures = @(
        @{ Native='Error information: "Error: Digest sign." (-2146435068/0x80100004)'; Expected='invalid smart-card parameter'; Batch='app' }
        @{ Native='Error information: "Error: Digest sign." (-2146434965/0x8010006B)'; Expected='incorrect smart-card PIN'; Batch='setup'; Stderr=$true }
        @{ Native='Fehlerinformationen: "Fixture." (-2146434964/0x8010006C)'; Expected='PIN is blocked'; Batch='app' }
        @{ Native='unrelated filename 0x8010006B.exe'; Expected='private coordinator'; Batch='setup' }
        @{ Native='Error information: "Error: Digest sign." (-2146435068/0x80100004)'; Success=$true; Batch='app' }
    )
    foreach ($fixture in $fixtures) {
        $channel = New-SigningProgressChannel
        try {
            $env:SIGNBOUNCER_PROGRESS_CHANNEL = $channel.Name
            $batch = $fixture.Batch
            $start = [Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
            $start.UseShellExecute = $false
            $start.RedirectStandardError = $start.RedirectStandardOutput = $true
            $start.Environment['FIXTURE_STDERR'] = if ($fixture.Stderr) { '1' } else { '0' }
            $start.Environment['FIXTURE_OUTPUT'] = $fixture.Native
            $start.Environment['FIXTURE_EXIT'] = if ($fixture.Success) { '0' } else { '1' }
            $script = '[Console]::Out.WriteLine("private-fixture-data"); [Console]::Error.WriteLine("private-fixture-data");' +
                'if ($env:FIXTURE_STDERR -eq "1") { [Console]::Error.WriteLine($env:FIXTURE_OUTPUT) } else { [Console]::Out.WriteLine($env:FIXTURE_OUTPUT) }; exit $env:FIXTURE_EXIT'
            foreach ($arg in '-NoProfile','-NonInteractive','-Command',$script) { $start.ArgumentList.Add($arg) }
            $process = [Diagnostics.Process]::Start($start)
            $failure = $null
            try {
                Set-LocalSigningProgress $batch sign
                $limit = [DateTimeOffset]::UtcNow.AddSeconds(15)
                Wait-ConfirmedSigningProcess $process $batch $limit.ToUnixTimeSeconds() $limit.UtcDateTime
            } catch { $failure = $_.Exception.Message }
            finally {
                if (!$process.HasExited) { $process.Kill($true); $process.WaitForExit() }
                $process.Dispose()
            }
            $events.Clear(); $traceLines.Clear()
            $state = @{ lastRank=-1; channel=$channel }
            $selected.Batch = if ($batch -ceq 'app') { 'setup' } else { 'app' }
            Read-LocalSigningProgress $state $selected
            Assert-Progress (!$events.Count -and !$traceLines.Count) 'A diagnostic crossed between batches.'
            $selected.Batch = $batch
            Read-LocalSigningProgress $state $selected
            Read-LocalSigningProgress $state $selected
            if ($fixture.Success) {
                Assert-Progress (!$failure -and ($events.phase -join ',') -ceq 'sign' -and !$traceLines.Count) 'Success was misreported as a smart-card failure.'
                continue
            }
            Assert-Progress ($failure -like '*No automatic retry*' -and ($events.phase -join ',') -ceq 'sign,stopping') 'Unexpected failure handling.'
            $detail = $events[-1].diagnostic
            Assert-Progress ($detail -match $fixture.Expected -and $traceLines.Count -eq 1 -and $traceLines[0] -ceq $detail) 'Missing diagnostic in progress or trace.'
            if ($fixture.Expected -ceq 'invalid smart-card parameter') {
                Assert-Progress ($detail -match '0x80100004' -and $detail -match 'RDP' -and $detail -notmatch 'incorrect.*PIN') 'Diagnosed the wrong cause for an invalid parameter.'
            }
            Assert-Progress (($events | ConvertTo-Json) -notmatch 'private-fixture|Error information|\.exe' -and $failure -notmatch 'private-fixture|Error information') 'Raw native output escaped the private job.'
        } finally { $channel.View.Dispose(); $channel.Map.Dispose() }
    }
} finally { $env:SIGNBOUNCER_PROGRESS_CHANNEL=$oldChannel }
Write-Host 'Numbered stages, local readiness, attempt identity, terminal results and sanitized SignTool diagnostics passed.'
