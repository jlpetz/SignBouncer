#requires -Version 7.6
. "$PSScriptRoot/SigningProgress.ps1"

function Write-SigningEvent([string]$Message, $GitHubAt) {
    $stamp = "yyyy-MM-dd'T'HH:mm:ss.fffzzz"
    $culture = [CultureInfo]::InvariantCulture
    $line = "[$([DateTimeOffset]::Now.ToString($stamp, $culture))] $Message"
    if ($GitHubAt) { $line += " (GitHub $(([DateTimeOffset]$GitHubAt).ToLocalTime().ToString($stamp, $culture)))" }
    if ($EventSink) { & $EventSink $Message $GitHubAt } else { Write-Host $line }
    if ($consoleTrace.Path) {
        try { [IO.File]::AppendAllText($consoleTrace.Path, $line + [Environment]::NewLine) }
        catch { $consoleTrace.Path = $null; Write-Warning 'Unable to append to the console trace. Continuing in this terminal.' }
    }
}

function Format-QueueAge([TimeSpan]$Age) {
    if ($Age.TotalDays -ge 1) { return '{0}d {1}h' -f $Age.Days, $Age.Hours }
    if ($Age.TotalHours -ge 1) { return '{0}h {1}m' -f $Age.Hours, $Age.Minutes }
    if ($Age.TotalMinutes -ge 1) { return '{0}m {1}s' -f $Age.Minutes, $Age.Seconds }
    return '{0}s' -f [Math]::Max(0, [int][Math]::Floor($Age.TotalSeconds))
}

function Start-SelectedSigningRunner([string]$RunnerDirectory, $Item) {
    # Keep the runner's normal reconnect and self-update loop. Only the console reads the operator's keyboard.
    if (-not (Test-Path -LiteralPath (Join-Path $RunnerDirectory 'run.cmd') -PathType Leaf)) {
        throw "Cannot find the registered runner in $RunnerDirectory."
    }
    $start = [Diagnostics.ProcessStartInfo]::new((Join-Path ([Environment]::SystemDirectory) 'cmd.exe'))
    $start.WorkingDirectory = $RunnerDirectory
    $start.UseShellExecute = $false
    $start.RedirectStandardInput = $true
    $null = $start.Environment.Remove('SIGNBOUNCER_PROGRESS_CHANNEL')
    if ($Item.ProgressChannelName) { $start.Environment['SIGNBOUNCER_PROGRESS_CHANNEL'] = $Item.ProgressChannelName }
    if ($EventSink) {
        $start.CreateNoWindow = $true
        $start.RedirectStandardOutput = $start.RedirectStandardError = $true
    }
    foreach ($arg in '/d', '/c', '.\run.cmd') { $start.ArgumentList.Add($arg) }
    foreach ($name in 'GH_TOKEN', 'GITHUB_TOKEN', 'GH_ENTERPRISE_TOKEN', 'GITHUB_ENTERPRISE_TOKEN') {
        $null = $start.Environment.Remove($name)
    }
    # Always derive hardware authority from this invocation, including when launched by an older console.
    foreach ($name in 'SIGNBOUNCER_REVIEW_SESSION','SIGNBOUNCER_SOURCE_CHECK','SIGNING_SELECTED_REPOSITORY','SIGNING_SELECTED_RUN','SIGNING_SELECTED_ATTEMPT') {
        $null = $start.Environment.Remove($name)
    }
    if ($Item.ReviewSession) {
        $start.Environment['SIGNBOUNCER_REVIEW_SESSION'] = $Item.ReviewSession
        if ($Item.SourceCheck -ceq 1) { $start.Environment['SIGNBOUNCER_SOURCE_CHECK'] = '1' }
    } else {
        $start.Environment['SIGNING_SELECTED_REPOSITORY'] = $Item.Repository
        $start.Environment['SIGNING_SELECTED_RUN'] = [string]$Item.RunId
        $start.Environment['SIGNING_SELECTED_ATTEMPT'] = [string]$Item.Attempt
    }
    $process = [Diagnostics.Process]::Start($start)
    try {
        $process.StandardInput.Close()
        if ($EventSink -and $Item.ReviewSession) {
            # Poll the two streams on the controller thread. Runner diagnostics can contain paths and account details;
            # expose only the two known connection states, never the raw output.
            $process | Add-Member -NotePropertyName SigningOutput -NotePropertyValue @{
                Out=$process.StandardOutput.ReadLineAsync(); Err=$process.StandardError.ReadLineAsync()
                Listening=$false; Conflict=$false; Reconnected=$false
            }
        } elseif ($EventSink) { $process.BeginOutputReadLine(); $process.BeginErrorReadLine() }
    } catch { Stop-SelectedSigningRunner $process; throw }
    return $process
}

