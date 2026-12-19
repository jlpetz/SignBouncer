#requires -Version 7.6
. "$PSScriptRoot/SigningHost.ps1"

# Use the operator's existing github.com CLI login. Discovery is read-only.
function Invoke-QueueGitHub([string]$Path, [string]$Method = 'GET', [hashtable]$Data) {
    $PSNativeCommandUseErrorActionPreference = $false # Classify the gh exit code even in an operator shell that throws on it.
    $gh = (Get-Command gh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1).Source
    if (!$gh) {
        $failure = [InvalidOperationException]::new('GitHub CLI is unavailable. Reopen SignBouncer with gh.exe on PATH.')
        $failure.Data['SignBouncerLoginUnavailable'] = $true
        throw $failure
    }
    $arguments = @('api', '--hostname', 'github.com', '--method', $Method, $Path)
    $output = if ($Data) {
        $Data | ConvertTo-Json -Compress -Depth 6 | & $gh @arguments --input - 2>&1
    } else {
        & $gh @arguments 2>&1
    }
    if ($LASTEXITCODE -ne 0) {
        # gh exits with 4 when login is required. An expired login can instead reach the API and receive HTTP 401.
        if ($LASTEXITCODE -eq 4 -or ($output -match '^gh: [^\r\n]*\(HTTP 401\)\s*$')) {
            $failure = [InvalidOperationException]::new('GitHub CLI login for github.com is unavailable. Sign in again with gh auth login.')
            $failure.Data['SignBouncerLoginUnavailable'] = $true
            throw $failure
        }
        throw "GitHub $Method $Path failed: $($output -join ' ')"
    }
    if ($output) { ($output -join "`n") | ConvertFrom-Json -DateKind String }
}

# The state branch has only this JSON file. Its tip is read via the private repository's Contents permission.
# Its first commit has no parents, so it cannot inherit workflows from main. Fast-forward-only reference updates
# serialize competing writers, including two operators bootstrapping the branch at the same time.
function Get-QueueDismissals {
    $repo = (Get-SigningHost).Coordinator
    $branch = 'refs/heads/signbouncer-state'
    $refs = @(Invoke-QueueGitHub "repos/$repo/git/matching-refs/heads/signbouncer-state" | Where-Object ref -CEQ $branch)
    $records = @{}
    $state = @{ Repo=$repo; Head=$null; Records=$records; Days=90; Limit=120 }
    if (!$refs.Count) { return $state }
    if ($refs.Count -ne 1 -or $refs[0].object.type -cne 'commit' -or $refs[0].object.sha -cnotmatch '\A[a-f0-9]{40}\z') {
        throw "Unexpected private queue state. Inspect $branch in $repo."
    }
    $state.Head = $refs[0].object.sha
    $tree = Invoke-QueueGitHub "repos/$repo/git/trees/$($state.Head)"
    $file = @($tree.tree)
    if ($tree.truncated -or $file.Count -ne 1 -or $file[0].type -cne 'blob' -or $file[0].mode -cne '100644' -or
        $file[0].path -cne 'dismissals.json' -or $file[0].sha -cnotmatch '\A[a-f0-9]{40}\z') {
        throw "The signbouncer-state branch in $repo must contain only dismissals.json. Review this branch before using the queue."
    }
    $blob = Invoke-QueueGitHub "repos/$repo/git/blobs/$($file[0].sha)"
    if ($blob.encoding -cne 'base64' -or $blob.sha -cne $file[0].sha) { throw 'Invalid shared dismissal file.' }
    $doc = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($blob.content)) | ConvertFrom-Json -AsHashtable -DateKind String
    if ($doc.version -notin 1,2 -or $doc.entries -isnot [array]) { throw 'Unsupported shared dismissal file. Update the coordinator checkout.' }
    if ($doc.version -eq 2) {
        Assert-QueueRetention $doc.days $doc.records
        $state.Days = [int]$doc.days
        $state.Limit = [int]$doc.records
    }
    foreach ($entry in $doc.entries) {
        if ($entry.repository -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9][A-Za-z0-9_.-]*\z' -or
            $entry.runId -notmatch '\A[1-9][0-9]{0,18}\z' -or $entry.attempt -notmatch '\A[1-9][0-9]{0,9}\z' -or !$entry.createdAt) {
            throw 'Invalid identity in the shared dismissal file.'
        }
        $records["$($entry.repository)#$($entry.runId)#$($entry.attempt)"] = $entry
    }
    Limit-QueueDismissals $state
    return $state
}

