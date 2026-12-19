#Requires -Version 7.6
. "$PSScriptRoot/SigningAdmission.ps1"

function Start-ControllerSourceQuery($Item) {
    $info = [Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME 'pwsh.exe'))
    $info.WorkingDirectory = $PSScriptRoot
    $info.CreateNoWindow = $true
    $info.UseShellExecute = $false
    $info.RedirectStandardInput = $info.RedirectStandardOutput = $info.RedirectStandardError = $true
    $info.StandardInputEncoding = $info.StandardOutputEncoding = [Text.UTF8Encoding]::new($false)
    $script = {
        $ErrorActionPreference = 'Stop'
        [Console]::InputEncoding = [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
        . ./LiveSourceRun.ps1
        try {
            $item = [Console]::ReadLine() | ConvertFrom-Json -DateKind String
            Invoke-ControllerSourceCheck $item | ConvertTo-Json -Compress
        } catch {
            $diagnostic = $_.Exception.Data['SignBouncerSourceDiagnostic'] ?? 'The controller could not verify the approved public source.'
            @{status='denied';message=$diagnostic} | ConvertTo-Json -Compress
        }
    }
    foreach ($arg in '-NoLogo','-NoProfile','-NonInteractive','-Command',$script.ToString()) { $info.ArgumentList.Add($arg) }
    foreach ($key in 'GH_DEBUG','GH_TOKEN','GITHUB_TOKEN','GH_ENTERPRISE_TOKEN','GITHUB_ENTERPRISE_TOKEN') {
        $null = $info.Environment.Remove($key)
    }
    $p = [Diagnostics.Process]::Start($info)
    try {
        $task = @{Process=$p; Out=$p.StandardOutput.ReadToEndAsync(); Err=$p.StandardError.ReadToEndAsync(); Timer=[Diagnostics.Stopwatch]::StartNew()}
        $p.StandardInput.WriteLine(($Item | Select-Object Repository,RunId,Attempt,Sha,Ref,Number,@{n='Project';e={@{repository=$_.Project.repository;workflow=$_.Project.workflow}}} | ConvertTo-Json -Compress))
        $p.StandardInput.Close()
        return $task
    } catch { Stop-ControllerSourceQuery @{Process=$p}; throw }
}

function Stop-ControllerSourceQuery($Query) {
    $p = $Query.Process
    try {
        if (!$p.HasExited) { try { $p.Kill($true) } catch [InvalidOperationException] { if (!$p.HasExited) { throw } } }
    } finally { $p.Dispose() }
}

function Update-ControllerSourceCheck($Permit) {
    if (!$Permit.PrivateRun) { return }
    $nonce = $Permit.Request.ReadInt64(0)
    # A new hardware request supersedes any abandoned lookup. Never reuse its result for the new challenge.
    if ($Permit.Query -and $nonce -ne $Permit.Nonce) { Stop-ControllerSourceQuery $Permit.Query; $Permit.Query=$null }
    if (!$nonce -or $Permit.View.ReadInt64(72) -eq $nonce) { return }
    $verdict = 3
    try {
        if (!$Permit.Query) {
            $Permit.Nonce=$nonce
            $Permit.Query=Start-ControllerSourceQuery $Permit.Item
        }
        $query = $Permit.Query
        if ($query.Timer.Elapsed.TotalSeconds -gt 75) { throw 'The authenticated source check timed out.' }
        if (!$query.Process.HasExited -or !$query.Out.IsCompleted -or !$query.Err.IsCompleted) { return }
        if ($query.Process.ExitCode) { throw 'The controller source-check helper exited before it finished.' }
        $result = $query.Out.GetAwaiter().GetResult() | ConvertFrom-Json -DateKind String
        switch -CaseSensitive ($result.status) {
            'verified' {
                if ($result.ref -cne $Permit.Item.Ref -or [string]$result.number -cne [string]$Permit.Item.Number) {
                    throw 'The controller observed a different source ref or build number.'
                }
                Write-SigningEvent "Verified the public $($Permit.Item.Batch) signing request using the controller's GitHub CLI login."
                $verdict=1
            }
            'anonymous' {
                Write-SigningEvent 'Warning: the controller GitHub CLI login is unavailable. This round is checking the public source anonymously.'
                $verdict=2
            }
            'denied' { throw $result.message }
            default { throw 'The controller source-check helper returned an invalid response.' }
        }
    } catch {
        Write-SigningEvent "Signing stopped during the controller source check. $($_.Exception.Message)"
    }
    if ($Permit.Query) { Stop-ControllerSourceQuery $Permit.Query; $Permit.Query=$null }
    $Permit.View.Write(64,[int]$verdict)
    $Permit.View.Write(72,$nonce)
}