function Read-SigningRunnerConnection($Runner) {
    $output = $Runner.SigningOutput
    if (!$output) { return }
    foreach ($stream in 'Err','Out') {
        $reader = if ($stream -ceq 'Out') { $Runner.StandardOutput } else { $Runner.StandardError }
        for ($i=0; $i -lt 64 -and $output[$stream] -and $output[$stream].IsCompleted; $i++) {
            $line = $output[$stream].GetAwaiter().GetResult()
            if ($null -eq $line) { $output[$stream]=$null; break }
            if ($line -match 'session for this runner already exists|TaskAgentSessionConflictException') {
                $output.Conflict=$true; $output.Reconnected=$false
            } elseif ($stream -ceq 'Out' -and $line -cmatch '\A\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}Z: Listening for Jobs\z') {
                # This line comes from the current child after its broker session is created. "Connected to GitHub" comes earlier.
                $output.Listening=$true
                $output.Reconnected=$output.Conflict
            }
            $output[$stream] = $reader.ReadLineAsync()
        }
    }
}

function Stop-SelectedSigningRunner($Runner) {
    # A launcher using the optional separate Windows account supplies its own stop method.
    try {
        if ($Runner.PSObject.Methods['Stop']) { $Runner.Stop() }
        elseif (-not $Runner.HasExited) {
            try { $Runner.Kill($true) } catch [InvalidOperationException] { if (-not $Runner.HasExited) { throw } }
            $Runner.WaitForExit()
        }
    } finally { $Runner.Dispose() }
}

function Get-SigningRowLabel($Item) {
    $ref = if ($Item.Ref -ceq 'main') { 'rehearsal on main' } else { $Item.Ref }
    return "$($Item.Project.displayName) #$($Item.Number) · $ref · $($Item.Sha.Substring(0, 7))"
}

function Show-SigningWaiting([AllowEmptyCollection()][object[]]$Items) {
    Write-Host ''
    Write-SigningEvent 'Waiting'
    if ($Items.Count -eq 0) { Write-Host 'No releases are waiting.'; return }
    $now = [DateTimeOffset]::UtcNow
    for ($i = 0; $i -lt $Items.Count; $i++) {
        $item = $Items[$i]
        $buildAge = Format-QueueAge ($now - $item.CreatedAt)
        $queueAge = if ($item.WaitingSince) { "waiting $(Format-QueueAge ($now - $item.WaitingSince))" } else { 'queue time unavailable' }
        $files = @($item.Project.batches[$item.Batch]) -join ', '
        if ($item.Batch -ceq 'app' -and 'setup' -cin $item.Project.batches.Keys) {
            $files += ' → ' + ($item.Project.batches.setup -join ', ')
        }
        Write-Host ("  {0}. {1} · {2} · build submitted {3} ago · {4}" -f ($i + 1), (Get-SigningRowLabel $item), $queueAge, $buildAge, $files)
    }
}

function Read-SigningChoice([object[]]$Items) {
    Show-SigningWaiting $Items
    if ($Items.Count -eq 0) { return }
    if ([Console]::IsInputRedirected) { throw 'Open the worker in an interactive PowerShell 7.6+ terminal.' }
    while ($true) {
        $answer = (Read-Host 'Release number, or Enter to keep listening').Trim()
        if (-not $answer) { return }
        $index = 0
        if (-not [int]::TryParse($answer, [ref]$index) -or $index -lt 1 -or $index -gt $Items.Count) {
            Write-Host "Choose a number from 1 to $($Items.Count)."
            continue
        }
        $chosen = $Items[$index - 1]
        Write-Host (Get-SigningRowLabel $chosen)
        $action = (Read-Host '[S] Sign  [R] Reject  [Enter] Keep listening').Trim().ToUpperInvariant()
        if ($action -in 'S', 'SIGN') { return @{ Item = $chosen; Decision = 'approved' } }
        if ($action -in 'R', 'REJECT') {
            $confirmation = Read-Host "Reject $(Get-SigningRowLabel $chosen) and fail this release? [y/N]"
            if ($confirmation.Trim() -in 'y', 'yes') { return @{ Item = $chosen; Decision = 'rejected' } }
            return
        }
        if (-not $action) { return }
        Write-Host 'Choose S, R or Enter.'
    }
}

