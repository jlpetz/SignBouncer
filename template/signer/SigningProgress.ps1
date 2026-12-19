#requires -Version 7.6
# Informational IPC between one interactive selection and its hardware runner. This channel cannot grant consent.
# Layout (app followed by setup): original timestamp slots 0..63, diagnostics 64..71, delay timestamps 72..87, stop flags 88..95.
function New-SigningProgressChannel {
    $name = 'SignBouncer-Progress-' + [Guid]::NewGuid().ToString('N')
    $map = [IO.MemoryMappedFiles.MemoryMappedFile]::CreateNew($name, 96)
    try {
        return @{ Name=$name; Map=$map; View=$map.CreateViewAccessor(0, 96); Read=@{} }
    } catch { $map.Dispose(); throw }
}

function Get-SigningDiagnosticMessage([uint32]$Code) {
    switch ($Code) {
        0 { return }
        1 { return 'SignTool could not sign the approved files. Open the sign job in the private coordinator for the SignTool error.' }
        2 { return 'No signing key was detected in this Windows session. Reconnect the key, check Signing Key/Cert, then retry this signing job.' }
        3 { return 'The expected queue certificate was not on the detected card. Check the key and fingerprint in Setup → Queue certificate before retrying.' }
        4 { return 'Windows could not read the card before signing. Check the key on its physical PC. For Remote Desktop, reconnect with smart-card redirection enabled, then retry this signing job.' }
        5 { return 'The smart-card reader check timed out before signing. Check the key on its physical PC, reconnect Remote Desktop if used, then retry this signing job.' }
        6 { return 'The operator stopped this signing round for recovery. Check the key and retry the retained signing job in Waiting.' }
        7 { return 'Windows is still releasing the previous signing process. Reconnect the key before retrying. Another signing round remains blocked until the process exits.' }
        8 { return 'SignTool exited but Windows kept its output open. The worker discarded this signing result. Check the key and retry the retained signing job.' }
        0x80090009u { return 'Windows rejected the flags for opening the smart-card provider (NTE_BAD_FLAGS, 0x80090009). Update the app and its worker files, then check Signing Key/Cert.' }
        0x80100004u {
            return 'Windows reported an invalid smart-card parameter (0x80100004). If you are using RDP, check smart-card redirection and the Yubico minidriver on the remote host. See the Remote Desktop section of the SignBouncer README.'
        }
        0x8010006Bu { return 'Windows reported an incorrect smart-card PIN (0x8010006B). Check the PIN before retrying. Further incorrect entries can block the PIN.' }
        0x8010006Cu { return 'Windows reported that the smart-card PIN is blocked (0x8010006C). Follow the PIN recovery instructions from your key provider before retrying.' }
        default { return ('Windows returned smart-card error 0x{0:X8}. Check Signing Key/Cert in the signing session before retrying.' -f $Code) }
    }
}

function Open-LocalSigningProgress {
    $name = $env:SIGNBOUNCER_PROGRESS_CHANNEL
    if ($name -cnotmatch '\ASignBouncer-Progress-[a-f0-9]{32}\z') { return }
    $map = $null
    try {
        $map = [IO.MemoryMappedFiles.MemoryMappedFile]::OpenExisting($name, [IO.MemoryMappedFiles.MemoryMappedFileRights]::ReadWrite)
        # Request known lengths explicitly. A whole-map view can report the rounded-up page length on Windows.
        foreach ($length in 96,72,64) {
            try { return ,$map.CreateViewAccessor(0, $length) } catch { continue }
        }
    } catch {
        Write-Verbose 'The desktop signing progress channel is unavailable.'
    } finally { if ($map) { $map.Dispose() } }
}

function Set-StopSigningRound($Channel, [ValidateSet('app','setup')]$Batch) {
    if (!$Channel -or $Channel.View.Capacity -lt 96) { throw 'This signing worker does not support stopping an individual round.' }
    $Channel.View.Write($(if ($Batch -ceq 'setup') { 92 } else { 88 }), [int]1)
}

function Test-StopSigningRound($View, [ValidateSet('app','setup')]$Batch) {
    $View -and $View.Capacity -ge 96 -and $View.ReadInt32($(if ($Batch -ceq 'setup') { 92 } else { 88 })) -ne 0
}

