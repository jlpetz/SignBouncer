#requires -Version 7.6
# Read a project's fixed GitHub API endpoints only after selecting it from the trusted private policy.
. "$PSScriptRoot/SigningProjects.ps1"
$sourceProject = Get-SigningProjects | Where-Object repository -CEQ $env:SOURCE_REPOSITORY
if (!$sourceProject) { throw 'The requested source repository is not in signing-projects.json.' }
$sourceRepository = $sourceProject.repository
$sourceApi = "https://api.github.com/repos/$sourceRepository"
$signingFormat = $env:SIGNING_FORMAT
if ($signingFormat -cne 'digest-v1') { throw 'Only the digest-v1 signing protocol is supported.' }

function Get-SourceData([string]$Resource, [switch]$ReportTokenExpiry) {
    $headers = @{ Accept = 'application/vnd.github+json'; 'X-GitHub-Api-Version' = '2026-03-10'; 'Cache-Control' = 'no-cache' }
    $options = @{}
    if ($Resource.StartsWith('actions/') -and $env:SIGNING_SOURCE_READ_TOKEN) {
        $headers.Authorization = "Bearer $env:SIGNING_SOURCE_READ_TOKEN"
        if ($ReportTokenExpiry) { $options.ResponseHeadersVariable = 'responseHeaders' }
    }
    try {
        Invoke-RestMethod -Uri "$sourceApi/$Resource" -Headers $headers -ConnectionTimeoutSeconds 15 -OperationTimeoutSeconds 30 @options
    } catch [Microsoft.PowerShell.Commands.HttpResponseException] {
        if ($headers.ContainsKey('Authorization') -and $_.Exception.Response.StatusCode -eq 401) {
            throw ('GitHub rejected SIGNING_SOURCE_READ_TOKEN (HTTP 401 Bad credentials). ' +
                'Ask the token owner to renew it at https://github.com/settings/personal-access-tokens and update its configured secret on the private coordinator.')
        }
        throw
    }
    if ($options.ContainsKey('ResponseHeadersVariable')) {
        . "$PSScriptRoot/SourceTokenExpiry.ps1"
        $status = Get-SourceTokenExpiryStatus -Headers $responseHeaders
        $guide = "https://github.com/$env:GITHUB_REPOSITORY/blob/main/README.md#renew-the-source-reader"
        if ($env:GITHUB_STEP_SUMMARY) { "$($status.Message) [Renewal steps]($guide)" >> $env:GITHUB_STEP_SUMMARY }
        if ($status.Warn -or $status.State -eq 'Unknown') { Write-Host "::warning title=signing-access::$($status.Message) $guide" }
    }
}

function Assert-RequestTime([long]$Deadline) {
    if ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() -ge $Deadline) {
        throw 'This signing request expired. Re-run the public bridge job for a fresh request.'
    }
}

function Get-ActiveSourceRun([string]$SourceRun, [string]$SourceAttempt) {
    foreach ($id in $SourceRun, $SourceAttempt) {
        if ($id -cnotmatch '^[1-9][0-9]{0,18}$') { throw 'Invalid public run ID or attempt.' }
    }
    $run = Get-SourceData "actions/runs/$SourceRun"
    if ([string]$run.id -cne $SourceRun -or [string]$run.run_attempt -cne $SourceAttempt -or $run.status -cne 'in_progress' -or
        $run.repository.full_name -cne $sourceRepository -or $run.head_repository.full_name -cne $sourceRepository -or
        $run.path -cne ".github/workflows/$($sourceProject.workflow)" -or $run.head_sha -cnotmatch '^[0-9a-f]{40}$') {
        throw 'The public release workflow is no longer active at the requested attempt.'
    }
    $tagPattern = '^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-(?<pre>[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*))?(\+[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?$'
    if ($run.event -ceq 'push' -and $run.head_branch -cmatch $tagPattern) {
        if ($Matches.pre -match '(^|\.)0[0-9]+(\.|$)') { throw 'Numeric SemVer prerelease identifiers cannot contain leading zeroes.' }
        $tag = Get-SourceData "git/ref/tags/$($run.head_branch)"
        if ($tag.ref -cne "refs/tags/$($run.head_branch)") { throw 'The exact release tag was not found.' }
        $target = $tag.object
        while ($target.type -ceq 'tag') {
            if ($target.sha -cnotmatch '^[0-9a-f]{40}$') { throw 'Invalid annotated tag object.' }
            $target = (Get-SourceData "git/tags/$($target.sha)").object
        }
        if ($target.type -cne 'commit' -or $target.sha -cne $run.head_sha) { throw 'The release tag moved or names another commit.' }
    } elseif ($run.event -cne 'workflow_dispatch' -or $run.head_branch -cne 'main') {
        throw 'Signing requires a version tag push or a manual rehearsal on main.'
    }
    # The public workflow also validates its full git ref and workspace version. A moved main
    # can still contain the approved commit while a hardware signer is waiting.
    $comparison = Get-SourceData "compare/$($run.head_sha)...main?per_page=1"
    if ($comparison.status -cnotin 'identical','ahead' -or $comparison.merge_base_commit.sha -cne $run.head_sha) {
        throw 'The public release commit is not on main.'
    }
    return $run
}

function Get-BatchNames([string]$Batch) {
    if ($Batch -cnotin $sourceProject.batches.Keys) { throw "The requested batch is not approved for $sourceRepository." }
    $sourceProject.batches[$Batch]
}

function Get-HardwareInputNames([string]$Batch) {
    foreach ($name in (Get-BatchNames $Batch)) {
        "$name.dig"
    }
}

function Assert-OperatorSelection {
    if ($env:SOURCE_RUN -cnotmatch '\A[1-9][0-9]{0,18}\z' -or $env:SIGNING_SELECTED_RUN -cne $env:SOURCE_RUN -or
        $env:SOURCE_ATTEMPT -cnotmatch '\A[1-9][0-9]{0,8}\z' -or $env:SIGNING_SELECTED_ATTEMPT -cne $env:SOURCE_ATTEMPT -or
        $env:SIGNING_SELECTED_REPOSITORY -cne $sourceRepository) {
        throw 'The signing console has not selected this repository, release run and attempt on this PC.'
    }
}

function Confirm-LiveRequest {
    Assert-OperatorSelection
    Assert-RequestTime $env:REQUEST_DEADLINE
    $run = Get-ActiveSourceRun $env:SOURCE_RUN $env:SOURCE_ATTEMPT
    if ($run.head_sha -cne $env:SOURCE_SHA) { throw 'The public release commit changed.' }
    if ($run.head_branch -cne $env:SOURCE_REF -or [string]$run.run_number -cne $env:SOURCE_RUN_NUMBER) { throw 'The public release identity changed.' }
    Assert-RequestTime $env:REQUEST_DEADLINE
}
