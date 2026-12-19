#Requires -Version 7.6
# Simulate two source workflows, their distinct private dispatches and Windows progress channels. No GitHub or card access.
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../template/signer/WaitingConsole.ps1"
. "$PSScriptRoot/../template/signer/SigningRounds.ps1"
function Assert($Condition, [string]$Message) { if (!$Condition) { throw $Message } }
function Expect-Failure([scriptblock]$Action) {
    $failed = $false
    try { & $Action } catch { $failed = $true }
    Assert $failed 'An unapproved hardware job passed its selection check.'
}
$first = @{repository='sample/first';runId=51;attempt=2;sha='a'*40;batch='app'}
$second = @{repository='sample/second';runId=52;attempt=1;sha='b'*40;batch='app'}
function Get-SelectedQueueItem($projects,$repo,$id,$attempt) {
    $source = if ($id -eq 51) { $first } else { $second }
    $project = @{displayName=$repo; repository=$repo; workflow='release.yml'; batches=@{app=@('sample.exe');setup=@('setup.exe')}}
    [pscustomobject]@{Repository=$repo; RunId=[long]$id; Number=[long]$id; Attempt=$attempt; Sha=$source.sha; Ref='main'
        Url='https://example.invalid/run'; Kind='Pending'; Batch='app'; Project=$project}
}
function Assert-RequestTime {}
$trace = [Collections.Generic.List[string]]::new()
$records = [Collections.Generic.List[hashtable]]::new()
$EventSink = { param($message,$at,$item) $trace.Add("$($item.Repository) $message") }
$ProgressSink = { param($record) $records.Add($record) }
$script:started=0
$testRunner = [pscustomobject]@{HasExited=$false; Stopped=$false; StandardOutput=$null; StandardError=$null; SigningOutput=@{}}
$testRunner | Add-Member ScriptMethod Stop { $this.Stopped=$true }
$testRunner | Add-Member ScriptMethod Dispose {}
$factory = {
    param($settings)
    $script:started++
    $env:SIGNBOUNCER_REVIEW_SESSION=$settings.ReviewSession
    $lines = if ($script:neverReady) {
        # Earlier success messages and arbitrary mentions of "Listening for Jobs" do not indicate readiness.
        "Connected to GitHub`nWaiting for Listening for Jobs"
    } else { '2026-12-19 04:25:28Z: Listening for Jobs' }
    $testRunner.StandardOutput=[IO.StringReader]::new($lines)
    $testRunner.StandardError=[IO.StringReader]::new('A session for this runner already exists.')
    $testRunner.SigningOutput=@{Out=$testRunner.StandardOutput.ReadLineAsync(); Err=$testRunner.StandardError.ReadLineAsync()}
    return $testRunner
}
$counts = @{}
$gates = @{}
$frames = @{}
function Get-SigningQueueRun($item,[switch]$IncludeStage) {
    [long]$id = $item.RunId
    $i = [int]$counts[$id]
    $counts[$id]=$i+1
    if ($i -ge $frames[$id].Count) { throw 'Unexpected extra release poll.' }
    $frame=$frames[$id][$i]
    if ($frame.LoginLost) {
        $failure = [InvalidOperationException]::new('Fixture login unavailable.')
        $failure.Data['SignBouncerLoginUnavailable']=$true
        throw $failure
    }
    $gates[$id]=$frame.Gate
    if ($frame.Hardware) {
        $script:hardwareReady = $frame.Hardware
    }
    $frame.run_attempt = $item.Attempt
    $frame
}
function Get-SigningGate($item) {
    $g = $gates[$item.RunId]
    if ($g) { return @{Batch=$g;ArtifactId=([long]$item.RunId * 2 + [int]($g -ceq 'setup'))} }
}
$posts = [Collections.Generic.List[string]]::new()
$script:loseReply = $false
function Submit-SigningGate($item,$decision,$ExpectedArtifactId,$Receipt) {
    Assert ($testRunner.SigningOutput.Listening) 'Sent a source approval before the current listener reported ready.'
    $key="$($item.Repository):$($item.Batch)"
    Assert (!$posts.Contains($key)) 'The worker resubmitted the same approval.'
    Assert ($ExpectedArtifactId -eq ($item.RunId*2 + [int]($item.Batch -ceq 'setup'))) 'Unbound public artifact'
    $posts.Add($key)
    $Receipt.Posting = $true
    if ($script:loseReply -and $item.RunId -eq 51 -and $item.Batch -ceq 'app') { throw 'POST response dropped' }
}
function Get-PrivateSigningProgress($id) {
    if ($id -eq $script:hardwareReady) {
        return @{Phase='return'; HardwareComplete=$true; HardwareEnded=$true; Message="Finished $id"}
    }
    return @{Phase='queued'; Message="Ready $id"}
}
function Start-Sleep {}
function Run-OverlapFixture([switch]$LoginOutage) {
    $counts.Clear();$posts.Clear();$records.Clear();$trace.Clear()
    $script:hardwareReady = 0
    $script:started=0
    $frames[51L]=@(
        @{status='waiting';Gate='app'},
        @{status='in_progress';PrivateRunId='501'},
        @{status='in_progress';PrivateRunId='501';Hardware=501},
        @{status='in_progress';ReleasePhase='package'},
        @{status='waiting';Gate='setup'},
        @{status='in_progress';PrivateRunId='503';Hardware=503},
        @{status='in_progress';ReleasePhase='verify'},
        @{status='completed';conclusion='success';updated_at=[DateTimeOffset]::UtcNow}
    )
    $frames[52L]=@(
        @{status='waiting';Gate='app'},
        @{status='in_progress';PrivateRunId='502'},
        @{status='in_progress';PrivateRunId='502'},
        @{status='in_progress';PrivateRunId='502';Hardware=502},
        @{status='in_progress';ReleasePhase='package'},
        @{status='waiting';Gate='setup'},
        @{status='in_progress';PrivateRunId='504';Hardware=504},
        @{status='completed';conclusion='success';updated_at=[DateTimeOffset]::UtcNow}
    )
    if ($LoginOutage) {
        # Drop four consecutive controller polls after dispatch and recover without resubmitting consent.
        foreach ($id in 51L,52L) {
            $sequence = $frames[$id]
            $frames[$id] = $sequence[0..1] + (@(@{LoginLost=$true})*4) + $sequence[2..($sequence.Count-1)]
        }
    }
    $testRunner.Stopped=$false
    Invoke-SigningRounds @() @($first,$second) $factory 'sample/coordinator'
    Assert ($script:started -eq 1 -and $testRunner.Stopped) 'Expected one listener, through cleanup.'
    Assert (@($trace | Where-Object { $_ -like '*another session*' }).Count -eq 2) 'Expected one scoped connection-conflict trace for each selected release.'
    Assert (($posts -join ',') -ceq 'sample/first:app,sample/second:app,sample/first:setup,sample/second:setup') "Wrong signing order: $($posts -join ', '); $($trace -join ' / ')"
    Assert (@($records | Where-Object { $_.phase -ceq 'complete' -and $_.conclusion -ceq 'success'}).Count -eq 2) 'Terminal progress not associated with both attempts.'
    Assert (@($records | Where-Object { $_.phase -ceq 'dispatch' -and $_.batch -ceq 'app' -and $_.approvedAt }).Count -eq 2) 'Missing confirmed approval time.'
    Assert (!($trace | Where-Object { $_ -notmatch '^sample/(first|second) ' })) 'Trace events lost their release identity.'
    if ($LoginOutage) {
        Assert (($trace -like '*lost its GitHub login*').Count -eq 2) 'The controller did not report each scoped login outage once.'
        Assert (($trace -like '*Authenticated release monitoring has resumed*').Count -eq 2) 'The controller did not report login recovery.'
    }
}