function Test-BoundLoginOutage($Lane, [Exception]$ErrorDetail) {
    # The private signing job has a 50-minute timeout. The worker still enforces the request's own deadline.
    if (!$Lane.Admission.PrivateRun -or ([DateTimeOffset]::UtcNow - $Lane.Admission.BoundAt).TotalMinutes -ge 50) { return $false }
    for ($e=$ErrorDetail; $e; $e=$e.InnerException) {
        if ($e.Data['SignBouncerLoginUnavailable'] -eq $true) { return $true }
    }
    return $false
}

function New-ReviewLane($Projects, $Selection) {
    $item = Get-SelectedQueueItem $Projects $Selection.repository $Selection.runId $Selection.attempt
    if ($item.Kind -cne 'Pending' -or $item.Sha -cne $Selection.sha -or $item.Batch -cne $Selection.batch) {
        throw 'This signing gate, attempt or commit changed. Refresh Waiting and review it again.'
    }
    @{ Item=$item; First=$true; Expected=$item.Batch; Progress=@{lastRank=-1; approvedAt=$null; channel=$null}
       Admission=$null; PrivateRun=0L; Done=$false; Stopped=$false; Failures=0; Status=''; Unconfirmed=$false
       CountsAsStart=$false; Outcome=$null; LastPickup=$null; LastConflict=''; PickUpMessage='' }
}

function Stop-ReviewLane($Lane) {
    if ($Lane.Admission) { Close-RoundAdmission $Lane.Admission; $Lane.Admission=$null }
}

function Wait-SelectedSigningListener($Runner, $Controller, [timespan]$Timeout) {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    foreach ($lane in $Controller.Lanes) {
        Send-SigningProgress $lane.Progress $lane.Item check
        & $Controller.Sink 'Connecting the local GitHub runner before approving this signing request. You can stop local work during this wait.' $null $lane.Item
    }
    $reportedConflict=$false
    do {
        Read-SigningRunnerConnection $Runner
        if ($Runner.HasExited) { throw 'The runner exited before it began listening. Your approvals are still waiting. Check the runner in Setup and try again.' }
        if ($Runner.SigningOutput.Conflict -and !$reportedConflict) {
            $reportedConflict=$true
            foreach ($lane in $Controller.Lanes) {
                & $Controller.Sink 'GitHub reports another session for this runner. The listener is reconnecting. Your signing request is still awaiting approval.' $null $lane.Item
            }
        }
        if ($Runner.SigningOutput.Listening) {
            foreach ($lane in $Controller.Lanes) {
                & $Controller.Sink 'The current local runner is listening for jobs. Rechecking this release before sending its approval.' $null $lane.Item
            }
            return
        }
        if ($clock.Elapsed -ge $Timeout) { break }
        Start-Sleep -Milliseconds 200
    } while ($true)
    throw 'The local runner did not confirm it was listening in time. SignBouncer has not approved these releases. Check the runner connection in Setup and any other listener using this registration, then retry from Waiting.'
}

