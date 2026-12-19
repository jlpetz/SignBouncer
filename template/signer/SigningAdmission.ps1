#Requires -Version 7.6
# An interactive controller creates one mapping for each approved round. The hardware job has read access only.
# The mapping exists under a fresh per-listener name and is closed on completion, cancellation or controller exit.
# Its first 8 bytes are zero until the source bridge names the exact private run that GitHub dispatched.
function Get-RoundAdmissionName([string]$Session, [string]$Repository, [string]$Run, [string]$Attempt, [string]$Sha, [string]$Batch) {
    if ($Session -cnotmatch '\A[a-f0-9]{32}\z' -or $Repository -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9][A-Za-z0-9_.-]*\z' -or
        $Run -cnotmatch '\A[1-9][0-9]{0,18}\z' -or $Attempt -cnotmatch '\A[1-9][0-9]{0,8}\z' -or
        $Sha -cnotmatch '\A[a-f0-9]{40}\z' -or $Batch -cnotin 'app','setup') {
        throw 'Invalid signing round identity.'
    }
    $bytes = [Text.Encoding]::ASCII.GetBytes("$Repository#$Run#$Attempt#$Sha#$Batch")
    $digest = [Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData($bytes))
    "SignBouncer-Round-$Session-$digest"
}

function New-RoundAdmission([string]$Session, $Item, [long]$Artifact, [string]$Channel) {
    if ($Artifact -le 0 -or $Channel -cnotmatch '\ASignBouncer-Progress-([a-f0-9]{32})\z') { throw 'Missing approved artifact or progress channel.' }
    $channelBytes = [Convert]::FromHexString($Matches[1])
    $name = Get-RoundAdmissionName $Session $Item.Repository $Item.RunId $Item.Attempt $Item.Sha $Item.Batch
    # Preserve the v0.2.8 header. The worker can write only a challenge in the separate request map.
    # The reply holds the controller's reviewed ref/run number hash (32), verdict (64) and answered nonce (72).
    $request=$requests=$view=$null
    $map = [IO.MemoryMappedFiles.MemoryMappedFile]::CreateNew($name, 80)
    try {
        $view = $map.CreateViewAccessor(0,80)
        $view.Write(8,$Artifact)
        $view.WriteArray(16,$channelBytes,0,$channelBytes.Length)
        $identity = Get-SourceRefDigest $Item.Ref $Item.Number
        $view.WriteArray(32,$identity,0,32)
        $requests = [IO.MemoryMappedFiles.MemoryMappedFile]::CreateNew("$name-SourceRequest",8)
        $request = $requests.CreateViewAccessor(0,8)
        return @{Map=$map;View=$view;PrivateRun=0L; StopRoute=$null; Item=$Item.PSObject.Copy(); Channel=$Channel
            Requests=$requests; Request=$request; Nonce=0L; Query=$null}
    } catch {
        if ($request) { $request.Dispose() }; if ($requests) { $requests.Dispose() }
        if ($view) { $view.Dispose() }; $map.Dispose(); throw
    }
}

function Get-SourceRefDigest([string]$Ref,[string]$Number) {
    if (!$Ref -or $Number -cnotmatch '\A[1-9][0-9]{0,18}\z') { throw 'The public release ref or build number is missing.' }
    return ,([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes("$Number/$Ref")))
}

# A second GUI operation can stop just the native operation after GitHub accepts cancellation of this private run.
# The coordinator, source identity and immutable private dispatch ID all contribute to its name.
function Get-DispatchedStopName([string]$Coordinator, [string]$Repository, [long]$Run, [int]$Attempt, [string]$Sha, [string]$Batch, [long]$PrivateRun) {
    $key = "$Coordinator#$Repository#$Run#$Attempt#$Sha#$Batch#$PrivateRun"
    'SignBouncer-Stop-' + [Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData([Text.Encoding]::ASCII.GetBytes($key)))
}

function Confirm-RoundDispatch($Admission, [long]$PrivateRun, [string]$Coordinator) {
    if ($PrivateRun -lt 1 -or ($Admission.PrivateRun -and $Admission.PrivateRun -ne $PrivateRun)) {
        throw 'The private run for the approved signing round changed.'
    }
    if ($Admission.PrivateRun) { return }
    $item = $Admission.Item
    $name = Get-DispatchedStopName $Coordinator $item.Repository $item.RunId $item.Attempt $item.Sha $item.Batch $PrivateRun
    $route = [IO.MemoryMappedFiles.MemoryMappedFile]::CreateNew($name,16)
    try {
        $view = $route.CreateViewAccessor(0,16)
        try { $view.WriteArray(0,[Convert]::FromHexString($Admission.Channel.Substring('SignBouncer-Progress-'.Length)),0,16) }
        finally { $view.Dispose() }
        $Admission.View.Write(0,$PrivateRun)
        $Admission.PrivateRun = $PrivateRun
        $Admission.BoundAt = [DateTimeOffset]::UtcNow
        $Admission.StopRoute = $route
    } catch { $route.Dispose(); throw }
}