function Set-LocalSigningProgress([ValidateSet('app','setup')]$Batch, [ValidateSet('ready','recheck','sign','delayed','stopping')]$Phase, [uint32]$DiagnosticCode = 0) {
    $view = Open-LocalSigningProgress
    if (!$view) { return }
    try {
        $second = $Batch -ceq 'setup'
        if ($Phase -ceq 'delayed') {
            if ($view.Capacity -ge 88) { $view.Write($(if ($second) { 80 } else { 72 }), [DateTime]::UtcNow.Ticks) }
            return
        }
        $slot = [Array]::IndexOf(@('ready','recheck','sign','stopping'), $Phase)
        if ($second) { $slot += 4 }
        if ($Phase -ceq 'stopping' -and $DiagnosticCode -and $view.Capacity -ge 72) {
            # Write the detail before the timestamp that tells the desktop this slot is ready.
            $view.Write($(if ($second) { 68 } else { 64 }), $DiagnosticCode)
        }
        $view.Write(8 * $slot, [DateTime]::UtcNow.Ticks)
    } finally { $view.Dispose() }
}

function Send-SigningProgress($State, $Item, [string]$Phase, $At, $Conclusion, [string]$Diagnostic) {
    if (!$ProgressSink -or !$Phase) { return }
    $round = if ($Item.Batch -ceq 'setup') { 2 } else { 1 }
    $phases = @('check','dispatch','validate','queued','prepare','ready','recheck','sign','delayed','stopping','return','package','verify','publish','complete')
    $rank = 100 * $round + [Array]::IndexOf($phases, $Phase)
    if ($rank -le $State.lastRank) {
        # A renewal boundary crossed during confirmation legitimately asks for fresh consent.
        $renewedPrompt = $Phase -ceq 'ready' -and $State.lastPhase -ceq 'recheck'
        $newDetail = $Phase -ceq 'stopping' -and $State.lastPhase -ceq 'stopping' -and $Diagnostic -and !$State.lastDiagnostic
        $pickup = $Phase -ceq 'queued' -and $State.lastPhase -ceq 'queued' -and $Diagnostic -and $Diagnostic -cne $State.lastDiagnostic
        if ($State.lastBatch -cne $Item.Batch -or !($renewedPrompt -or $newDetail -or $pickup)) { return }
    }
    $State.lastRank = $rank
    $State.lastPhase = $Phase
    $State.lastBatch = $Item.Batch
    $State.lastDiagnostic = $Diagnostic
    $when = if ($At) { [DateTimeOffset]$At } else { [DateTimeOffset]::UtcNow }
    $record = @{ type='progress'; repository=$Item.Repository; runId=[long]$Item.RunId; attempt=[int]$Item.Attempt
        batch=$Item.Batch; phase=$Phase; at=$when.ToUniversalTime().ToString('o') }
    if ($State.approvedAt) { $record.approvedAt = $State.approvedAt.ToString('o') }
    if ($State.privateRunId) { $record.privateRunId = [long]$State.privateRunId }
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
    $changed = foreach ($phase in 'ready','recheck','sign','stopping','delayed') {
        if ($phase -ceq 'delayed') {
            if ($channel.View.Capacity -lt 88) { continue }
            $offset = if ($Item.Batch -ceq 'setup') { 80 } else { 72 }
        }
        $ticks = $channel.View.ReadInt64($offset)
        $offset += 8
        $key = "$($Item.Batch)/$phase"
        if ($ticks -gt 0 -and $ticks -le [DateTime]::UtcNow.AddMinutes(1).Ticks -and $ticks -ne $channel.Read[$key]) {
            $channel.Read[$key] = $ticks
            [pscustomobject]@{ Phase = $phase; Ticks = $ticks }
        }
    }
    foreach ($event in ($changed | Sort-Object Ticks)) {
        $diagnostic = if ($event.Phase -ceq 'delayed') {
            'SignTool is still running after 60 seconds. Check for a Windows Security prompt on the signing PC and the Remote Desktop client. Keep waiting if you expect a prompt, or stop this round to reconnect the key.'
        } elseif ($event.Phase -ceq 'stopping' -and $channel.View.Capacity -ge 72) {
            $detailOffset = if ($Item.Batch -ceq 'setup') { 68 } else { 64 }
            Get-SigningDiagnosticMessage ($channel.View.ReadUInt32($detailOffset))
        }
        Send-SigningProgress $State $Item $event.Phase ([DateTimeOffset]::new($event.Ticks, [TimeSpan]::Zero)) -Diagnostic $diagnostic
        if ($diagnostic) { Write-SigningEvent $diagnostic }
    }
}