function Update-QueuedSigningProgress($Lane, $Controller, $Progress) {
    $now = [DateTimeOffset]::UtcNow
    $queued = $Progress.QueuedSince ?? $Progress.EventAt
    $connection = $Controller.Runner.SigningOutput
    $conflict = if ($connection.Conflict) { if ($connection.Reconnected) { 'reconnected' } else { 'conflict' } }
    if (!$queued -or (($now - [DateTimeOffset]$queued).TotalSeconds -lt 60 -and !$conflict)) { return }
    if ($Lane.LastPickup -and ($now - $Lane.LastPickup).TotalSeconds -lt 60 -and $Lane.LastConflict -eq $conflict) { return }
    $Lane.LastPickup=$now
    $Lane.LastConflict=$conflict
    $registration=$Controller.Registration
    if ($registration.agentId -gt 0 -and (!$Controller.CheckedRunner -or ($now - $Controller.CheckedRunner).TotalSeconds -ge 60)) {
        $Controller.CheckedRunner=$now
        $Controller.RunnerStatus=''
        try {
            $reported = Invoke-QueueGitHub "repos/$($Controller.Coordinator)/actions/runners/$([long]$registration.agentId)"
            if ($reported.id -eq $registration.agentId -and $reported.name -ieq $registration.agentName -and $reported.status -cin 'online','offline') {
                $Controller.RunnerStatus = if ($reported.status -ceq 'offline') { 'offline' } elseif ($reported.busy) { 'online and busy' } else { 'online and idle' }
            }
        } catch { } # This optional endpoint needs repository administration read access.
    }
    $message = if ($Progress.AssignedRunner -gt 0) { "GitHub assigned the signing job to runner $($Progress.AssignedRunner). Waiting for it to start." }
        elseif ($Progress.JobStatus -ceq 'queued') { 'GitHub reports the signing job is queued and unassigned.' }
        else { 'GitHub finished intake. It has not reported a runner assignment for the signing job.' }
    if ($Controller.RunnerStatus) { $message += " Runner $($registration.agentName) is $($Controller.RunnerStatus)." }
    if ($conflict -ceq 'conflict') { $message += ' GitHub reports another session for this runner. The listener is reconnecting.' }
    if ($conflict -ceq 'reconnected') { $message += ' The listener reported a session conflict and has since reported listening again.' }
    $message += ' You can keep waiting or cancel this signing round.'
    if ($Lane.PickUpMessage -ne $message) {
        $Lane.PickUpMessage = $message
        Write-SigningEvent $message
        Send-SigningProgress $Lane.Progress $Lane.Item queued $now -Diagnostic $message
    }
}