function Test-PickupDiagnostics {
    $testItem = Get-SelectedQueueItem @() 'sample/first' 51L 2
    $lane = @{Item=$testItem;Progress=@{lastRank=-1; privateRunId=701L}}
    $server = @{calls=0; report=@{id=11; name='DESKTOP'; status='online'; busy=$false}}
    function Invoke-QueueGitHub($Path) {
        Assert ($Path -ceq 'repos/sample/coordinator/actions/runners/11') 'A runner status query was not bound to the local registration.'
        $server.calls++
        $server.report
    }
    $listener = @{ SigningOutput=@{} }
    $controller = @{Coordinator='sample/coordinator';Runner=$listener;Registration=@{agentId=11;agentName='DESKTOP'}}
    $status = @{ QueuedSince=[DateTimeOffset]::UtcNow; AssignedRunner=0L; JobStatus='queued' }
    Update-QueuedSigningProgress $lane $controller $status
    Assert ($server.calls -eq 0) 'Early pickup triggered a runner status request.'
    $status.QueuedSince = $status.QueuedSince.AddMinutes(-5)
    Update-QueuedSigningProgress $lane $controller $status
    Assert ($server.calls -eq 1 -and $records[-1].privateRunId -eq 701 -and $records[-1].diagnostic -like '*unassigned*online and idle*') 'Missing scoped pickup diagnosis.'
    $previousCount=$records.Count
    Update-QueuedSigningProgress $lane $controller $status
    Assert ($server.calls -eq 1 -and $records.Count -eq $previousCount) 'Pickup diagnostics were not rate-limited.'
    $listener.StandardOutput = [IO.StringReader]::new("A session for this runner already exists. Private detail to omit.")
    $listener.StandardError = [IO.StringReader]::new('')
    $listener.SigningOutput.Out = $listener.StandardOutput.ReadLineAsync()
    Read-SigningRunnerConnection $listener
    Update-QueuedSigningProgress $lane $controller $status
    Assert ($server.calls -eq 1 -and $records[-1].diagnostic -like '*another session*' -and $records[-1].diagnostic -notlike '*Private detail*') 'Runner conflicts must appear immediately and omit raw output.'
    $listener.StandardOutput = [IO.StringReader]::new('2026-12-19 04:25:28Z: Listening for Jobs')
    $listener.SigningOutput.Out = $listener.StandardOutput.ReadLineAsync()
    Read-SigningRunnerConnection $listener
    Update-QueuedSigningProgress $lane $controller $status
    Assert ($records[-1].diagnostic -like '*since reported listening*') 'Conflict recovery was not observable.'
}

