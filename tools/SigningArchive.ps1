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
        updatedAt=$Run.updated_at; submittedAt=$State.submittedAt; waitingSince=$gates[0].created_at
        reference=$Run.head_branch; sha=$Run.head_sha; status=$status; failedStep=$failedStep
    }
}

function Write-SigningArchive($Projects, [int]$Days, [int]$Records, $Known, [string]$PolicyRevision, [string[]]$Skipped = @()) {
    $cutoff = [DateTimeOffset]::UtcNow.AddDays(-$Days)
    # A rerun can start up to 30 days after creation; an attempt can take up to 35 days including approvals.
    $created = $cutoff.AddDays(-65).ToString('yyyy-MM-dd')
    $runs = [Collections.Generic.List[object]]::new()
    $rows = @{}
    $inspected = [Collections.Generic.HashSet[string]]::new([string[]]@($Skipped | Where-Object { $_ }), [StringComparer]::Ordinal)
    $partial = [Collections.Generic.List[string]]::new()
    foreach ($existing in $Known) {
        if ($existing.repository -cin $Projects.repository -and $existing.updatedAt -and [DateTimeOffset]$existing.updatedAt -ge $cutoff) {
            $rows["$($existing.repository)#$($existing.runId)#$($existing.attempt)"] = @{
                when=[DateTimeOffset]$existing.updatedAt; entry=$null
            }
        }
    }
    foreach ($project in $Projects) {
        $path = "repos/$($project.repository)/actions/workflows/$($project.workflow)/runs"
        foreach ($event in 'workflow_dispatch','push') {
            $query = "event=$event&created=%3E%3D$created&per_page=100"
            if ($event -ceq 'workflow_dispatch') { $query += '&branch=main' }
            try {
                # GitHub limits filtered workflow searches to 1,000 results for each query.
                for ($page = 1; $page -le 10; $page++) {
                    $result = Read-GitHub "${path}?${query}&page=$page"
                    foreach ($run in $result.workflow_runs) {
                        if ((Test-QueueSource $run $project) -and $run.event -ceq $event -and $run.id -gt 0 -and
                            $run.run_attempt -gt 0 -and $run.run_number -gt 0 -and $run.updated_at -and [DateTimeOffset]$run.updated_at -ge $cutoff) {
                            $runs.Add(@{ run=$run; project=$project; when=[DateTimeOffset]$run.updated_at })
                        }
                    }
                    if ($result.workflow_runs.Count -lt 100) { break }
                    if ($page -eq 10) { $partial.Add("$($project.repository) reached GitHub's 1,000-run search limit for $event."); break }
                    if ($result.total_count -and $page * 100 -ge $result.total_count) { break }
                }
            } catch { $partial.Add("$($project.repository) history lookup failed. $($_.Exception.Message)"); break }
        }
    }
    # Cache hits require no detail requests. Cap cold/large refreshes to protect the operator's API quota.
    $state = @{ budget=[Math]::Clamp(3 * $Records + 20, 50, 400) }
    :candidates foreach ($candidate in ($runs | Sort-Object { $_.when } -Descending)) {
        $latest = $candidate.run
        $state.submittedAt = $latest.created_at
        $project = $candidate.project
        $base = "repos/$($project.repository)/actions/runs/$($latest.id)"
        if ($rows.Count -ge $Records) {
            $floor = ($rows.Values.when | Sort-Object -Descending)[$Records - 1]
            if ($candidate.when -lt $floor) { break }
        } else { $floor = $cutoff }
        for ($attempt = [int]$latest.run_attempt; $attempt -ge 1; $attempt--) {
            $key = "$($project.repository)#$($latest.id)#$attempt"
            $skipKey = "${PolicyRevision}:$key"
            if ($rows.ContainsKey($key) -or $inspected.Contains($skipKey)) { continue }
            try {
                if ($attempt -eq $latest.run_attempt) { $run = $latest }
                else {
                    $run = Read-ArchiveDetail "$base/attempts/$attempt" $state
                    if ($run.id -ne $latest.id -or $run.run_attempt -ne $attempt -or $run.head_sha -cne $latest.head_sha -or
                        $run.head_branch -cne $latest.head_branch -or !(Test-QueueSource $run $project)) { continue }
                }
                if ($run.status -cne 'completed' -or !$run.conclusion) { continue }
                $when = [DateTimeOffset]$run.updated_at
                if ($when -lt $cutoff -or $when -lt $floor) { break }
                $row = Get-ArchiveEntry $project $run $latest.run_attempt $base $state
                if ($row) { $rows[$key] = @{ when=$when; entry=$row } }
                elseif ($PolicyRevision) { Send-Record @{ type='archiveSkipped'; key=$skipKey } }
            } catch {
                if ($partial.Count -lt 5) { $partial.Add("$($project.repository) run $($latest.id), attempt ${attempt}. $($_.Exception.Message)") }
                if ($state.budget -le 0 -or $_.Exception.Message -match 'rate limit') { break candidates }
            }
        }
    }
    foreach ($hit in ($rows.Values | Sort-Object { $_.when } -Descending | Select-Object -First $Records)) {
        if ($hit.entry) { Send-Record $hit.entry }
    }
    if ($partial.Count) { throw ("Archive refresh was partial. " + ($partial -join ' ')) }
}