function Request-LocalRoundStop([string]$Name,[string]$Batch) {
    $route = $null
    $progress = $null
    try {
        $route = [IO.MemoryMappedFiles.MemoryMappedFile]::OpenExisting($Name,[IO.MemoryMappedFiles.MemoryMappedFileRights]::Read)
        $view = $route.CreateViewAccessor(0,16,[IO.MemoryMappedFiles.MemoryMappedFileAccess]::Read)
        try { $id = [byte[]]::new(16); $null = $view.ReadArray(0,$id,0,16) } finally { $view.Dispose() }
        $progress = [IO.MemoryMappedFiles.MemoryMappedFile]::OpenExisting(('SignBouncer-Progress-' + [Convert]::ToHexStringLower($id)))
        $view = $progress.CreateViewAccessor(0,96)
        try { Set-StopSigningRound @{View=$view} $Batch } finally { $view.Dispose() }
    } catch [IO.FileNotFoundException] {
        # The runner may be on another PC, the controller may have closed, or GitHub may already have cancelled the job.
    } finally { if ($progress) { $progress.Dispose() }; if ($route) { $route.Dispose() } }
}

function Close-RoundAdmission($Admission) {
    if ($Admission) {
        try { $Admission.View.Write(0,-1L) } finally {
            $Admission.Request.Dispose()
            $Admission.Requests.Dispose()
            if ($Admission.StopRoute) { $Admission.StopRoute.Dispose() }
            $Admission.View.Dispose()
            $Admission.Map.Dispose()
            if ($Admission.Query) { Stop-ControllerSourceQuery $Admission.Query }
        }
    }
}

function Request-ControllerSourceCheck {
    if (!$env:SIGNBOUNCER_SOURCE_CHECK) { return 'legacy' }
    if ($env:SIGNBOUNCER_SOURCE_CHECK -cne '1') { throw 'Unknown signing controller source-check protocol.' }
    Assert-HardwareRoundAdmission
    Assert-RequestTime $env:REQUEST_DEADLINE
    $name = Get-RoundAdmissionName $env:SIGNBOUNCER_REVIEW_SESSION $sourceRepository $env:SOURCE_RUN $env:SOURCE_ATTEMPT $env:SOURCE_SHA $env:BATCH
    $expected = Get-SourceRefDigest $env:SOURCE_REF $env:SOURCE_RUN_NUMBER
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $admission=$reply=$requests=$request=$progress=$stop=$nonce=$null
    try {
        $admission = [IO.MemoryMappedFiles.MemoryMappedFile]::OpenExisting($name,[IO.MemoryMappedFiles.MemoryMappedFileRights]::Read)
        $reply = $admission.CreateViewAccessor(0,80,[IO.MemoryMappedFiles.MemoryMappedFileAccess]::Read)
        $identity = [byte[]]::new(32)
        $null = $reply.ReadArray(32,$identity,0,32)
        if (![Security.Cryptography.CryptographicOperations]::FixedTimeEquals($expected,$identity)) {
            throw 'The controller reviewed a different public ref or build number.'
        }
        $requests = [IO.MemoryMappedFiles.MemoryMappedFile]::OpenExisting("$name-SourceRequest",[IO.MemoryMappedFiles.MemoryMappedFileRights]::ReadWrite)
        $request = $requests.CreateViewAccessor(0,8)
        $progress = [IO.MemoryMappedFiles.MemoryMappedFile]::OpenExisting($env:SIGNBOUNCER_PROGRESS_CHANNEL,[IO.MemoryMappedFiles.MemoryMappedFileRights]::Read)
        $stop = $progress.CreateViewAccessor(0,96,[IO.MemoryMappedFiles.MemoryMappedFileAccess]::Read)
        $stopOffset = if ($env:BATCH -ceq 'app') { 88 } else { 92 }
        do { $nonce = [BitConverter]::ToInt64([Security.Cryptography.RandomNumberGenerator]::GetBytes(8)) }
        while (!$nonce -or $nonce -eq $reply.ReadInt64(72) -or $nonce -eq $request.ReadInt64(0))
        $request.Write(0,$nonce)
        while ($true) {
            Assert-RequestTime $env:REQUEST_DEADLINE
            if ($reply.ReadInt64(0) -ne [long]$env:GITHUB_RUN_ID -or $stop.ReadInt32($stopOffset)) {
                throw 'The controller withdrew this signing round during the source check.'
            }
            if ($request.ReadInt64(0) -ne $nonce) { throw 'The local source check was superseded.' }
            if ($reply.ReadInt64(72) -eq $nonce) {
                $verdict = $reply.ReadInt32(64)
                Assert-HardwareRoundAdmission -CheckStop
                Assert-RequestTime $env:REQUEST_DEADLINE
                if ($verdict -eq 1) { return 'verified' }
                if ($verdict -eq 2) { return 'anonymous' }
                throw 'The controller could not verify the approved public source. See the release Trace.'
            }
            if ($clock.Elapsed.TotalSeconds -ge 90) { throw 'The signing controller timed out checking the public source.' }
            [Threading.Thread]::Sleep(100)
        }
    } finally {
        if ($stop) { $stop.Dispose() }; if ($progress) { $progress.Dispose() }
        if ($request) {
            if ($nonce -and $request.ReadInt64(0) -eq $nonce) { $request.Write(0,0L) }
            $request.Dispose()
        }
        if ($requests) { $requests.Dispose() }; if ($reply) { $reply.Dispose() }; if ($admission) { $admission.Dispose() }
    }
}