function Test-ApprovalFailure {
    foreach ($mode in 'lost','forbidden') {
        $controller = @{Session=[Guid]::NewGuid().ToString('N'); Coordinator='sample/coordinator'; Sink=$EventSink}
        $lane = New-ReviewLane @() $first
        $controller.Lanes=@($lane)
        $box=@{posts=0}
        function Get-SigningQueueRun { @{status='waiting';run_attempt=2} }
        function Get-SigningGate { @{Batch='app';ArtifactId=600L} }
        function Submit-SigningGate($item,$decision,$ExpectedArtifactId,$Receipt) {
            $box.posts++
            $Receipt.Posting=$true
            if ($mode -ceq 'lost') { throw 'Network transport error.' }
            throw 'API returned forbidden (HTTP 403)'
        }
        try {
            Update-ReviewLane $lane $controller
            if ($mode -ceq 'lost') {
                Update-ReviewLane $lane $controller
                Assert ($lane.Admission -and $lane.Unconfirmed -and !$lane.Progress.approvedAt) 'Unconfirmed approval was acknowledged or resubmitted.'
            } else {
                Assert ($lane.Done -and !$lane.Admission -and !$lane.Progress.approvedAt) 'Definitive approval refusal kept hardware admission.'
            }
            Assert ($box.posts -eq 1) 'A failed approval was unexpectedly retried.'
        } finally {
            Stop-ReviewLane $lane
            $lane.Progress.channel.View.Dispose(); $lane.Progress.channel.Map.Dispose()
        }
    }
}

function Test-HostedFallback {
    $controller = @{Session=[Guid]::NewGuid().ToString('N'); Coordinator='sample/coordinator'; Sink=$EventSink}
    $lane = New-ReviewLane @() $first
    $controller.Lanes=@($lane)
    $lane.Progress.channel=New-SigningProgressChannel
    $lane.First=$false; $lane.Expected=$null
    $lane.Admission=New-RoundAdmission $controller.Session $lane.Item 600L $lane.Progress.channel.Name
    Confirm-RoundDispatch $lane.Admission 702L $controller.Coordinator
    $lane.PrivateRun=702L
    function Get-SigningQueueRun { @{status='in_progress';run_attempt=2;BridgeConclusion='success';ReleasePhase='package'} }
    function Get-PrivateSigningProgress { throw 'Status temporarily unavailable' }
    try {
        Update-ReviewLane $lane $controller
        Assert (!$lane.Admission -and $lane.Expected -ceq 'setup' -and $lane.Progress.lastPhase -ceq 'package') 'The private status outage stranded an already completed round.'
    } finally {
        Stop-ReviewLane $lane
        $lane.Progress.channel.View.Dispose(); $lane.Progress.channel.Map.Dispose()
    }
}