function Assert-QueueRetention($Days, $Records) {
    if ("$Days" -notmatch '\A[1-9][0-9]{0,3}\z' -or "$Records" -notmatch '\A[1-9][0-9]{0,3}\z' -or
        [int]$Days -lt 31 -or [int]$Days -gt 3650 -or [int]$Records -lt 1 -or [int]$Records -gt 1000) {
        throw 'Use 31–3650 days and 1–1000 records for archive and dismissal retention.'
    }
}

function Limit-QueueDismissals($State) {
    $now = [DateTimeOffset]::UtcNow
    $cutoff = $now.AddDays(-$State.Days)
    # Retain every mark inside the time window AND at least the newest N marks, even on a quiet coordinator.
    # Version 1 did not store the dismissal time, so it uses the original submission date.
    $keys = @($State.Records.Keys | Sort-Object @{ Expression = { [DateTimeOffset]($State.Records[$_].dismissedAt ?? $State.Records[$_].createdAt) }; Descending=$true }, { $_ })
    $kept = 0
    foreach ($key in $keys) {
        $entry = $State.Records[$key]
        $when = [DateTimeOffset]($entry.dismissedAt ?? $entry.createdAt)
        if ($when -lt $cutoff -and $kept -ge $State.Limit) {
            $State.Records.Remove($key)
        } else { $kept++ }
    }
}

function Publish-QueueState($State, [string]$Message) {
    Limit-QueueDismissals $State
    $json = @{ version=2; days=$State.Days; records=$State.Limit
        entries=@($State.Records.Keys | Sort-Object | ForEach-Object { $State.Records[$_] }) } | ConvertTo-Json -Depth 4 -Compress
    $api = "repos/$($State.Repo)/git"
    $tree = Invoke-QueueGitHub "$api/trees" 'POST' @{ tree = @(@{path='dismissals.json'; mode='100644'; type='blob'; content=$json}) }
    if ($tree.sha -cnotmatch '\A[a-f0-9]{40}\z') { throw 'GitHub did not confirm the queue state tree.' }
    $commit = Invoke-QueueGitHub "$api/commits" 'POST' @{ tree=$tree.sha; parents=@($State.Head | Where-Object { $_ }); message=$Message }
    if ($commit.sha -cnotmatch '\A[a-f0-9]{40}\z') { throw 'GitHub did not confirm the queue state commit.' }
    try {
        if ($State.Head) {
            $null = Invoke-QueueGitHub "$api/refs/heads/signbouncer-state" 'PATCH' @{sha=$commit.sha; force=$false}
        } else {
            $null = Invoke-QueueGitHub "$api/refs" 'POST' @{ref='refs/heads/signbouncer-state'; sha=$commit.sha}
        }
    } catch {
        $latest = Get-QueueDismissals
        if ($latest.Head -ceq $State.Head) {
            throw "Could not save the shared queue state. Check private Contents write access and rules for signbouncer-state. $($_.Exception.Message)"
        }
        return $latest
    }
}

