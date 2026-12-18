#requires -Version 7.6
# Read-only history uses the source workflow's own attempt and job records. Artifacts may have expired.
function Read-ArchiveDetail([string]$Endpoint, $State) {
    if ($State.budget -le 0) { throw 'The GitHub history request budget was reached. Retained results can be reused on the next refresh.' }
    $State.budget--
    Read-GitHub $Endpoint
}

function Get-ArchiveJobs([string]$Base, $Run, $State) {
    for ($page = 1; $page -le 10; $page++) {
        $response = Read-ArchiveDetail "$Base/attempts/$($Run.run_attempt)/jobs?per_page=100&page=$page" $State
        $response.jobs | Where-Object { $_.run_id -eq $Run.id -and $_.run_attempt -eq $Run.run_attempt }
        if ($response.jobs.Count -lt 100 -or ($response.total_count -and $page * 100 -ge $response.total_count)) { return }
    }
    throw 'The signing workflow attempt has more than 1,000 jobs. Open its GitHub run to inspect the remaining jobs.'
}

function Get-ArchiveGates($Project, $Run, $Jobs) {
    foreach ($batch in $Project.batches.Keys) {
        $producerName = if ($batch -ceq 'app') { 'build' } else { 'package' }
        $producer = @($Jobs | Where-Object { $_.name -ceq $producerName -and $_.conclusion -ceq 'success' })
        $recorded = $producer.Count -eq 1 -and ($producer[0].steps | Where-Object {
            $_.name -cmatch '^Record signing input [1-9][0-9]*$' -and $_.conclusion -ceq 'success'
        })
        $Jobs | Where-Object {
            $_.name -cin "sign-$batch / request","sign-$batch" -and $_.status -ceq 'completed' -and
            $_.conclusion -and $_.conclusion -cne 'skipped' -and ($recorded -or (
                # A rerun of failed jobs may omit an unchanged producer. Require actual execution of the release bridge.
                !$producer.Count -and $Run.run_attempt -gt 1 -and $_.name -ceq "sign-$batch / request" -and
                ($_.steps | Where-Object { $_.name -cin 'Authorize the private signing request','Request signing' -and
                    $_.started_at -and $_.conclusion -cin 'success','failure','cancelled','timed_out' })
            ))
        }
    }
}

function Get-ArchiveEntry($Project, $Run, [int]$LatestAttempt, [string]$Base, $State) {
    $jobs = @(Get-ArchiveJobs $Base $Run $State)
    $gates = @(Get-ArchiveGates $Project $Run $jobs | Sort-Object created_at)
    if (!$gates.Count) { return }
    $status = $Run.conclusion
    $failedStep = $null
    if ($status -cne 'success') {
        $badJobs = @($jobs | Where-Object { $_.conclusion -cnotin 'success','skipped','neutral' } | Sort-Object completed_at)
        foreach ($job in $badJobs) {
            $step = $job.steps | Where-Object { $_.conclusion -cin 'failure','timed_out','action_required','cancelled' } | Select-Object -First 1
            if ($step) { $failedStep = "$($job.name) / $($step.name)"; break }
        }
        if (!$failedStep -and $badJobs.Count) { $failedStep = $badJobs[0].name }
        # GitHub's approvals endpoint spans ALL attempts. A worker rejection has an attempt-bound comment.
        # An unlabelled web rejection is conclusive only when the run has had one attempt.
        $gatedFailure = $gates | Where-Object {
            $_.conclusion -cin 'failure','cancelled','action_required' -and
            !($_.steps | Where-Object { $_.started_at -and $_.conclusion -cne 'skipped' })
        }
        if ($gatedFailure) {
            $reviews = @(Read-ArchiveDetail "$Base/approvals" $State)
            foreach ($review in $reviews) {
                if ($review.state -ine 'rejected' -or $Project.environment -cnotin @($review.environments.name)) { continue }
                $matched = $LatestAttempt -eq 1
                foreach ($batch in $Project.batches.Keys) {
                    if ($review.comment -ceq "Attended worker rejected $batch signing for $($Run.head_sha) (attempt $($Run.run_attempt)).") { $matched = $true }
                }
                if ($matched) { $status = 'rejected'; $failedStep = "$($Project.environment) environment review"; break }
            }
        }
    }
    $label = if ($Run.head_branch -ceq 'main') { 'rehearsal on main' } else { $Run.head_branch }
    @{
        type='archived'; repository=$Project.repository; runId=[long]$Run.id; attempt=[int]$Run.run_attempt; number=[long]$Run.run_number
        title="$($Project.displayName) #$($Run.run_number) · $label · $($Run.head_sha.Substring(0,7))"
        url="https://github.com/$($Project.repository)/actions/runs/$($Run.id)/attempts/$($Run.run_attempt)"
        updatedAt=$Run.updated_at; finishedAt=$Run.updated_at; submittedAt=$State.submittedAt; waitingSince=$gates[0].created_at
        reference=$Run.head_branch; sha=$Run.head_sha; status=$status; failedStep=$failedStep
    }
}