function Test-CancelSigningRound {
    # Load the shipped adapter operation without entering its live CLI or git startup path.
    $ast = [Management.Automation.Language.Parser]::ParseFile((Resolve-Path "$PSScriptRoot/../tools/GuiWorker.ps1"),[ref]$null,[ref]$null)
    $function = $ast.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -ceq 'Stop-SelectedRemoteSigning' },$false)
    . ([scriptblock]::Create($function.Extent.Text))
    . "$PSScriptRoot/../template/signer/SigningQueue.ps1"
    $coordinatorName='sample/coordinator'; $Repository='sample/first'; $RunId=51L; $Attempt=2; $Sha='a'*40; $Batch='app'; $PrivateRunId=701L
    $workerParameters=@{}; $project=@{repository=$Repository; workflow='release.yml'; batches=@{app=@('sample.exe');setup=@('setup.exe')}}
    $source=@{id=51L;run_attempt=2;head_sha=$Sha;status='in_progress';repository=@{full_name=$Repository};head_repository=@{full_name=$Repository}
        head_branch='main';event='workflow_dispatch';path='.github/workflows/release.yml'}
    $private=@{id=701L;run_attempt=1;repository=@{full_name=$coordinatorName};path='.github/workflows/sign.yml';head_branch='main'
        event='workflow_dispatch';display_title='sample/first 51/2 app';status='queued'}
    $bridge=@{name='sign-app / request';run_id=51L;run_attempt=2;status='in_progress';steps=@(@{name='Wait for this exact signing run 701'})}
    $writes=[Collections.Generic.List[string]]::new()
    function Invoke-QueueGitHub($Path,$Method) {
        if ($Method -ceq 'POST') { $writes.Add($Path); return }
        if ($Path -ceq 'repos/sample/first/actions/runs/51') { return $source }
        if ($Path -ceq 'repos/sample/coordinator/actions/runs/701') { return $private }
        throw 'Unexpected path.'
    }
    function Get-QueuePages { $bridge }
    function Send-Trace {}
    foreach ($case in 'round','replaced','wrong_sha','new_private','closed','pre_dispatch','other_coordinator','other_workflow','late_private','other_attempt','unlisted') {
        $old=$bridge.steps[0].name
        try {
            switch ($case) {
                round { $Batch='setup' }
                replaced { $source.run_attempt=3 }
                wrong_sha { $Sha='b'*40 }
                new_private { $PrivateRunId=700L }
                closed { $source.status='completed' }
                pre_dispatch { $bridge.steps[0].name='Request signing' }
                other_coordinator { $private.repository.full_name='other/coordinator' }
                other_workflow { $private.path='.github/workflows/other.yml' }
                late_private { $private.display_title='sample/first 51/2 setup' }
                other_attempt { $bridge.run_attempt=3 }
                unlisted { $Repository='other/source' }
            }
            Expect-Failure { Stop-SelectedRemoteSigning @($project) }
        } finally {
            $Batch='app'; $source.run_attempt=2; $Sha=$source.head_sha; $PrivateRunId=701L; $source.status='in_progress'
            $bridge.steps[0].name=$old; $private.repository.full_name=$coordinatorName; $private.path='.github/workflows/sign.yml'
            $private.display_title='sample/first 51/2 app'; $bridge.run_attempt=2; $Repository='sample/first'
        }
    }
    Assert (!$writes.Count) 'Ineligible cancellation wrote to GitHub.'
    Stop-SelectedRemoteSigning @($project)
    Assert ($writes.Count -eq 1 -and $writes[0] -ceq 'repos/sample/coordinator/actions/runs/701/cancel') 'Cancelled something other than the exact queued private run.'
}