function Update-ReviewLane($Lane, $Controller) {
    $item = $Lane.Item
    # A scoped sink is visible only down this call stack. Global runner diagnostics stay unscoped.
    $EventSink = { param($message,$at) & $Controller.Sink $message $at $item }
    $run = Get-SigningQueueRun $item -IncludeStage
    if ([int]$run.run_attempt -ne $item.Attempt) { throw 'A newer public attempt replaced the selected release.' }

    Read-LocalSigningProgress $Lane.Progress $item
    if ($run.status -ceq 'completed') {
        if ($run.conclusion -cne 'success' -and $Lane.Admission) {
            Set-StopSigningRound $Lane.Progress.channel $item.Batch
        }
        Stop-ReviewLane $Lane
        Send-SigningProgress $Lane.Progress $item complete $run.updated_at $run.conclusion
        Write-SigningEvent "$(Get-SigningRowLabel $item) ended with $($run.conclusion). $($run.FailedJobUrl ?? $item.Url)" $run.updated_at
        $Lane.Done = $true
        $Lane.Outcome = $run.conclusion
        return
    }

    # Track the public bridge for the current round even when a separate source job overlaps it.
    if ($Lane.Admission -and $run.PrivateRunId) {
        Confirm-RoundDispatch $Lane.Admission ([long]$run.PrivateRunId) $Controller.Coordinator
        $Lane.PrivateRun = [long]$run.PrivateRunId
        $Lane.Progress.privateRunId = $Lane.PrivateRun
        if ($Lane.Unconfirmed) {
            $Lane.Unconfirmed=$false
            if ($Lane.CountsAsStart) { $Lane.Progress.approvedAt = $Lane.SentAt }
            Send-SigningProgress $Lane.Progress $item dispatch
            Write-SigningEvent 'The source bridge confirmed the dispatched signing round.'
        }
    }
    if ($Lane.Admission -and $Lane.PrivateRun) {
        try { $progress = Get-PrivateSigningProgress $Lane.PrivateRun }
        catch {
            $progress=$null
            if ($Lane.Status -cne 'unavailable') {
                Write-SigningEvent 'The private job status is unavailable. Watching the public signing job for its result.'
                $Lane.Status='unavailable'
            }
        }
        if ($progress) {
            if ($progress.Message -cne $Lane.Status) { Write-SigningEvent $progress.Message $progress.EventAt; $Lane.Status = $progress.Message }
            Read-LocalSigningProgress $Lane.Progress $item
            Send-SigningProgress $Lane.Progress $item $progress.Phase $progress.EventAt
            if ($progress.Phase -ceq 'queued') { Update-QueuedSigningProgress $Lane $Controller $progress }
            if ($progress.Phase -ceq 'return') {
                # A SignTool step returning alone is insufficient. Wait for the private job to publish signatures successfully.
                if ($progress.HardwareComplete) { Stop-ReviewLane $Lane }
            } elseif ($progress.HardwareEnded) {
                Set-StopSigningRound $Lane.Progress.channel $item.Batch
                Stop-ReviewLane $Lane
                $Lane.Stopped = $true
            }
        }
    }
    if ($Lane.Admission -and $run.BridgeConclusion) {
        # This public job can return success only after collecting the signatures from its exact private dispatch.
        if ($run.BridgeConclusion -cne 'success') {
            Set-StopSigningRound $Lane.Progress.channel $item.Batch
            $Lane.Stopped = $true
        }
        Stop-ReviewLane $Lane
    }
    if (!$Lane.Admission -and !$Lane.First -and $run.ReleasePhase) {
        # Only a completed bridge or successful private job can release admission. A concurrent source sibling named verify
        # cannot withdraw consent while the native process still uses it.
        Send-SigningProgress $Lane.Progress $item $run.ReleasePhase ($run.ReleasePhaseAt ?? $run.StageAt)
    }

    if (!$Lane.First -and !$Lane.Stopped -and !$Lane.Admission -and $item.Batch -ceq 'app' -and 'setup' -cin $item.Project.batches.Keys) {
        $Lane.Expected = 'setup'
    }
    $active = @($Controller.Lanes | Where-Object Admission).Count
    if (!$Lane.Expected -or $active -ge 2) { return }
    if ($Controller.Lanes | Where-Object { $_.Admission -and $_.Progress.lastPhase -cin 'delayed','stopping' }) { return }
    if (!$Lane.First -and $run.status -cne 'waiting' -and "sign-$($Lane.Expected) / request" -cnotin @($run.Stage -split ', ')) { return }
    $gate = Get-SigningGate $item
    if (!$gate) {
        if ($Lane.First) { throw 'The displayed signing gate was already consumed. Refresh Waiting.' }
        return
    }
    if ($gate.Batch -cne $Lane.Expected -or $gate.ArtifactId -lt 1) { throw 'The displayed signing batch or artifact changed. Refresh Waiting.' }
    $item.Batch = $gate.Batch
    $Lane.Progress.channel ??= New-SigningProgressChannel
    $Lane.Admission = New-RoundAdmission $Controller.Session $item $gate.ArtifactId $Lane.Progress.channel.Name
    $Lane.PrivateRun = 0L
    $Lane.Progress.privateRunId=$null
    $Lane.LastPickup=$null; $Lane.LastConflict=''; $Lane.PickUpMessage=''
    $Lane.Status = ''
    Send-SigningProgress $Lane.Progress $item check
    # A lost response to this POST must never trigger a second approval. Mark the gate before sending.
    $Lane.Expected = $null
    $Lane.First = $false
    $Lane.SentAt = [DateTimeOffset]::UtcNow
    $Lane.CountsAsStart = !$Lane.Progress.approvedAt -and ($item.Batch -ceq 'app' -or $run.FirstApprovalIsSetup)
    $receipt = @{}
    try { Submit-SigningGate $item approved -ExpectedArtifactId $gate.ArtifactId -Receipt $receipt } catch {
        if (!$receipt.Posting -or $_.Exception.Message -match '\(HTTP 4\d\d\)') {
            Stop-ReviewLane $Lane
            $Lane.Stopped=$true
            $Lane.Done=$true
            Write-SigningEvent "GitHub did not accept the approval. Refresh Waiting. $($_.Exception.Message)"
            return
        }
        $Lane.Unconfirmed=$true
        Write-SigningEvent "GitHub did not confirm receipt of this approval. Checking the release without resubmitting. $($_.Exception.Message)"
        return
    }
    if ($Lane.CountsAsStart) { $Lane.Progress.approvedAt = $Lane.SentAt }
    Send-SigningProgress $Lane.Progress $item dispatch
    Write-SigningEvent "Approved $($item.Batch) signing for $(Get-SigningRowLabel $item). Waiting for the public bridge."
}