function Set-QueueRetention([int]$Days, [int]$Records, [int]$ExpectedDays, [int]$ExpectedRecords) {
    Assert-QueueRetention $Days $Records
    Assert-QueueRetention $ExpectedDays $ExpectedRecords
    $state = Get-QueueDismissals
    for ($try = 0; $try -lt 4; $try++) {
        if ($state.Days -eq $Days -and $state.Limit -eq $Records) { return }
        if ($ExpectedDays -ne $state.Days -or $ExpectedRecords -ne $state.Limit) { throw 'Another operator changed retention. Refresh Waiting to reload the shared settings.' }
        $state.Days = $Days; $state.Limit = $Records
        $state = Publish-QueueState $state "Set signing queue retention to $Days days and $Records attempts"
        if (!$state) { return }
    }
    throw 'Shared queue settings are busy. Refresh Waiting and try again.'
}

function Hide-FailedSigningQueueItem($Projects, [string]$Repository, [long]$RunId, [int]$Attempt) {
    $key = "$Repository#$RunId#$Attempt"
    $state = Get-QueueDismissals
    for ($try = 0; $try -lt 4; $try++) {
        # Check the actual failed bridge and original retained input on the currently selected attempt.
        $item = Get-SelectedQueueItem $Projects $Repository $RunId $Attempt -IncludeSetupFailures -IncludeDismissed
        if ($item.Kind -cnotin 'Retry','SetupFailure') { throw 'Only failed signing attempts can be dismissed.' }
        if ($state.Records.ContainsKey($key)) { return }
        $state.Records[$key] = [ordered]@{ repository=$Repository; runId=$RunId; attempt=$Attempt; createdAt=($item.CreatedAt.ToUniversalTime().ToString('o'))
            dismissedAt=([DateTimeOffset]::UtcNow.ToString('o')) }
        $state = Publish-QueueState $state "Dismiss $Repository run $RunId attempt $Attempt from Waiting"
        if (!$state) { return }
    }
    throw 'Another operator is updating the shared dismissal list. Refresh Waiting and try again.'
}

function Get-QueuePages([string]$Path, [string]$Property) {
    for ($page = 1; ; $page++) {
        $result = Invoke-QueueGitHub "${Path}?per_page=100&page=$page"
        $items = if ($Property) { $result.$Property } else { $result }
        $items
        if (@($items | Where-Object { $null -ne $_ }).Count -lt 100) { break }
    }
}

function Test-QueueSource($Run, $Project) {
    if ($Run.repository.full_name -cne $Project.repository -or $Run.head_repository.full_name -cne $Project.repository -or
        $Run.path -cne ".github/workflows/$($Project.workflow)" -or $Run.head_sha -cnotmatch '^[a-f0-9]{40}$') { return $false }
    return ($Run.event -ceq 'workflow_dispatch' -and $Run.head_branch -ceq 'main') -or
        ($Run.event -ceq 'push' -and $Run.head_branch -cmatch '^v[0-9]+\.[0-9]+\.[0-9]+(?:[-+][A-Za-z0-9.+-]+)?$')
}