function Test-ControllerChecks($permit,$ipc) {
    $fixture = [IO.Directory]::CreateTempSubdirectory('signbouncer-source-round-')
    try {
        foreach ($file in 'SigningRounds.ps1','SigningAdmission.ps1') {
            Copy-Item -LiteralPath "$PSScriptRoot/../template/signer/$file" -Destination $fixture.FullName
        }
        # The real helper process receives only its controller's selection. No network, card or stored login.
        @'
function Invoke-ControllerSourceCheck($Item) {
    if ($Item.Repository -cne 'sample/first' -or $Item.Project.repository -cne $Item.Repository -or $Item.Project.workflow -cne 'release.yml' -or
        $Item.RunId -ne 51 -or $Item.Attempt -ne 2 -or $Item.Sha -cne ('a'*40) -or $Item.Ref -cne 'main' -or $Item.Number -ne 51 -or $env:GH_TOKEN) {
        throw 'Unexpected controller selection or credentials.'
    }
    [IO.File]::AppendAllText("$PSScriptRoot/requests.txt", '1')
    switch ([IO.File]::ReadAllText("$PSScriptRoot/outcome.txt")) {
        verified { return @{status='verified';ref=$Item.Ref;number=$Item.Number} }
        anonymous { return @{status='anonymous'} }
        mismatch { return @{status='verified';ref='v1.2.3';number=$Item.Number} }
        denied { throw 'Unvetted diagnostic that must not reach the Trace.' }
    }
}
'@ | Set-Content -LiteralPath (Join-Path $fixture.FullName 'LiveSourceRun.ps1')
        . (Join-Path $fixture.FullName 'SigningRounds.ps1')
        $env:SIGNBOUNCER_SOURCE_CHECK='1'
        $env:SOURCE_REF='main';$env:SOURCE_RUN_NUMBER='51';$env:REQUEST_DEADLINE=[string][DateTimeOffset]::UtcNow.AddMinutes(2).ToUnixTimeSeconds()
        $env:GH_TOKEN='fixture-ci-token'
        $EventSink = { param($message,$at) $trace.Add($message) }
        foreach ($step in 'verified','anonymous','mismatch','denied') {
            $worker = [PowerShell]::Create()
            $check = {
                param($admissionScript)
                $ErrorActionPreference='Stop'
                . $admissionScript
                $sourceRepository='sample/first'
                function Assert-RequestTime($deadline) {
                    if ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() -ge [long]$deadline) { throw 'Expired fixture.' }
                }
                try { Request-ControllerSourceCheck } catch { 'failed' }
            }
            try {
                [IO.File]::WriteAllText((Join-Path $fixture.FullName 'outcome.txt'),$step)
                $null=$worker.AddScript($check).AddArgument((Join-Path $fixture.FullName 'SigningAdmission.ps1'))
                $pending=$worker.BeginInvoke()
                $clock=[Diagnostics.Stopwatch]::StartNew()
                while (!$pending.IsCompleted -and $clock.Elapsed.TotalSeconds -lt 10) {
                    Update-ControllerSourceCheck $permit
                    [Threading.Thread]::Sleep(20)
                }
                Assert $pending.IsCompleted 'Controller handshake did not finish.'
                $expected = if ($step -cin 'verified','anonymous') { $step } else { 'failed' }
                Assert (($worker.EndInvoke($pending) -join '') -ceq $expected) "Wrong controller answer for $step."
            } finally { $worker.Stop(); $worker.Dispose() }
        }
        Assert ([IO.File]::ReadAllText((Join-Path $fixture.FullName 'requests.txt')) -ceq '1111') 'A source check was reused or repeated.'
        Assert ($trace -like '*checking the public source anonymously*') 'The login fallback was not visible in Trace.'
        Assert (!($trace -like '*Unvetted diagnostic*')) 'A raw controller diagnostic leaked into the Trace.'
        $env:SOURCE_REF='v1.0.0'
        Expect-Failure { Request-ControllerSourceCheck }
        $env:SOURCE_REF='main'
        $env:SIGNBOUNCER_SOURCE_CHECK=$null
        Assert ((Request-ControllerSourceCheck) -ceq 'legacy') 'An older controller could not use its standard public checks.'
        $env:SIGNBOUNCER_SOURCE_CHECK='1'
        Set-StopSigningRound $ipc app
        Expect-Failure { Assert-HardwareRoundAdmission -CheckStop }
        Expect-Failure { Request-ControllerSourceCheck }
        $ipc.View.Write(88,[int]0) # Restore the fixture for the existing scoped-cancellation assertions.

        $unavailable = [InvalidOperationException]::new('Account signed out')
        $unavailable.Data['SignBouncerLoginUnavailable']=$true
        Assert (Test-BoundLoginOutage @{Admission=$permit} $unavailable) 'A bound signing job was stopped for a lost login.'
        Assert (!(Test-BoundLoginOutage @{Admission=$null} $unavailable)) 'A lost login could approve a new round.'
        Assert (!(Test-BoundLoginOutage @{Admission=$permit} ([InvalidOperationException]::new('HTTP 404')))) 'An actual refusal was ignored.'
        $bound=$permit.BoundAt
        try {
            $permit.BoundAt=$bound.AddMinutes(-51)
            Assert (!(Test-BoundLoginOutage @{Admission=$permit} $unavailable)) 'An expired admission kept running.'
        } finally { $permit.BoundAt=$bound }
    } finally {
        if ($fixture.Parent.FullName -eq [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetTempPath()) -and $fixture.Name.StartsWith('signbouncer-source-round-')) {
            Remove-Item -LiteralPath $fixture.FullName -Recurse -Force
        }
    }
}
$vars = @{}
foreach ($key in 'SIGNBOUNCER_REVIEW_SESSION','SOURCE_RUN','SOURCE_ATTEMPT','SOURCE_SHA','BATCH','INPUT_ARTIFACT','GITHUB_RUN_ID','GITHUB_RUN_ATTEMPT','SIGNBOUNCER_PROGRESS_CHANNEL','SIGNBOUNCER_SOURCE_CHECK','SOURCE_REF','SOURCE_RUN_NUMBER','REQUEST_DEADLINE','GH_TOKEN') {
    $vars[$key] = [Environment]::GetEnvironmentVariable($key)
}
try {
    $script:neverReady=$true
    try {
        Expect-Failure { Invoke-SigningRounds @() @($first,$second) $factory 'sample/coordinator' -StartupTimeout ([timespan]::Zero) }
        Assert (!$posts.Count -and !$counts.Count -and $testRunner.Stopped) 'An unready or conflicting runner submitted an approval or was left running.'
    } finally { $script:neverReady=$false }
    Run-OverlapFixture
    Run-OverlapFixture -LoginOutage
    $script:loseReply=$true
    Run-OverlapFixture
    $item = Get-SelectedQueueItem @() 'sample/first' 51L 2
    $sourceRepository = $item.Repository
    $env:SIGNBOUNCER_REVIEW_SESSION = [Guid]::NewGuid().ToString('N')
    $env:SOURCE_RUN='51';$env:SOURCE_ATTEMPT='2';$env:SOURCE_SHA=$item.Sha;$env:BATCH='app';$env:INPUT_ARTIFACT='800'
    $env:GITHUB_RUN_ID='701';$env:GITHUB_RUN_ATTEMPT='1'
    $ipc = New-SigningProgressChannel
    $channel = $ipc.Name
    $permit = New-RoundAdmission $env:SIGNBOUNCER_REVIEW_SESSION $item 800 $channel
    try {
        Expect-Failure { Assert-HardwareRoundAdmission }
        Confirm-RoundDispatch $permit 701 'sample/coordinator'
        Assert-HardwareRoundAdmission
        Assert ($env:SIGNBOUNCER_PROGRESS_CHANNEL -ceq $channel) 'Selected the wrong status/control channel.'
        Test-ControllerChecks $permit $ipc
        foreach ($key in 'BATCH','SOURCE_RUN','SOURCE_ATTEMPT','SOURCE_SHA','GITHUB_RUN_ID','GITHUB_RUN_ATTEMPT','INPUT_ARTIFACT') {
            $v = [Environment]::GetEnvironmentVariable($key)
            $wrong = switch ($key) { BATCH {'setup'} SOURCE_SHA {'f'*40} default {'9'} }
            [Environment]::SetEnvironmentVariable($key,$wrong)
            try { Expect-Failure { Assert-HardwareRoundAdmission } } finally { [Environment]::SetEnvironmentVariable($key,$v) }
        }
        $sourceRepository='sample/second'
        Expect-Failure { Assert-HardwareRoundAdmission }
        $sourceRepository=$item.Repository
        $wrongStop = Get-DispatchedStopName 'sample/coordinator' $item.Repository 51 2 $item.Sha 'app' 702
        Request-LocalRoundStop $wrongStop 'app'
        Assert (!(Test-StopSigningRound $ipc.View 'app')) 'Another private dispatch could stop this round.'
        $rightStop = Get-DispatchedStopName 'sample/coordinator' $item.Repository 51 2 $item.Sha 'app' 701
        Request-LocalRoundStop $rightStop 'app'
        Assert ((Test-StopSigningRound $ipc.View 'app') -and !(Test-StopSigningRound $ipc.View 'setup')) 'Stopping an app round did not respect its boundary.'
    } finally { Close-RoundAdmission $permit; $ipc.View.Dispose(); $ipc.Map.Dispose() }
    Expect-Failure { Assert-HardwareRoundAdmission }
    Expect-Failure { Request-ControllerSourceCheck }
    Test-PickupDiagnostics
    Test-ApprovalFailure
    Test-HostedFallback
    Test-CancelSigningRound
    Write-Host 'Listener readiness, release overlap, scoped admission, fresh controller source checks, login fallback and recovery, cancellation and revocation passed.'
} finally { foreach ($key in $vars.Keys) { [Environment]::SetEnvironmentVariable($key,$vars[$key]) } }
