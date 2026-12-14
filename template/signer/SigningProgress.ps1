#requires -Version 7.6
# Informational IPC between one interactive selection and its hardware runner. This channel cannot grant consent.
# The four 64-bit UTC ticks for each batch retain even short-lived stages between desktop polls.
function New-SigningProgressChannel {
    $name = 'SignBouncer-Progress-' + [Guid]::NewGuid().ToString('N')
    $map = [IO.MemoryMappedFiles.MemoryMappedFile]::CreateNew($name, 64)
    try {
        return @{ Name=$name; Map=$map; View=$map.CreateViewAccessor(); Read=@{} }
    } catch { $map.Dispose(); throw }
}

function Set-LocalSigningProgress([ValidateSet('app','setup')]$Batch, [ValidateSet('ready','recheck','sign','stopping')]$Phase) {
    $name = $env:SIGNBOUNCER_PROGRESS_CHANNEL
    if ($name -cnotmatch '\ASignBouncer-Progress-[a-f0-9]{32}\z') { return }
    $map = $null
    $view = $null
    try {
        $map = [IO.MemoryMappedFiles.MemoryMappedFile]::OpenExisting($name, [IO.MemoryMappedFiles.MemoryMappedFileRights]::ReadWrite)
        $view = $map.CreateViewAccessor(0, 64)
        $slot = [Array]::IndexOf(@('ready','recheck','sign','stopping'), $Phase)
        if ($Batch -ceq 'setup') { $slot += 4 }
        $view.Write(8 * $slot, [DateTime]::UtcNow.Ticks)
    } catch {
        # An older or stopped desktop may have no mapping. Hardware authorization is independent.
        Write-Verbose 'The desktop signing progress channel is unavailable.'
    } finally {
        if ($view) { $view.Dispose() }
        if ($map) { $map.Dispose() }
    }
}

function Send-SigningProgress($State, $Item, [string]$Phase, $At, $Conclusion) {
    if (!$ProgressSink -or !$Phase) { return }
    $round = if ($Item.Batch -ceq 'setup') { 2 } else { 1 }
    $phases = @('check','dispatch','validate','queued','prepare','ready','recheck','sign','stopping','return','package','verify','publish','complete')
    $rank = 100 * $round + [Array]::IndexOf($phases, $Phase)
    if ($rank -le $State.lastRank) {
        # A renewal boundary crossed during confirmation legitimately asks for fresh consent.
        if (!($Phase -ceq 'ready' -and $State.lastPhase -ceq 'recheck' -and $State.lastBatch -ceq $Item.Batch)) { return }
    }
    $State.lastRank = $rank
    $State.lastPhase = $Phase
    $State.lastBatch = $Item.Batch
    $when = if ($At) { [DateTimeOffset]$At } else { [DateTimeOffset]::UtcNow }
    $record = @{ type='progress'; repository=$Item.Repository; runId=[long]$Item.RunId; attempt=[int]$Item.Attempt
        batch=$Item.Batch; phase=$Phase; at=$when.ToUniversalTime().ToString('o') }
    if ($State.approvedAt) { $record.approvedAt = $State.approvedAt.ToString('o') }
    if ($Phase -ceq 'complete') {
        $record.conclusion = $Conclusion
        if ($At) { $record.finishedAt = $record.at }
    }
    & $ProgressSink $record
}

function Read-LocalSigningProgress($State, $Item) {
    $channel = $State.channel
    if (!$channel) { return }
    $offset = if ($Item.Batch -ceq 'setup') { 32 } else { 0 }
    $changed = foreach ($phase in 'ready','recheck','sign','stopping') {
        $ticks = $channel.View.ReadInt64($offset)
        $offset += 8
        $key = "$($Item.Batch)/$phase"
        if ($ticks -gt 0 -and $ticks -le [DateTime]::UtcNow.AddMinutes(1).Ticks -and $ticks -ne $channel.Read[$key]) {
            $channel.Read[$key] = $ticks
            [pscustomobject]@{ Phase = $phase; Ticks = $ticks }
        }
    }
    foreach ($event in ($changed | Sort-Object Ticks)) {
        Send-SigningProgress $State $Item $event.Phase ([DateTimeOffset]::new($event.Ticks, [TimeSpan]::Zero))
    }
}
