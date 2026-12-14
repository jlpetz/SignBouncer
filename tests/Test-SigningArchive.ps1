#requires -Version 7.6
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../template/signer/SigningQueue.ps1"
. "$PSScriptRoot/../tools/SigningArchive.ps1"

function Assert-Archive($Condition, [string]$Message) { if (!$Condition) { throw $Message } }
$now = [DateTimeOffset]::UtcNow
$projects = @('one/first','other/second' | ForEach-Object {
    @{ repository=$_; displayName=$_.Split('/')[1]; workflow='release.yml'; environment='signing'; batches=@{app=@('new-name.exe')} }
})
function New-Run($Repo, [int]$Id, [int]$Attempt, [int]$Days, [string]$Conclusion) {
    @{
        repository=@{full_name=$Repo}; head_repository=@{full_name=$Repo}; path='.github/workflows/release.yml'; head_sha='a'*40
        id=$Id; run_attempt=$Attempt; run_number=$Id; event='workflow_dispatch'; head_branch='main'; status='completed'; conclusion=$Conclusion
        created_at=$now.AddDays(-$Days - 1).ToString('o'); updated_at=$now.AddDays(-$Days).ToString('o')
    }
}
function New-Jobs($Run, [string]$GateResult, [string]$StepName = 'Request signing', [switch]$Sparse) {
    $success = @{name='Record signing input 873';conclusion='success'}
    $step = if ($StepName) { @{name=$StepName; conclusion=$GateResult; started_at=$Run.created_at} }
    if (!$Sparse) {
        @{run_id=$Run.id;run_attempt=$Run.run_attempt;name='build';status='completed';conclusion='success';steps=@($success)}
    }
    @{run_id=$Run.id;run_attempt=$Run.run_attempt;name='sign-app / request';status='completed';conclusion=$GateResult
        created_at=$Run.created_at;completed_at=$Run.updated_at;steps=@($step | Where-Object { $_ })}
}
$one = $projects[0].repository
$two = $projects[1].repository
$build = New-Run $one 101 2 2 'success'
$first = New-Run $one 101 1 3 'failure'
$active = New-Run $one 102 2 1 ''
$active.status = 'in_progress'
$previous = New-Run $one 102 1 4 'failure'
$compile = New-Run $one 103 1 7 'failure'
$cancelled = New-Run $two 201 1 1 'cancelled'
$tag = New-Run $two 202 1 45 'success'
$tag.head_branch = 'v2.0.1'
$tag.event = 'push'
$verify = New-Run $two 203 1 44 'failure'
$ancient = New-Run $one 104 1 120 'success'
$fork = New-Run $one 105 1 7 'success'
$fork.head_repository = @{full_name='untrusted/first'}
$wrongWorkflow = New-Run $one 106 1 7 'success'
$wrongWorkflow.path = '.github/workflows/other.yml'
$pr = New-Run $one 107 1 7 'success'
$pr.event = 'pull_request'
$wrongTag = New-Run $two 204 1 5 'success'
$wrongTag.event = 'push'
$wrongTag.head_branch = 'main'
$injected = New-Run 'untrusted/first' 108 1 3 'success'
$otherAttempt = New-Run $one 109 1 8 'success'
$listed = @($build,$active,$compile,$cancelled,$tag,$verify,$ancient,$fork,$wrongWorkflow,$pr,$wrongTag,$injected,$otherAttempt)
$details = @{
    '101/1'=$first; '102/1'=$previous
}
$jobs = @{
    '101/2' = @(New-Jobs $build success -Sparse)
    '101/1' = @(New-Jobs $first failure 'Authorize the private signing request')
    '102/1' = @(New-Jobs $previous failure '')
    '103/1' = @(New-Jobs $compile skipped)
    '104/1' = @(New-Jobs $ancient success)
    '201/1' = @(New-Jobs $cancelled cancelled '')
    '202/1' = @(New-Jobs $tag success)
    '203/1' = @((New-Jobs $verify success); @{run_id=203;run_attempt=1;name='verify';status='completed';conclusion='failure'
        completed_at=$verify.updated_at;steps=@(@{name='Verify detached signer';conclusion='failure'})})
    '109/1' = @(New-Jobs (New-Run $one 109 3 8 'success') success)
}
$calls = [Collections.Generic.List[string]]::new()
$sent = [Collections.Generic.List[object]]::new()
$paged = $false
$failListing = $false
$failBuildDetail = $false
function Send-Record($Entry) { $sent.Add($Entry) }
function Read-GitHub([string]$Path) {
    $calls.Add($Path)
    if ($Path -match '^repos/([^/]+/[^/]+)/actions/workflows/release.yml/runs\?per_page=100&page=(\d+)$') {
        $repo = $Matches[1]; $page = [int]$Matches[2]
        if ($failListing -and $repo -eq $two) { throw 'fixture repository unavailable' }
        if ($paged -and $repo -eq $one) {
            $data = if ($page -eq 1) { @($fork) * 100 } else { @($build) }
            return @{total_count=101; workflow_runs=@($data)}
        }
        $data = @($listed | Where-Object {
            $_.repository.full_name -ceq $repo -or ($repo -ceq $one -and $_.id -eq 108)
        })
        return @{ total_count=$data.Count; workflow_runs=@($data | Select-Object -Skip (($page - 1) * 100) -First 100) }
    }
    if ($Path -match '/actions/runs/(\d+)/attempts/(\d+)/jobs\?per_page=100&page=1$') {
        $key = "$($Matches[1])/$($Matches[2])"
        if ($failBuildDetail -and $key -ceq '101/2') { throw 'fixture job inaccessible' }
        if (!$jobs.ContainsKey($key)) { throw "Unexpected signing job read $Path" }
        return @{ total_count=$jobs[$key].Count; jobs=$jobs[$key] }
    }
    if ($Path -match '/actions/runs/(\d+)/attempts/(\d+)$') {
        $key = "$($Matches[1])/$($Matches[2])"
        if (!$details.ContainsKey($key)) { throw "Unexpected prior attempt read $Path" }
        return $details[$key]
    }
    if ($Path -match '/actions/runs/(102|201)/approvals$') {
        $attempt = if ($Matches[1] -eq '102') { 1 } else { 2 }
        if ($Matches[1] -eq '201') { return @() }
        return @(@{ state='rejected'; environments=@(@{name='signing'}); comment="Attended worker rejected app signing for $('a'*40) (attempt $attempt)." })
    }
    throw "Unexpected GitHub read $Path"
}