function Get-SigningQueueRun($Item, [switch]$IncludeStage) {
    $run = Invoke-QueueGitHub "repos/$($Item.Project.repository)/actions/runs/$([long]$Item.RunId)"
    if (!(Test-QueueSource $run $Item.Project) -or $run.id -ne $Item.RunId -or $run.head_sha -cne $Item.Sha -or
        $run.head_branch -cne $Item.Ref) { throw 'The release no longer matches the selection. Refresh Waiting.' }
    if ($IncludeStage) {
        $jobs = @(Get-QueueJobs $Item.Project $run)
        # For an installer-only retry, GitHub may include a carry-over app job from the preceding attempt.
        # A missing app row on attempt 1 is ambiguous; never shorten the elapsed time for an unobserved app approval.
        $appJobs = @($jobs | Where-Object { $_.name -cin 'sign-app / request','sign-app' })
        $firstApprovalIsSetup = 'app' -cnotin $Item.Project.batches.Keys
        if ($run.run_attempt -gt 1 -and $run.run_started_at) {
            $firstApprovalIsSetup = !($appJobs | Where-Object {
                !$_.completed_at -or [DateTimeOffset]$_.completed_at -ge [DateTimeOffset]$run.run_started_at
            })
        }
        $run | Add-Member -NotePropertyName FirstApprovalIsSetup -NotePropertyValue $firstApprovalIsSetup -Force
        $active = @($jobs | Where-Object { $_.status -in 'in_progress','waiting','pending','queued' })
        $run | Add-Member -NotePropertyName Stage -NotePropertyValue ($active.name -join ', ') -Force
        # A project may run independent jobs alongside packaging or publication. Only expose the known milestone.
        $releasePhase = $active | Where-Object { $_.status -ceq 'in_progress' -and $_.name -cin 'package','verify','publish' } |
            Select-Object -First 1
        if ($releasePhase) {
            $run | Add-Member -NotePropertyName ReleasePhase -NotePropertyValue $releasePhase.name -Force
            $run | Add-Member -NotePropertyName ReleasePhaseAt -NotePropertyValue $releasePhase.started_at -Force
        }
        if ($active.Count -eq 1) {
            $job = $active[0]
            $at = if ($job.status -eq 'in_progress') { $job.started_at } else { $job.created_at }
            $run | Add-Member -NotePropertyName StageAt -NotePropertyValue $at -Force
        }
        $bridge = $active | Where-Object name -CEQ "sign-$($Item.Batch) / request"
        $finished = @($jobs | Where-Object { $_.name -ceq "sign-$($Item.Batch) / request" -and $_.status -ceq 'completed' })
        if (!$bridge -and $finished.Count -eq 1 -and $run.run_attempt -eq $Item.Attempt -and
            (!$run.run_started_at -or [DateTimeOffset]$finished[0].completed_at -ge [DateTimeOffset]$run.run_started_at)) {
            $run | Add-Member -NotePropertyName BridgeConclusion -NotePropertyValue $finished[0].conclusion -Force
        }
        # The public bridge names its wait step with the exact private run ID returned by GitHub at dispatch.
        $step = $bridge.steps | Where-Object { $_.name -cmatch '^Wait for this exact signing run [1-9][0-9]{0,18}$' } | Select-Object -First 1
        if ($step) { $run | Add-Member -NotePropertyName PrivateRunId -NotePropertyValue ($step.name.Split(' ')[-1]) -Force }
        $verify = $jobs | Where-Object { $_.name -ceq 'verify' -and $_.status -ceq 'completed' }
        $run | Add-Member -NotePropertyName VerificationConclusion -NotePropertyValue $verify.conclusion -Force
        $run | Add-Member -NotePropertyName VerifiedAt -NotePropertyValue $verify.completed_at -Force
        if ($run.conclusion -eq 'failure') {
            $failed = $jobs | Where-Object { $_.conclusion -eq 'failure' } | Sort-Object completed_at | Select-Object -First 1
            if ($failed.id) {
                $url = "https://github.com/$($Item.Repository)/actions/runs/$([long]$Item.RunId)/job/$([long]$failed.id)"
                $run | Add-Member -NotePropertyName FailedJobUrl -NotePropertyValue $url -Force
            }
        }
    }
    return $run
}