# Keep all recent attempts plus the newest configured count across the allowlisted sources.
function Get-ArchiveFloor($Rows, $Cutoff, [int]$Records) {
    if ($Rows.Count -lt $Records) { return [DateTimeOffset]::MinValue }
    $rank = ($Rows.Values.when | Sort-Object -Descending)[$Records - 1]
    if ($rank -lt $Cutoff) { return $rank }
    return $Cutoff
}

function Write-SigningArchive($Projects, [int]$Days, [int]$Records, $Known, [string]$PolicyRevision, [string[]]$Skipped = @(), $PageHints = $null, [switch]$UseLocalArchive, [string]$ArchiveFile) {
    $cutoff = [DateTimeOffset]::UtcNow.AddDays(-$Days)
    $runs = [Collections.Generic.List[object]]::new()
    $rows = @{}
    $inspected = [Collections.Generic.HashSet[string]]::new([string[]]@($Skipped | Where-Object { $_ }), [StringComparer]::Ordinal)
    $partial = [Collections.Generic.List[string]]::new()
    if ($UseLocalArchive) {
        # Read the atomic local snapshot directly. Large retained histories never traverse the child process input pipe.
        $index = if ($ArchiveFile) { $ArchiveFile } else { Join-Path $env:LOCALAPPDATA 'SignBouncer/archive.json' }
        if (Test-Path -LiteralPath $index -PathType Leaf) {
            $stream = [IO.File]::Open($index, 'Open', 'Read', [IO.FileShare]'ReadWrite,Delete')
            try {
                $doc = [Text.Json.JsonDocument]::Parse($stream)
                try {
                    foreach ($e in $doc.RootElement.GetProperty('entries').EnumerateArray()) {
                        $number = [Text.Json.JsonElement]::new()
                        if (!$e.TryGetProperty('number', [ref]$number) -or $number.ValueKind -ne 'Number') { continue }
                        $finish = [Text.Json.JsonElement]::new()
                        if (!$e.TryGetProperty('finishedAt', [ref]$finish) -or $finish.ValueKind -ne 'String') { continue }
                        $repo = $e.GetProperty('repository').GetString()
                        if ($repo -cnotin $Projects.repository) { continue }
                        $id = $e.GetProperty('runId').GetUInt64()
                        $attempt = $e.GetProperty('attempt').GetUInt32()
                        $rows["${repo}#${id}#$attempt"] = @{when=$e.GetProperty('updatedAt').GetDateTimeOffset(); entry=$null}
                    }
                } finally { $doc.Dispose() }
            } finally { $stream.Dispose() }
        }
    }
    foreach ($existing in $Known) {
        if ($existing.repository -cin $Projects.repository -and $existing.updatedAt) {
            $rows["$($existing.repository)#$($existing.runId)#$($existing.attempt)"] = @{
                when=[DateTimeOffset]$existing.updatedAt; entry=$null
            }
        }
    }
    $floor = Get-ArchiveFloor $rows $cutoff $Records
    $cursors = @{}
    foreach ($project in $Projects) {
        $path = "repos/$($project.repository)/actions/workflows/$($project.workflow)/runs"
        $key = "${PolicyRevision}:$($project.repository)/$($project.workflow):${Days}:$Records"
        $page = 1
        $resume = if ($PageHints -and $PageHints[$key]) { [Math]::Max(2,[int]$PageHints[$key]) } else { 2 }
        # Always inspect the newest page. Rotate through older pages so busy repositories can exceed
        # 1,000 runs without a filtered GitHub search. Prior attempts may end as late as creation + 65 days.
        try {
            for ($n = 0; $n -lt 4; $n++) {
                $result = Read-GitHub "${path}?per_page=100&page=$page"
                foreach ($run in $result.workflow_runs) {
                    if ((Test-QueueSource $run $project) -and $run.id -gt 0 -and $run.run_attempt -gt 0 -and
                        $run.run_number -gt 0 -and $run.updated_at -and [DateTimeOffset]$run.updated_at -ge $floor) {
                        $runs.Add(@{run=$run; project=$project; when=[DateTimeOffset]$run.updated_at; key=$key})
                    }
                }
                $last = $result.workflow_runs | Select-Object -Last 1
                if ($result.workflow_runs.Count -lt 100 -or ($result.total_count -and $page * 100 -ge $result.total_count) -or
                    ($last.created_at -and ([DateTimeOffset]$last.created_at).AddDays(65) -lt $floor)) {
                    $cursors[$key] = 2
                    break
                }
                $page = if ($page -eq 1) { $resume } else { $page + 1 }
                $cursors[$key] = $page
            }
        } catch { $partial.Add("$($project.repository) history lookup failed. $($_.Exception.Message)") }
    }
    # Both page scans and expensive attempt/job requests have a per-refresh budget. Cached terminal
    # rows and prior negative qualifications let the next refresh advance after a cold or interrupted scan.
    $state = @{budget=[Math]::Clamp(3 * $Records + 20, 50, 400)}
    $exhausted = $false
    foreach ($candidate in ($runs | Sort-Object { $_.when } -Descending)) {
        $latest = $candidate.run
        $project = $candidate.project
        $state.submittedAt = $latest.created_at
        $base = "repos/$($project.repository)/actions/runs/$($latest.id)"
        if ($candidate.when -lt $floor) { break }
        for ($attempt = [int]$latest.run_attempt; $attempt -ge 1; $attempt--) {
            $key = "$($project.repository)#$($latest.id)#$attempt"
            $skipKey = "${PolicyRevision}:$key"
            if ($rows.ContainsKey($key) -or $inspected.Contains($skipKey)) { continue }
            if ($exhausted) { $cursors.Remove($candidate.key); break }
            try {
                if ($attempt -eq $latest.run_attempt) { $run = $latest }
                else {
                    $run = Read-ArchiveDetail "$base/attempts/$attempt" $state
                    if ($run.id -ne $latest.id -or $run.run_attempt -ne $attempt -or $run.head_sha -cne $latest.head_sha -or
                        $run.head_branch -cne $latest.head_branch -or !(Test-QueueSource $run $project)) { continue }
                }
                if ($run.status -cne 'completed' -or !$run.conclusion) { continue }
                $when = [DateTimeOffset]$run.updated_at
                if ($when -lt $floor) { break }
                $row = Get-ArchiveEntry $project $run $latest.run_attempt $base $state
                if ($row) {
                    $rows[$key] = @{when=$when; entry=$row}
                    if ($floor -lt $cutoff -and $rows.Count -ge $Records) { $floor = Get-ArchiveFloor $rows $cutoff $Records }
                } elseif ($PolicyRevision) {
                    $null = $inspected.Add($skipKey)
                    Send-Record @{type='archiveSkipped'; key=$skipKey}
                }
            } catch {
                if ($partial.Count -lt 5) { $partial.Add("$($project.repository) run $($latest.id), attempt ${attempt}. $($_.Exception.Message)") }
                if ($state.budget -le 0 -or $_.Exception.Message -match 'rate limit') {
                    $exhausted = $true
                    $cursors.Remove($candidate.key)
                    break
                }
            }
        }
    }
    foreach ($hit in $rows.Values) {
        if ($hit.entry -and $hit.when -ge $floor) { Send-Record $hit.entry }
    }
    if ($null -ne $PageHints) {
        foreach ($key in $cursors.Keys) {
            Send-Record @{type='archivePage'; key=$key; page=$cursors[$key]}
            if ($cursors[$key] -gt 2 -and !$partial.Count) { $partial.Add('Older workflow pages will be checked on the next refresh.') }
        }
    }
    if ($partial.Count) { throw ("Archive refresh was partial. " + ($partial -join ' ')) }
}