function Wait-SigningConsoleKey {
    # W refreshes the single list immediately between polls. Ctrl+C remains PowerShell's normal stop key.
    if ([Console]::IsInputRedirected) { throw 'Open the worker in an interactive PowerShell 7.6+ terminal.' }
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while ($clock.Elapsed.TotalSeconds -lt 30) {
        if ([Console]::KeyAvailable -and [Console]::ReadKey($true).Key -eq [ConsoleKey]::W) { return $true }
        Start-Sleep -Milliseconds 200
    }
    return $false
}

function Invoke-SigningSelection($Item, [ValidateSet('approved', 'rejected')][string]$Decision, [scriptblock]$RunnerFactory, [switch]$FailOnError) {
    $selected = $Item.PSObject.Copy()
    $label = Get-SigningRowLabel $selected
    $retried = $selected.Kind -eq 'Retry'
    $attempt = $selected.Attempt
    $progressState = @{ lastRank = -1; approvedAt = $null; channel = $null }
    $selectionTime = [Diagnostics.Stopwatch]::StartNew()
    Write-SigningEvent "Selected $label. Checking its GitHub signing request."
    if ($retried) {
        Write-SigningEvent "Reopening the signing step for $label."
        Restart-SigningQueueItem -Item $selected
        $attempt++
        Write-SigningEvent "Waiting for GitHub to open the approval for attempt $attempt."
    } elseif ($Decision -ceq 'approved') {
        Send-SigningProgress $progressState $selected check
    }
    $runner = $null
    $seen = [Collections.Generic.HashSet[string]]::new()
    $lastStage = ''
    $lastPrivateMessage = ''
    $verified = $false
    $readFailures = 0
    $firstGateWait = [Diagnostics.Stopwatch]::StartNew()
    try {
        while ($true) {
            if ($runner -and $runner.HasExited) { throw "The signing runner stopped during $label. See the runner output above." }
            $expected = if ($seen.Count -eq 0) { $Item.Batch }
                elseif ($seen.Count -eq 1 -and $seen.Contains('app') -and 'setup' -cin $Item.Project.batches.Keys) { 'setup' }
            try {
                $run = Get-SigningQueueRun -Item $selected -IncludeStage
                $gate = $null
                if ([int]$run.run_attempt -eq $attempt -and $run.status -ne 'completed') {
                    $selected.Attempt = $attempt
                    if ($retried -and !$seen.Count -and $Decision -ceq 'approved') { Send-SigningProgress $progressState $selected check }
                    $active = @($run.Stage -split ', ')
                    if ($expected -and ($run.status -eq 'waiting' -or "sign-$expected / request" -cin $active -or
                        "sign-$expected" -cin $active -or (!$retried -and !$runner))) {
                        $gate = Get-SigningGate -Item $selected
                    }
                }
                $readFailures = 0
            } catch {
                $readFailures++
                if ($readFailures -ge 4) { throw "Could not refresh $label after several attempts. $($_.Exception.Message)" }
                if ($readFailures -eq 1) {
                    Write-SigningEvent "Could not refresh $label. Retrying."
                    Write-Warning $_.Exception.Message
                }
                Start-Sleep -Seconds 10
                continue
            }
            if ([int]$run.run_attempt -gt $attempt) { throw "Another attempt has replaced the selection for $label." }
            if (!$verified -and !$runner -and !$gate -and $firstGateWait.Elapsed.TotalMinutes -ge 5) {
                throw "GitHub has not shown the selected approval yet. Keep listening for $label. $($selected.Url)"
            }
            if ([int]$run.run_attempt -lt $attempt) { Start-Sleep -Seconds 5; continue }
            $selected.Attempt = $attempt
            Read-LocalSigningProgress $progressState $selected
            if ($run.status -eq 'completed') {
                if ($Decision -ceq 'approved') {
                    Send-SigningProgress $progressState $selected complete $run.updated_at $run.conclusion
                }
                $link = $run.FailedJobUrl ?? $selected.Url
                if ($ProgressSink) {
                    Write-SigningEvent "$label ended with $($run.conclusion). $link" $run.updated_at
                } else {
                    Write-SigningEvent "$label ended with $($run.conclusion), $(Format-QueueAge $selectionTime.Elapsed) after selection. $link" $run.updated_at
                }
                if ($FailOnError -and ($run.conclusion -ne 'success' -or !$seen.Count)) { throw "The selected review ended without successful signing. $link" }
                return
            }
            if (!$ProgressSink -and $runner -and $run.VerificationConclusion -and $run.VerificationConclusion -ne 'skipped') {
                Write-SigningEvent "Release verification for $label ended with $($run.VerificationConclusion), $(Format-QueueAge $selectionTime.Elapsed) after selection. $($selected.Url)" $run.VerifiedAt
                if ($FailOnError -and $run.VerificationConclusion -ne 'success') { throw "Release verification failed. $($selected.Url)" }
                return
            }
            if ($gate -and -not $seen.Contains($gate.Batch)) {
                if ($verified) { throw 'GitHub returned a signing approval after verification. Refresh Waiting.' }
                # The operator picked one release. Its installer is the sole automatic follow-up to the application.
                if ($gate.Batch -cne $expected) { throw "The signing stage for $label changed. Open Waiting and select it again." }
                $selected.Batch = $gate.Batch
                # Bring up the local listener before consuming approval, including any separate-account password prompt.
                if ($Decision -eq 'approved' -and !$runner) {
                    Write-SigningEvent 'Starting the local GitHub Actions runner for this release.'
                    try {
                        $progressState.channel = New-SigningProgressChannel
                        $selected | Add-Member -NotePropertyName ProgressChannelName -NotePropertyValue $progressState.channel.Name
                    } catch { Write-SigningEvent 'Local signing updates unavailable. Watching GitHub stages.' }
                    $runner = & $RunnerFactory $selected
                    if (!$runner -or $runner.HasExited) { throw "The signing runner could not start for $label." }
                }
                Write-SigningEvent "Sending the $($selected.Batch) review to GitHub."
                Submit-SigningGate -Item $selected -Decision $Decision
                if ($Decision -eq 'rejected') {
                    Write-SigningEvent "Rejected $label. $($selected.Url)"
                    return
                }
                $null = $seen.Add($gate.Batch)
                # A selection resumed at the installer cannot claim its approval started the entire attempt.
                if (!$progressState.approvedAt -and ($gate.Batch -ceq 'app' -or $run.FirstApprovalIsSetup -eq $true)) {
                    $progressState.approvedAt = [DateTimeOffset]::UtcNow
                }
                Send-SigningProgress $progressState $selected dispatch
                $files = $selected.Project.batches[$selected.Batch] -join ', '
                Write-SigningEvent "Approved $files for $label. Waiting for GitHub to dispatch and validate the signing request."
                $lastPrivateMessage = ''
            } elseif (-not $verified -and -not $retried -and -not $runner -and -not $gate) {
                throw "This release is no longer waiting for your approval. Refresh Waiting."
            }
            if ($run.Stage -and $lastStage -ne $run.Stage) {
                $lastStage = $run.Stage
                $message = switch -Regex ($lastStage) {
                    '^package$' { 'GitHub is packaging the installer.'; break }
                    '^verify$' { 'GitHub is verifying the finished release.'; break }
                    '^sign-(app|setup) / request$' { "GitHub is processing the $($Matches[1]) signing request."; break }
                    default { 'GitHub is running the release workflow.' }
                }
                Write-SigningEvent $message $run.StageAt
            }
            $releasePhase = $run.ReleasePhase
            if ($Decision -ceq 'approved' -and $releasePhase -cin 'package','verify','publish') {
                Send-SigningProgress $progressState $selected $releasePhase ($run.ReleasePhaseAt ?? $run.StageAt)
            }
            if ($runner -and $run.PrivateRunId -and $seen.Contains($selected.Batch)) {
                try {
                    $progress = Get-PrivateSigningProgress -RunId $run.PrivateRunId
                    Read-LocalSigningProgress $progressState $selected
                    Send-SigningProgress $progressState $selected $progress.Phase $progress.EventAt
                    if ($progress.Message -cne $lastPrivateMessage) {
                        Write-SigningEvent $progress.Message $progress.EventAt
                        $lastPrivateMessage = $progress.Message
                    }
                } catch {
                    # Private status is optional. The public workflow remains authoritative for approvals and completion.
                    if ($lastPrivateMessage -cne 'unavailable') { Write-SigningEvent 'Private job status unavailable. Continuing to watch the public workflow.' }
                    $lastPrivateMessage = 'unavailable'
                }
            }
            if ($ProgressSink -and $runner -and $run.VerificationConclusion -and $run.VerificationConclusion -cne 'skipped') {
                # Hardware work is over. A tag may still be publishing, so release the runner and watch the run's final result.
                Read-LocalSigningProgress $progressState $selected
                Stop-SelectedSigningRunner $runner
                $runner = $null
                $verified = $true
            }
            if ($progressState.channel -and $runner) {
                # Surface the local dialog promptly without increasing the GitHub API polling rate.
                for ($i = 0; $i -lt 48; $i++) {
                    Read-LocalSigningProgress $progressState $selected
                    Start-Sleep -Milliseconds 250
                }
            } else { Start-Sleep -Seconds 12 }
        }
    } finally {
        try { if ($runner) { Stop-SelectedSigningRunner $runner } }
        finally {
            if ($progressState.channel) {
                # A final native error can arrive between the last poll and an unexpected listener exit.
                try { Read-LocalSigningProgress $progressState $selected }
                catch { Write-Verbose 'The final local signing update was unavailable.' }
                finally { $progressState.channel.View.Dispose(); $progressState.channel.Map.Dispose() }
            }
        }
    }
}