# Progress is informational. The public bridge and private signer independently enforce the selected release identity.
function Get-PrivateSigningProgress([ValidatePattern('^[1-9][0-9]{0,18}$')][string]$RunId) {
    $path = "repos/$((Get-SigningHost).Coordinator)/actions/runs/$RunId/attempts/1/jobs"
    $jobs = @(Get-QueuePages $path 'jobs' | Where-Object { [string]$_.run_id -ceq $RunId -and $_.run_attempt -eq 1 })
    $intake = $jobs | Where-Object name -CEQ 'intake'
    $sign = $jobs | Where-Object name -CEQ 'sign'
    if ($sign.status -eq 'completed') {
        $phase = if ($sign.conclusion -ceq 'success') { 'return' }
        $message = "Worker job finished with $($sign.conclusion)."
        $at = $sign.completed_at
    } elseif ($sign.status -eq 'in_progress') {
        $operation = $sign.steps | Where-Object name -CEQ 'Recheck the request and sign'
        if ($operation.status -eq 'in_progress') {
            $phase = 'prepare'
            $message = 'Local signing step started. The worker checks the request and shows you the file list before using the key.'
            $at = $operation.started_at
        } elseif ($operation.status -eq 'completed') {
            $phase = if ($operation.conclusion -ceq 'success') { 'return' }
            $message = if ($operation.conclusion -eq 'success') { 'Signing finished. The worker is returning the result to GitHub.' }
                else { "The signing step ended with $($operation.conclusion)." }
            $at = $operation.completed_at
        } else {
            $phase = 'prepare'
            $message = 'This PC has the signing job and is preparing its inputs.'
            $at = $sign.started_at
        }
    } elseif ($intake.conclusion -eq 'success') {
        $phase = 'queued'
        $message = 'GitHub validated the request. Waiting for the signing job to reach this PC.'
        $at = $intake.completed_at
    } elseif ($intake.status -eq 'in_progress') {
        $phase = 'validate'
        $message = 'GitHub is validating the release and preparing the signing inputs.'
        $at = $intake.started_at
    } elseif ($intake.status -eq 'completed') {
        $phase = $null
        $message = "GitHub intake ended with $($intake.conclusion)."
        $at = $intake.completed_at
    } else {
        $phase = 'dispatch'
        $message = 'The private signing request was dispatched. Waiting for GitHub intake to start.'
        $at = $intake.created_at
    }
    [pscustomobject]@{ Message = $message; EventAt = $at; Phase = $phase; QueuedSince=$sign.created_at; AssignedRunner=[long]$sign.runner_id; JobStatus=$sign.status
        HardwareEnded = $sign.status -ceq 'completed'; HardwareComplete = $sign.status -ceq 'completed' -and $sign.conclusion -ceq 'success' }
}

function Get-QueueJobs($Project, $Run) {
    Get-QueuePages "repos/$($Project.repository)/actions/runs/$($Run.id)/attempts/$($Run.run_attempt)/jobs" 'jobs' |
        Where-Object { $_.run_id -eq $Run.id -and $_.run_attempt -eq $Run.run_attempt }
}

function Test-QueueRejection($Project, $Run) {
    $reviews = Invoke-QueueGitHub "repos/$($Project.repository)/actions/runs/$($Run.id)/approvals"
    foreach ($review in $reviews) {
        if ($review.state -ieq 'rejected' -and $Project.environment -cin @($review.environments.name)) { return $true }
    }
    return $false
}

function Find-QueueGate($Project, $Run, $Jobs) {
    $pending = @(Invoke-QueueGitHub "repos/$($Project.repository)/actions/runs/$($Run.id)/pending_deployments" |
        Where-Object { $_.environment.name -ceq $Project.environment -and $_.environment.id -gt 0 })
    if ($pending.Count -ne 1) { return }
    $requests = @(foreach ($batch in $Project.batches.Keys) {
        foreach ($job in $Jobs | Where-Object { $_.name -cin "sign-$batch / request","sign-$batch" -and $_.status -cne 'completed' }) {
            [pscustomobject]@{ Batch = $batch; WaitingSince = $job.created_at }
        }
    })
    if ($requests.Count -ne 1) { return }
    $artifact = Test-QueueSigningInput $Project $Run $Jobs $requests[0].Batch -ReturnArtifactId
    if (!$artifact) { return }
    $pending[0] | Add-Member -NotePropertyName ArtifactId -NotePropertyValue $artifact -Force
    $pending[0] | Add-Member -NotePropertyName Batch -NotePropertyValue $requests[0].Batch -Force
    $pending[0] | Add-Member -NotePropertyName WaitingSince -NotePropertyValue $requests[0].WaitingSince -Force
    return $pending[0]
}