Write-SigningArchive $projects 90 120 @()
Assert-Archive ($sent.Count -eq 7 -and ($sent | Where-Object runId -eq 104)) 'Missing trusted attempts or newest-count protection for a sparse history.'
$fail = $sent | Where-Object { $_.runId -eq 101 -and $_.attempt -eq 1 }
Assert-Archive ($fail.failedStep -match 'Authorize the private signing request$' -and $fail.status -eq 'failure' -and
    $fail.url -eq "https://github.com/$one/actions/runs/101/attempts/1" -and $fail.updatedAt -eq $first.updated_at) 'Lost original authorization failure.'
Assert-Archive (($sent | Where-Object runId -eq 101).Count -eq 2) 'Rerun replaced the preceding attempt or omitted sparse signing jobs.'
Assert-Archive (($sent | Where-Object runId -eq 102).status -eq 'rejected') 'Current unfinished attempt obscured the rejected first attempt.'
Assert-Archive (($sent | Where-Object runId -eq 203).failedStep -eq 'verify / Verify detached signer') 'Lost the downstream verification failure.'
Assert-Archive (($sent | Where-Object runId -eq 201).status -eq 'cancelled') 'Cancellation was mistaken for rejection.'
Assert-Archive (($sent | Where-Object runId -eq 202).reference -eq 'v2.0.1') 'Valid release outside retry retention was omitted.'
Assert-Archive ($fail.finishedAt -eq $first.updated_at -and !$fail.approvedAt -and
    ($sent | Where-Object runId -eq 202).finishedAt -eq $tag.updated_at) 'Final timing must use the terminal attempt timestamp and never infer an approval from submission or queue time.'
Assert-Archive (!($sent | Where-Object { $_.files -or $_.type -cne 'archived' })) 'Archive inferred historical file names from current policy.'
Assert-Archive (!($calls | Where-Object { $_ -match '/artifacts|/pulls|/pending_deployments|/runs/(105|106|107|108|204)/' })) 'Contacted an untrusted run or queried live signing state.'

$cached = $sent.ToArray()
$sent.Clear(); $calls.Clear()
Write-SigningArchive $projects 90 120 $cached ('1'*40)
Assert-Archive ($sent.Count -eq 2 -and !($calls | Where-Object { $_ -match '/runs/(101|102|201|202|203)/' })) 'Refresh refetched a known completed signing attempt.'
$nonSigning = $sent.key
Assert-Archive (!($sent | Where-Object { $_.type -cne 'archiveSkipped' })) 'Non-signing attempts entered the public history.'
$sent.Clear(); $calls.Clear()
Write-SigningArchive $projects 90 120 $cached ('1'*40) $nonSigning
Assert-Archive (!$sent.Count -and !($calls | Where-Object { $_ -match '/attempts/' })) 'Immutable compile-only attempts were refetched.'
$sent.Clear(); $calls.Clear()
Write-SigningArchive $projects 90 120 $cached ('2'*40) $nonSigning
Assert-Archive ($sent.Count -eq 2) 'Changed private configuration reused stale qualification results.'
$sent.Clear(); $calls.Clear()
Write-SigningArchive $projects 90 1 @()
Assert-Archive ($sent.Count -eq 6 -and !($sent | Where-Object runId -eq 104)) 'An old record outside the newest count survived, or an in-window attempt was removed.'