function Start-SigningConsole([object[]]$Projects, [string]$RunnerDirectory, [scriptblock]$RunnerFactory,
    [string]$TraceDirectory = (Join-Path (Get-SigningHost).Root logs)) {
    if (-not $RunnerFactory) {
        $RunnerFactory = { param($item) Start-SelectedSigningRunner -RunnerDirectory $RunnerDirectory -Item $item }
    }
    $consoleTrace = @{ Path = $null }
    if ($TraceDirectory) {
        try {
            $directory = [IO.Directory]::CreateDirectory($TraceDirectory)
            $consoleTrace.Path = Join-Path $directory.FullName ("worker-{0:yyyyMMdd-HHmmss-fff}-{1}.log" -f [DateTimeOffset]::UtcNow, $PID)
            Write-SigningEvent "Saving the console trace to $($consoleTrace.Path)"
        } catch { Write-Warning 'Cannot create the local console trace. Continuing in this terminal.' }
    }
    $previous = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $openList = $false
    $lastError = ''
    $listeningCount = -1
    while ($true) {
        try {
            $items = @(Get-SigningWaiting -Projects $Projects | Sort-Object CreatedAt, Repository, RunId)
            $lastError = ''
        } catch {
            if ($lastError -ne $_.Exception.Message) {
                $lastError = $_.Exception.Message
                Write-SigningEvent 'Cannot refresh Waiting. Retrying automatically. Press W to try now, or Ctrl+C to stop.'
                Write-Warning $lastError
            }
            $listeningCount = -1
            $openList = (Wait-SigningConsoleKey) -or $openList
            continue
        }
        $current = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($item in $items) {
            $key = "$($item.Repository)/$($item.RunId)"
            $null = $current.Add($key)
            if (-not $previous.Contains($key)) { $openList = $true }
        }
        $previous = $current
        if ($openList) {
            $choice = Read-SigningChoice $items
            if ($choice) {
                try { Invoke-SigningSelection -Item $choice.Item -Decision $choice.Decision -RunnerFactory $RunnerFactory }
                catch {
                    Write-SigningEvent "The selection for $(Get-SigningRowLabel $choice.Item) stopped. $($choice.Item.Url)"
                    Write-Warning $_.Exception.Message
                }
                $previous.Clear()
                $openList = $false
                $listeningCount = -1
                continue
            }
            $listeningCount = -1
        }
        if ($listeningCount -ne $items.Count) {
            Write-SigningEvent "Listening for signing requests. [W] Waiting ($($items.Count)) · Ctrl+C to stop."
            $listeningCount = $items.Count
        }
        $openList = Wait-SigningConsoleKey
    }
}