function Get-SigningGate($Item) {
    $run = Get-SigningQueueRun $Item
    if ($run.run_attempt -ne $Item.Attempt -or $run.status -eq 'completed') { return }
    if (Test-QueueRejection $Item.Project $run) { throw 'This release was rejected.' }
    Find-QueueGate $Item.Project $run @(Get-QueueJobs $Item.Project $run)
}

function New-QueueItem($Project, $Run, [string]$Kind, [string]$Batch, $WaitingSince, [long]$JobId = 0) {
    [pscustomobject]@{
        Project = $Project
        Repository = $Project.repository
        RunId = [long]$Run.id
        Number = [long]$Run.run_number
        Attempt = [int]$Run.run_attempt
        Sha = $Run.head_sha
        Ref = $Run.head_branch
        CreatedAt = [DateTimeOffset]$Run.created_at
        WaitingSince = if ($WaitingSince) { [DateTimeOffset]$WaitingSince }
        Url = "https://github.com/$($Project.repository)/actions/runs/$($Run.id)"
        Kind = $Kind
        Batch = $Batch
        JobId = $JobId
    }
}

function Test-QueueSigningInput($Project, $Run, $Jobs, [string]$Batch, [switch]$ReturnArtifactId) {
    $producerName = if ($batch -ceq 'app') { 'build' } else { 'package' }
    $producer = @($Jobs | Where-Object { $_.name -ceq $producerName -and $_.conclusion -ceq 'success' })
    if ($producer.Count -ne 1) { return $false }
    $records = @($producer[0].steps | Where-Object { $_.name -cmatch '^Record signing input [1-9][0-9]*$' -and $_.conclusion -ceq 'success' })
    if ($records.Count -ne 1) { return $false }
    $inputId = $records[0].name.Substring('Record signing input '.Length)
    $now = [DateTimeOffset]::UtcNow
    $artifacts = @(Get-QueuePages "repos/$($Project.repository)/actions/runs/$($Run.id)/artifacts" 'artifacts' | Where-Object {
        $_.expired -eq $false -and [DateTimeOffset]$_.expires_at -gt $now -and $_.workflow_run.id -eq $Run.id -and
        $_.workflow_run.head_sha -ceq $Run.head_sha -and $_.workflow_run.repository_id -eq $Run.repository.id -and
        $_.workflow_run.head_repository_id -eq $Run.repository.id -and $_.digest -cmatch '^sha256:[0-9a-f]{64}$'
    })
    $inputFile = @($artifacts | Where-Object { [string]$_.id -ceq $inputId })
    if ($inputFile.Count -ne 1 -or $inputFile[0].name -cnotmatch "^input-$batch-$($Run.id)-([1-9][0-9]*)$") { return $false }
    $originalAttempt = [int]$Matches[1]
    if ($originalAttempt -gt $Run.run_attempt -or "$producerName-$($Run.id)-$originalAttempt" -cnotin $artifacts.name) { return $false }
    if ($ReturnArtifactId) { return [long]$inputId }
    return $true
}

