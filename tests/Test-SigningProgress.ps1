#requires -Version 7.6
# Test the production state transitions using synthetic source runs and the real, per-selection Windows IPC.
param([string]$SignerRoot = "$PSScriptRoot/../template/signer")
$ErrorActionPreference = 'Stop'
. (Join-Path $SignerRoot 'WaitingConsole.ps1')

function Assert-Progress($Condition, [string]$Message) { if (!$Condition) { throw $Message } }
$events = [Collections.Generic.List[hashtable]]::new()
$frames = [Collections.Generic.Queue[hashtable]]::new()
$ProgressSink = { param($record) $events.Add($record) }
$EventSink = { }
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
} finally { $env:SIGNBOUNCER_PROGRESS_CHANNEL=$oldChannel }
Write-Host 'Numbered-stage events, local readiness, attempt-bound approval and terminal publication passed.'
