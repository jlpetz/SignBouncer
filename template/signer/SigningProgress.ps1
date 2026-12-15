#requires -Version 7.6
# Informational IPC between one interactive selection and its hardware runner. This channel cannot grant consent.
# The first 64 bytes keep the original four UTC timestamps per batch. The last eight hold a diagnostic ID per batch.
function New-SigningProgressChannel {
    $name = 'SignBouncer-Progress-' + [Guid]::NewGuid().ToString('N')
    $map = [IO.MemoryMappedFiles.MemoryMappedFile]::CreateNew($name, 72)
    try {
        return @{ Name=$name; Map=$map; View=$map.CreateViewAccessor(0, 72); Read=@{} }
    } catch { $map.Dispose(); throw }
}

function Get-SigningDiagnosticMessage([uint32]$Code) {
    switch ($Code) {
        0 { return }
        1 { return 'SignTool could not sign the approved files. Open the sign job in the private coordinator for the SignTool error.' }
        0x80100004u {
            return 'Windows reported an invalid smart-card parameter (0x80100004). If you are using RDP, check smart-card redirection and the Yubico minidriver on the remote host. See the Remote Desktop section of the SignBouncer README.'
        }
        0x8010006Bu { return 'Windows reported an incorrect smart-card PIN (0x8010006B). Check the PIN before retrying. Further incorrect entries can block the PIN.' }
        0x8010006Cu { return 'Windows reported that the smart-card PIN is blocked (0x8010006C). Follow the PIN recovery instructions from your key provider before retrying.' }
    }
}

function Set-LocalSigningProgress([ValidateSet('app','setup')]$Batch, [ValidateSet('ready','recheck','sign','stopping')]$Phase, [uint32]$DiagnosticCode = 0) {
    $name = $env:SIGNBOUNCER_PROGRESS_CHANNEL
    if ($name -cnotmatch '\ASignBouncer-Progress-[a-f0-9]{32}\z') { return }
    $map = $null
    $view = $null
    try {
        $map = [IO.MemoryMappedFiles.MemoryMappedFile]::OpenExisting($name, [IO.MemoryMappedFiles.MemoryMappedFileRights]::ReadWrite)
        $size = if ($DiagnosticCode) { 72 } else { 64 }
        try { $view = $map.CreateViewAccessor(0, $size) }
        catch {
            if ($size -eq 64) { throw }
            # A desktop using the original mapping still understands the stopping timestamp.
            $view = $map.CreateViewAccessor(0, 64)
        }
        $slot = [Array]::IndexOf(@('ready','recheck','sign','stopping'), $Phase)
        if ($Batch -ceq 'setup') { $slot += 4 }
        if ($Phase -ceq 'stopping' -and $DiagnosticCode -and $view.Capacity -ge 72) {
            # Publish the detail before the timestamp that tells the reader this slot is ready.
            $detailOffset = if ($Batch -ceq 'setup') { 68 } else { 64 }
            $view.Write($detailOffset, $DiagnosticCode)
        }
        $view.Write(8 * $slot, [DateTime]::UtcNow.Ticks)
    } catch {
        # An older or stopped desktop may have no mapping. Hardware authorization is independent.
        Write-Verbose 'The desktop signing progress channel is unavailable.'
    } finally {
        if ($view) { $view.Dispose() }
        if ($map) { $map.Dispose() }
    }
}

function Send-SigningProgress($State, $Item, [string]$Phase, $At, $Conclusion, [string]$Diagnostic) {
    if (!$ProgressSink -or !$Phase) { return }
    $round = if ($Item.Batch -ceq 'setup') { 2 } else { 1 }
    $phases = @('check','dispatch','validate','queued','prepare','ready','recheck','sign','stopping','return','package','verify','publish','complete')
    $rank = 100 * $round + [Array]::IndexOf($phases, $Phase)
    if ($rank -le $State.lastRank) {
        # A renewal boundary crossed during confirmation legitimately asks for fresh consent.
        $renewedPrompt = $Phase -ceq 'ready' -and $State.lastPhase -ceq 'recheck'
        $newDetail = $Phase -ceq 'stopping' -and $State.lastPhase -ceq 'stopping' -and $Diagnostic -and !$State.lastDiagnostic
        if ($State.lastBatch -cne $Item.Batch -or !($renewedPrompt -or $newDetail)) { return }
    }
    $State.lastRank = $rank
    $State.lastPhase = $Phase
    $State.lastBatch = $Item.Batch
    $State.lastDiagnostic = $Diagnostic
    $when = if ($At) { [DateTimeOffset]$At } else { [DateTimeOffset]::UtcNow }
    $record = @{ type='progress'; repository=$Item.Repository; runId=[long]$Item.RunId; attempt=[int]$Item.Attempt
        batch=$Item.Batch; phase=$Phase; at=$when.ToUniversalTime().ToString('o') }
    if ($State.approvedAt) { $record.approvedAt = $State.approvedAt.ToString('o') }
    if ($Diagnostic) { $record.diagnostic = $Diagnostic }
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
        $diagnostic = if ($event.Phase -ceq 'stopping' -and $channel.View.Capacity -ge 72) {
            $detailOffset = if ($Item.Batch -ceq 'setup') { 68 } else { 64 }
            Get-SigningDiagnosticMessage ($channel.View.ReadUInt32($detailOffset))
        }
        Send-SigningProgress $State $Item $event.Phase ([DateTimeOffset]::new($event.Ticks, [TimeSpan]::Zero)) -Diagnostic $diagnostic
        if ($diagnostic) { Write-SigningEvent $diagnostic }
    }
}