function Find-RetrySigningJob($Project, $Run, $Jobs, [switch]$IncludeSetupFailures) {
    # On cancellation GitHub also marks unstarted dependents cancelled (package, verify, publish).
    # Require a single signing bridge that actually ran. Keep independent failures out of this retry path.
    $failed = @($Jobs | Where-Object {
        $_.conclusion -cnotin 'success','skipped','neutral' -and
        !($_.conclusion -ceq 'cancelled' -and !$_.steps.Count)
    })
    if ($failed.Count -ne 1 -or $failed[0].conclusion -cnotin 'failure','cancelled','timed_out') { return }
    $job = $failed[0]
    if ($job.name -cnotmatch '^sign-(app|setup) / request$') { return }
    $batch = $Matches[1]
    if ($batch -cnotin $Project.batches.Keys) { return }
    $kind = 'Retry'
    if (!($job.steps | Where-Object { $_.name -ceq 'Request signing' -and $_.conclusion -ceq 'success' })) {
        # A cancelled build or approval gate alone does not identify an interrupted hardware job.
        if (!$IncludeSetupFailures -or $job.conclusion -cne 'failure') { return }
        $setupStep = @($job.steps | Where-Object { $_.conclusion -ceq 'failure' -and $_.name -cin @(
            'Scope the installation token to the configured repository', 'Authorize the private signing request', 'Request signing') })
        if ($setupStep.Count -ne 1) { return }
        $kind = 'SetupFailure'
    }
    if (!(Test-QueueSigningInput $Project $Run $Jobs $batch)) { return }
    # This build became selectable again when its failed signing job finished.
    $item = New-QueueItem $Project $Run $kind $batch $job.completed_at $job.id
    if ($job.conclusion -ceq 'cancelled') { $item | Add-Member -NotePropertyName Interrupted -NotePropertyValue $true }
    if ($kind -ceq 'SetupFailure') { $item | Add-Member -NotePropertyName FailedStep -NotePropertyValue $setupStep[0].name }
    return $item
}

function Find-QueueItem($Project, $Run, [switch]$IncludeSetupFailures) {
    if (!(Test-QueueSource $Run $Project)) { return }
    if ([DateTimeOffset]$Run.created_at -le [DateTimeOffset]::UtcNow.AddDays(-30)) { return }
    if ($Run.status -ceq 'completed') {
        if ($Run.conclusion -cnotin 'failure','cancelled','timed_out') { return }
        $item = Find-RetrySigningJob $Project $Run @(Get-QueueJobs $Project $Run) -IncludeSetupFailures:$IncludeSetupFailures
        if ($item -and !(Test-QueueRejection $Project $Run)) { return $item }
    } elseif ($Run.status -cin 'waiting','pending','in_progress','queued','requested') {
        $gate = Find-QueueGate $Project $Run @(Get-QueueJobs $Project $Run)
        if ($gate -and !(Test-QueueRejection $Project $Run)) { New-QueueItem $Project $Run 'Pending' $gate.Batch $gate.WaitingSince }
    }
}

function Get-SigningWaiting($Projects, [switch]$IncludeSetupFailures, $DismissalState) {
    # Original creation order also includes retained runs whose latest attempt was much later.
    $cutoff = [DateTimeOffset]::UtcNow.AddDays(-30)
    if (!$DismissalState) { $DismissalState = Get-QueueDismissals }
    $dismissals = $DismissalState.Records
    $items = foreach ($project in $Projects) {
        $path = "repos/$($project.repository)/actions/workflows/$($project.workflow)/runs"
        for ($page = 1; ; $page++) {
            $runs = (Invoke-QueueGitHub "${path}?per_page=100&page=$page").workflow_runs
            foreach ($run in $runs) {
                if ($run.status -ceq 'completed' -and $dismissals.ContainsKey("$($project.repository)#$($run.id)#$($run.run_attempt)")) { continue }
                if ([DateTimeOffset]$run.created_at -gt $cutoff) { Find-QueueItem $project $run -IncludeSetupFailures:$IncludeSetupFailures }
            }
            if ($runs.Count -lt 100 -or [DateTimeOffset]$runs[-1].created_at -le $cutoff) { break }
        }
    }
    $items | Where-Object { $_ } | Sort-Object CreatedAt, Repository, RunId
}

