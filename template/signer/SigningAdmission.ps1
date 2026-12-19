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
    $map = [IO.MemoryMappedFiles.MemoryMappedFile]::CreateNew($name, 32)
    try {
        $view = $map.CreateViewAccessor(0,32)
        $view.Write(8,$Artifact)
        $view.WriteArray(16,$channelBytes,0,$channelBytes.Length)
        return @{Map=$map;View=$view;PrivateRun=0L; StopRoute=$null; Item=$Item.PSObject.Copy(); Channel=$Channel}
    } catch { if ($view) { $view.Dispose() }; $map.Dispose(); throw }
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
            if ($Admission.StopRoute) { $Admission.StopRoute.Dispose() }
            $Admission.View.Dispose()
            $Admission.Map.Dispose()
        }
    }
}

function Assert-HardwareRoundAdmission([switch]$Wait) {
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
            return
        }
        if (!$Wait -or $clock.Elapsed.TotalMinutes -ge 4) { throw 'The public bridge has not confirmed this private dispatch on this PC.' }
        Assert-RequestTime $env:REQUEST_DEADLINE
        Start-Sleep -Milliseconds 250
    } while ($true)
}