function Invoke-SigningRounds($Projects, [object[]]$Selections, [scriptblock]$RunnerFactory, [string]$Coordinator, $Registration,
    [timespan]$StartupTimeout = [timespan]::FromMinutes(5)) {
    if (!$Selections.Count) { throw 'Select at least one release.' }
    $lanes = [Collections.Generic.List[hashtable]]::new()
    $ids = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($selected in $Selections) {
        if (!$ids.Add("$($selected.repository)#$($selected.runId)")) { throw 'Duplicate release selection.' }
        $lanes.Add((New-ReviewLane $Projects $selected))
    }
    $controller = @{Session=[Guid]::NewGuid().ToString('N'); Coordinator=$Coordinator; Registration=$Registration; Lanes=$lanes; Sink=$EventSink}
    $runner = $null
    try {
        $runner = & $RunnerFactory ([pscustomobject]@{ReviewSession=$controller.Session;SourceCheck=1})
        if (!$runner -or $runner.HasExited) { throw 'The interactive signing runner could not start.' }
        $controller.Runner=$runner
        Wait-SelectedSigningListener $runner $controller $StartupTimeout
        while ($lanes | Where-Object { !$_.Done }) {
            if ($runner) {
                Read-SigningRunnerConnection $runner
                if ($runner.HasExited) { throw 'The local signing runner stopped. Check Waiting and Archive before retrying unfinished releases.' }
            }
            foreach ($lane in $lanes) {
                if ($lane.Done) { continue }
                if ($lane.First -and @($lanes | Where-Object Admission).Count -ge 2) { continue }
                try {
                    Update-ReviewLane $lane $controller
                    if ($lane.Admission -and !$lane.PrivateRun -and ([DateTimeOffset]::UtcNow - $lane.SentAt).TotalMinutes -gt 4) {
                        throw 'GitHub did not identify the exact private signing dispatch in time. Refresh Waiting to see whether the approval is still pending.'
                    }
                    $lane.Failures = 0
                    if ($lane.LoginWarning) {
                        & $controller.Sink 'The GitHub CLI login is available again. Authenticated release monitoring has resumed.' $null $lane.Item
                    }
                    $lane.LoginWarning = $false
                } catch {
                    if (Test-BoundLoginOutage $lane $_.Exception) {
                        if (!$lane.LoginWarning) {
                            & $controller.Sink 'The controller lost its GitHub login while monitoring this admitted signing round. Public source checks can fall back to anonymous access. Sign in again to see private status and approve further rounds.' $null $lane.Item
                            $lane.LoginWarning = $true
                        }
                        continue
                    }
                    $lane.Failures++
                    & $controller.Sink "Could not update $(Get-SigningRowLabel $lane.Item). $($_.Exception.Message)" $null $lane.Item
                    if ($lane.Failures -ge 3) {
                        if ($lane.Admission) { Set-StopSigningRound $lane.Progress.channel $lane.Item.Batch }
                        Stop-ReviewLane $lane
                        $lane.Done = $true
                    }
                }
            }
            if (!($lanes | Where-Object { !$_.Done })) { break }
            if ($runner -and !($lanes | Where-Object { !$_.Done -and ($_.First -or $_.Admission -or $_.Expected) })) {
                Stop-SelectedSigningRunner $runner
                $runner=$null
                $controller.Runner=$null
            }
            for ($tick=0; $tick -lt 20; $tick++) {
                if ($runner) { Read-SigningRunnerConnection $runner }
                foreach ($lane in $lanes) {
                    if ($lane.Admission) {
                        $EventSink = { param($message,$at) & $controller.Sink $message $at $lane.Item }
                        Update-ControllerSourceCheck $lane.Admission
                        Read-LocalSigningProgress $lane.Progress $lane.Item
                    }
                }
                Start-Sleep -Milliseconds 250
            }
        }
    } finally {
        # Revoke authorization before stopping or replacing the listener.
        try { foreach ($lane in $lanes) { Stop-ReviewLane $lane } }
        finally {
            try { if ($runner) { Stop-SelectedSigningRunner $runner } }
            finally {
                foreach ($lane in $lanes) {
                    $channel = $lane.Progress.channel
                    if ($channel) { $channel.View.Dispose(); $channel.Map.Dispose() }
                }
            }
        }
    }
    if ($lanes | Where-Object { $_.Outcome -cne 'success' }) {
        throw 'One or more selected releases did not finish successfully. See the release Trace and refresh Waiting or Archive.'
    }
}