function Get-SelectedQueueItem($Projects, [string]$Repository, [long]$RunId, [int]$Attempt, [switch]$IncludeSetupFailures, [switch]$IncludeDismissed) {
    $project = @($Projects | Where-Object repository -CEQ $Repository)
    if ($project.Count -ne 1 -or $RunId -le 0 -or $Attempt -lt 1) { throw 'Choose an allowlisted release and attempt.' }
    $run = Invoke-QueueGitHub "repos/$Repository/actions/runs/$RunId"
    if ($run.id -ne $RunId -or $run.run_attempt -ne $Attempt) { throw 'That release attempt changed. Refresh Waiting.' }
    if (!$IncludeDismissed -and $run.status -ceq 'completed' -and (Get-QueueDismissals).Records.ContainsKey("$Repository#$RunId#$Attempt")) {
        throw 'This attempt was dismissed from Waiting. Refresh the list.'
    }
    $item = Find-QueueItem $project[0] $run -IncludeSetupFailures:$IncludeSetupFailures
    if (!$item) {
        if ($IncludeDismissed) { throw 'GitHub has no eligible signing job for this attempt. Check the build link for a rejection, expired inputs or a failure in another job.' }
        throw 'That release is no longer eligible. Refresh Waiting.'
    }
    return $item
}

function Restart-SigningQueueItem($Item, [switch]$SetupFailure, [switch]$FromArchive) {
    $run = Get-SigningQueueRun $Item
    if ($run.run_attempt -ne $Item.Attempt) { throw 'The attempt changed. Refresh Waiting.' }
    if (!$FromArchive -and (Get-QueueDismissals).Records.ContainsKey("$($Item.Repository)#$($Item.RunId)#$($Item.Attempt)")) { throw 'This attempt was dismissed from Waiting.' }
    $kind = if ($SetupFailure) { 'SetupFailure' } else { 'Retry' }
    $current = Find-QueueItem $Item.Project $run -IncludeSetupFailures:$SetupFailure
    if ($Item.Kind -cne $kind -or $current.Kind -cne $kind -or $current.Batch -cne $Item.Batch -or $current.JobId -ne $Item.JobId) {
        throw 'That signing job is no longer eligible to retry. Refresh Waiting.'
    }
    # A retained, already failed run must stop at an actual approval gate on its fresh attempt, including for Reject.
    $name = [Uri]::EscapeDataString($Item.Project.environment)
    $environment = Invoke-QueueGitHub "repos/$($Item.Project.repository)/environments/$name"
    if ($environment.name -cne $Item.Project.environment -or
        !($environment.protection_rules | Where-Object { $_.type -ceq 'required_reviewers' -and $_.reviewers.Count -gt 0 })) {
        throw "Configure required reviewers for the '$($Item.Project.environment)' environment before retrying this build."
    }
    # The job ID binds the retry to this specific attempt. GitHub also schedules its dependent jobs.
    $null = Invoke-QueueGitHub "repos/$($Item.Project.repository)/actions/jobs/$($current.JobId)/rerun" 'POST'
}

function Submit-SigningGate($Item, [ValidateSet('approved','rejected')][string]$Decision, [long]$ExpectedArtifactId, [hashtable]$Receipt) {
    $gate = Get-SigningGate $Item
    if (!$gate -or $gate.Batch -cne $Item.Batch) { throw 'That signing approval is no longer waiting. Refresh Waiting.' }
    if ($ExpectedArtifactId -and $gate.ArtifactId -ne $ExpectedArtifactId) { throw 'The signing input artifact changed before approval.' }
    if ($gate.current_user_can_approve -ne $true) { throw "Your GitHub CLI account cannot review the '$($Item.Project.environment)' environment." }
    $body = @{
        environment_ids = @([long]$gate.environment.id)
        state = $Decision
        comment = "Attended worker $Decision $($Item.Batch) signing for $($Item.Sha) (attempt $($Item.Attempt))."
    }
    if ($null -ne $Receipt) { $Receipt.Posting = $true }
    $null = Invoke-QueueGitHub "repos/$($Item.Project.repository)/actions/runs/$([long]$Item.RunId)/pending_deployments" 'POST' $body
}