function Assert-HardwareRoundAdmission([switch]$Wait,[switch]$CheckStop) {
    $name = Get-RoundAdmissionName $env:SIGNBOUNCER_REVIEW_SESSION $sourceRepository $env:SOURCE_RUN $env:SOURCE_ATTEMPT $env:SOURCE_SHA $env:BATCH
    if ($env:GITHUB_RUN_ATTEMPT -cne '1' -or $env:GITHUB_RUN_ID -cnotmatch '\A[1-9][0-9]{0,18}\z' -or
        $env:INPUT_ARTIFACT -cnotmatch '\A[1-9][0-9]{0,18}\z') { throw 'The hardware job is missing its private run or input artifact identity.' }
    $clock = [Diagnostics.Stopwatch]::StartNew()
    do {
        try { $map = [IO.MemoryMappedFiles.MemoryMappedFile]::OpenExisting($name,[IO.MemoryMappedFiles.MemoryMappedFileRights]::Read) }
        catch { throw 'This round has no active approval on this signing PC.' }
        try {
            $view = $map.CreateViewAccessor(0,32,[IO.MemoryMappedFiles.MemoryMappedFileAccess]::Read)
            try {
                $artifact = $view.ReadInt64(8)
                $privateRun = $view.ReadInt64(0)
                $channel = [byte[]]::new(16)
                $null = $view.ReadArray(16,$channel,0,16)
            } finally { $view.Dispose() }
        } finally { $map.Dispose() }
        if ([string]$artifact -cne $env:INPUT_ARTIFACT -or ($privateRun -and [string]$privateRun -cne $env:GITHUB_RUN_ID)) {
            throw 'The approved signing artifact or private run differs from this hardware job.'
        }
        if ($privateRun) {
            $env:SIGNBOUNCER_PROGRESS_CHANNEL = 'SignBouncer-Progress-' + [Convert]::ToHexStringLower($channel)
            if ($CheckStop -and $env:SIGNBOUNCER_SOURCE_CHECK -ceq '1') {
                $progress = [IO.MemoryMappedFiles.MemoryMappedFile]::OpenExisting($env:SIGNBOUNCER_PROGRESS_CHANNEL,[IO.MemoryMappedFiles.MemoryMappedFileRights]::Read)
                try {
                    $stop = $progress.CreateViewAccessor(0,96,[IO.MemoryMappedFiles.MemoryMappedFileAccess]::Read)
                    try {
                        if ($stop.ReadInt32($(if ($env:BATCH -ceq 'app') { 88 } else { 92 }))) { throw 'The operator stopped this signing round.' }
                    } finally { $stop.Dispose() }
                } finally { $progress.Dispose() }
            }
            return
        }
        if (!$Wait -or $clock.Elapsed.TotalMinutes -ge 4) { throw 'The public bridge has not confirmed this private dispatch on this PC.' }
        Assert-RequestTime $env:REQUEST_DEADLINE
        Start-Sleep -Milliseconds 250
    } while ($true)
}