$sent.Clear(); $calls.Clear(); $paged = $true; $failListing = $true
try { Write-SigningArchive $projects 90 120 @(); throw 'Unexpected successful refresh.' }
catch { if ($_.Exception.Message -notmatch 'Archive refresh was partial.*fixture repository unavailable') { throw } }
Assert-Archive ($sent.Count -eq 2 -and ($calls | Where-Object { $_ -match 'page=2$' })) 'Partial or multipage refresh lost eligible rows from an available source.'
$sent.Clear(); $calls.Clear(); $paged = $false; $failListing = $false; $failBuildDetail = $true
try { Write-SigningArchive $projects 90 120 @(); throw 'Unexpected successful attempt lookup.' }
catch { if ($_.Exception.Message -notmatch 'Archive refresh was partial.*fixture job inaccessible') { throw } }
Assert-Archive ($sent.Count -eq 6 -and ($sent | Where-Object { $_.runId -eq 101 -and $_.attempt -eq 1 })) 'An unavailable attempt starved later attempts.'
$failBuildDetail = $false
$listed = @(foreach ($i in 1..52) {
    $run = New-Run $one (500 + $i) 1 1 'failure'
    $run.updated_at = $now.AddDays(-1).AddMinutes(-$i).ToString('o')
    $result = if ($i -eq 52) { 'failure' } else { 'skipped' }
    $jobs["$($run.id)/1"] = @(New-Jobs $run $result)
    $run
})
$sent.Clear(); $calls.Clear()
try { Write-SigningArchive $projects 90 1 @() ('3'*40); throw 'Unexpected unbounded scan.' }
catch { if ($_.Exception.Message -notmatch 'request budget was reached') { throw } }
$skipped = $sent.key
Assert-Archive ($sent.Count -eq 50 -and ($calls | Where-Object { $_ -match '/attempts/' }).Count -eq 50) 'Cold backfill exceeded its request cap.'
$sent.Clear(); $calls.Clear()
Write-SigningArchive $projects 90 1 @() ('3'*40) $skipped
Assert-Archive (($sent | Where-Object type -eq archived).runId -eq 552 -and
    ($calls | Where-Object { $_ -match '/attempts/' }).Count -eq 2) 'A long sequence of compile-only runs starved the next signing attempt.'
$listed = @(foreach ($i in 1..121) {
    $run = New-Run $one (900+$i) 1 1 'success'
    $jobs["$($run.id)/1"] = @(New-Jobs $run success)
    $run
})
$sent.Clear(); $calls.Clear()
Write-SigningArchive $projects 90 120 @()
Assert-Archive ($sent.Count -eq 121) 'A busy day incorrectly removed the 121st signing attempt.'

# 1,110 unrelated runs between the first page and a trusted old signing attempt. The coordinator
# exposes only bounded page groups per refresh, and no filtered GitHub search imposes a 1,000-result cap.
$listed = @(@($fork) * 1110) + @($ancient)
$hints = @{}
$sent.Clear(); $calls.Clear()
foreach ($i in 1..5) {
    try { Write-SigningArchive $projects 90 120 @() ('4'*40) @() $hints }
    catch { if ($_.Exception.Message -notmatch 'Older workflow pages') { throw } }
    foreach ($page in ($sent | Where-Object type -eq archivePage)) { $hints[$page.key] = $page.page }
    if ($sent | Where-Object runId -eq 104) { break }
}
Assert-Archive (($sent | Where-Object runId -eq 104) -and ($calls | Where-Object { $_ -match 'page=12$' })) 'Unfiltered continuation did not reach a sparse signing attempt after 1,000 runs.'

# A legacy row with a GitHub run number can still carry a job failure time rather than the final workflow time.
$savedLocal = $env:LOCALAPPDATA
$testDir = [IO.Directory]::CreateTempSubdirectory('signbouncer-archive-fixture-')
try {
    $env:LOCALAPPDATA = $testDir.FullName
    $store = [IO.Directory]::CreateDirectory((Join-Path $testDir.FullName SignBouncer))
    $old = @{number=104; repository=$one; runId=104; attempt=1; updatedAt=$ancient.created_at}
    $complete = @{number=202; repository=$two; runId=202; attempt=1; updatedAt=$tag.updated_at; finishedAt=$tag.updated_at}
    @{entries=@($old,$complete)} | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $store.FullName archive.json)
    $listed = @($ancient,$tag)
    $sent.Clear(); $calls.Clear()
    Write-SigningArchive $projects 90 120 @() -UseLocalArchive
    Assert-Archive ($sent.Count -eq 1 -and $sent[0].runId -eq 104 -and $sent[0].finishedAt -eq $ancient.updated_at -and !$sent[0].approvedAt) 'Backfill must repair the final endpoint without fabricating a legacy approval.'
    Assert-Archive (!($calls | Where-Object { $_ -match '/runs/202/' })) 'Disk cache reread completed modern rows.'
} finally {
    $env:LOCALAPPDATA = $savedLocal
    $testDir.Delete($true)
}
Write-Host 'Read-only signing history, setup failures, elapsed endpoints, attempts, cache, partial scans, paging and retention passed.'
