#requires -Version 7.6
. "$PSScriptRoot/SigningHost.ps1"

# All requests use the operator's existing github.com CLI login. Only explicit menu actions call POST.
function Invoke-QueueGitHub([string]$Path, [string]$Method = 'GET', [hashtable]$Data) {
    $gh = (Get-Command gh -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    $arguments = @('api', '--hostname', 'github.com', '--method', $Method, $Path)
    $output = if ($Data) {
        $Data | ConvertTo-Json -Compress -Depth 6 | & $gh @arguments --input - 2>&1
    } else {
        & $gh @arguments 2>&1
    }
    if ($LASTEXITCODE -ne 0) { throw "GitHub $Method $Path failed: $($output -join ' ')" }
    if ($output) { ($output -join "`n") | ConvertFrom-Json -DateKind String }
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
        $jobs = Get-QueueJobs $Item.Project $run
        $active = @($jobs | Where-Object { $_.status -in 'in_progress','waiting','pending','queued' })
        $run | Add-Member -NotePropertyName Stage -NotePropertyValue ($active.name -join ', ') -Force
        if ($active.Count -eq 1) {
            $job = $active[0]
            $at = if ($job.status -eq 'in_progress') { $job.started_at } else { $job.created_at }
            $run | Add-Member -NotePropertyName StageAt -NotePropertyValue $at -Force
        }
        $bridge = $active | Where-Object name -CEQ "sign-$($Item.Batch) / request"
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
        $message = "Worker job finished with $($sign.conclusion)."
        $at = $sign.completed_at
    } elseif ($sign.status -eq 'in_progress') {
        $operation = $sign.steps | Where-Object name -CEQ 'Recheck the request and sign'
        if ($operation.status -eq 'in_progress') {
            $message = 'Local signing step started. The worker checks the request and shows you the file list before using the key.'
            $at = $operation.started_at
        } elseif ($operation.status -eq 'completed') {
            $message = if ($operation.conclusion -eq 'success') { 'Signing finished. The worker is returning the result to GitHub.' }
                else { "The signing step ended with $($operation.conclusion)." }
            $at = $operation.completed_at
        } else {
            $message = 'This PC has the signing job and is preparing its inputs.'
            $at = $sign.started_at
        }
    } elseif ($intake.conclusion -eq 'success') {
        $message = 'GitHub validated the request. Waiting for the signing job to reach this PC.'
        $at = $intake.completed_at
    } elseif ($intake.status -eq 'in_progress') {
        $message = 'GitHub is validating the release and preparing the signing inputs.'
        $at = $intake.started_at
    } elseif ($intake.status -eq 'completed') {
        $message = "GitHub intake ended with $($intake.conclusion)."
        $at = $intake.completed_at
    } else {
        $message = 'The private signing request was dispatched. Waiting for GitHub intake to start.'
        $at = $intake.created_at
    }
    [pscustomobject]@{ Message = $message; EventAt = $at }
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
    if ($requests.Count -ne 1 -or !(Test-QueueSigningInput $Project $Run $Jobs $requests[0].Batch)) { return }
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

function Test-QueueSigningInput($Project, $Run, $Jobs, [string]$Batch) {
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
    return $originalAttempt -le $Run.run_attempt -and "$producerName-$($Run.id)-$originalAttempt" -cin $artifacts.name
}

function Find-RetrySigningJob($Project, $Run, $Jobs, [switch]$IncludeSetupFailures) {
    $failed = @($Jobs | Where-Object { $_.conclusion -cnotin 'success','skipped','neutral' })
    if ($failed.Count -ne 1 -or $failed[0].conclusion -cne 'failure') { return }
    $job = $failed[0]
    if ($job.name -cnotmatch '^sign-(app|setup) / request$') { return }
    $batch = $Matches[1]
    if ($batch -cnotin $Project.batches.Keys) { return }
    $kind = 'Retry'
    if (!($job.steps | Where-Object { $_.name -ceq 'Request signing' -and $_.conclusion -ceq 'success' })) {
        if (!$IncludeSetupFailures) { return }
        $setupStep = @($job.steps | Where-Object { $_.conclusion -ceq 'failure' -and $_.name -cin @(
            'Scope the installation token to the configured repository', 'Authorize the private signing request', 'Request signing') })
        if ($setupStep.Count -ne 1) { return }
        $kind = 'SetupFailure'
    }
    if (!(Test-QueueSigningInput $Project $Run $Jobs $batch)) { return }
    # This build became selectable again when its failed signing job finished.
    $item = New-QueueItem $Project $Run $kind $batch $job.completed_at $job.id
    if ($kind -ceq 'SetupFailure') { $item | Add-Member -NotePropertyName FailedStep -NotePropertyValue $setupStep[0].name }
    return $item
}

function Find-QueueItem($Project, $Run, [switch]$IncludeSetupFailures) {
    if (!(Test-QueueSource $Run $Project)) { return }
    if ([DateTimeOffset]$Run.created_at -le [DateTimeOffset]::UtcNow.AddDays(-30)) { return }
    if ($Run.status -ceq 'completed') {
        if ($Run.conclusion -cne 'failure') { return }
        $item = Find-RetrySigningJob $Project $Run @(Get-QueueJobs $Project $Run) -IncludeSetupFailures:$IncludeSetupFailures
        if ($item -and !(Test-QueueRejection $Project $Run)) { return $item }
    } elseif ($Run.status -cin 'waiting','pending','in_progress','queued','requested') {
        $gate = Find-QueueGate $Project $Run @(Get-QueueJobs $Project $Run)
        if ($gate -and !(Test-QueueRejection $Project $Run)) { New-QueueItem $Project $Run 'Pending' $gate.Batch $gate.WaitingSince }
    }
}

function Get-SigningWaiting($Projects, [switch]$IncludeSetupFailures) {
    # Original creation order also includes retained runs whose latest attempt was much later.
    $cutoff = [DateTimeOffset]::UtcNow.AddDays(-30)
    $items = foreach ($project in $Projects) {
        $path = "repos/$($project.repository)/actions/workflows/$($project.workflow)/runs"
        for ($page = 1; ; $page++) {
            $runs = (Invoke-QueueGitHub "${path}?per_page=100&page=$page").workflow_runs
            foreach ($run in $runs) {
                if ([DateTimeOffset]$run.created_at -gt $cutoff) { Find-QueueItem $project $run -IncludeSetupFailures:$IncludeSetupFailures }
            }
            if ($runs.Count -lt 100 -or [DateTimeOffset]$runs[-1].created_at -le $cutoff) { break }
        }
    }
    $items | Where-Object { $_ } | Sort-Object CreatedAt, Repository, RunId
}

function Get-SelectedQueueItem($Projects, [string]$Repository, [long]$RunId, [int]$Attempt, [switch]$IncludeSetupFailures) {
    $project = @($Projects | Where-Object repository -CEQ $Repository)
    if ($project.Count -ne 1 -or $RunId -le 0 -or $Attempt -lt 1) { throw 'Choose an allowlisted release and attempt.' }
    $run = Invoke-QueueGitHub "repos/$Repository/actions/runs/$RunId"
    if ($run.id -ne $RunId -or $run.run_attempt -ne $Attempt) { throw 'That release attempt changed. Refresh Waiting.' }
    $item = Find-QueueItem $project[0] $run -IncludeSetupFailures:$IncludeSetupFailures
    if (!$item) { throw 'That release is no longer eligible. Refresh Waiting.' }
    return $item
}

function Restart-SigningQueueItem($Item, [switch]$SetupFailure) {
    $run = Get-SigningQueueRun $Item
    if ($run.run_attempt -ne $Item.Attempt) { throw 'The attempt changed. Refresh Waiting.' }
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

function Submit-SigningGate($Item, [ValidateSet('approved','rejected')][string]$Decision) {
    $gate = Get-SigningGate $Item
    if (!$gate -or $gate.Batch -cne $Item.Batch) { throw 'That signing approval is no longer waiting. Refresh Waiting.' }
    if ($gate.current_user_can_approve -ne $true) { throw "Your GitHub CLI account cannot review the '$($Item.Project.environment)' environment." }
    $body = @{
        environment_ids = @([long]$gate.environment.id)
        state = $Decision
        comment = "Attended worker $Decision $($Item.Batch) signing for $($Item.Sha) (attempt $($Item.Attempt))."
    }
    $null = Invoke-QueueGitHub "repos/$($Item.Project.repository)/actions/runs/$([long]$Item.RunId)/pending_deployments" 'POST' $body
}
