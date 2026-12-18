#Requires -Version 7.6
# Runs in the interactive hardware job after the verified inputs are on this PC. Each invocation starts at most one SignTool process.
. "$PSScriptRoot/SigningProgress.ps1"
function Start-ConfirmedSigningProcess([Diagnostics.ProcessStartInfo]$StartInfo, $Certificate, $Policy,
    [long]$Deadline, [string]$Receipts, [string]$Batch) {
    $files = @(Get-BatchNames $Batch)
    $fileList = ($files | ForEach-Object { "    $_" }) -join [Environment]::NewLine
    $stage = if ($Batch -ceq 'setup') { 'installer' } else { 'application' }
    do {
        $status = Get-CertificateStatus $Certificate $Policy
        Write-Host $status.Display
        Confirm-RenewalReminder $status $Deadline $env:SOURCE_RUN $env:SOURCE_ATTEMPT $Receipts $sourceRepository
        Assert-OperatorSelection
        Assert-RequestTime $Deadline
        # The trusted intake already validated this run and ref. Recheck GitHub immediately after local consent.
        if ($env:SOURCE_RUN_NUMBER -cnotmatch '\A[1-9][0-9]{0,18}\z' -or !$env:SOURCE_REF -or $env:SOURCE_SHA -cnotmatch '\A[0-9a-f]{40}\z') {
            throw 'Missing or invalid release identity from hosted intake.'
        }
        $ref = if ($env:SOURCE_REF -ceq 'main') { 'main (rehearsal)' } else { $env:SOURCE_REF }
        $identity = "$sourceRepository · run #$env:SOURCE_RUN_NUMBER (ID $env:SOURCE_RUN) · $ref · attempt $env:SOURCE_ATTEMPT · $($env:SOURCE_SHA.Substring(0, 7))"
        $message = @(
            "Your approved $stage signing request is ready on this computer."
            ''
            $identity
            $fileList
            ''
            'Choose OK or press Enter for the final release check. Windows may then ask for your token PIN or touch for these files.'
            'Choose Cancel or press Esc to stop this batch.'
        ) -join [Environment]::NewLine
        $limit = [DateTimeOffset]::FromUnixTimeSeconds($Deadline)
        if ($status.NotAfter -lt $limit) { $limit = $status.NotAfter }
        $seconds = [int][Math]::Floor(($limit - [DateTimeOffset]::UtcNow).TotalSeconds)
        if ($seconds -lt 1) { throw 'The signing request or certificate expired before the local confirmation.' }
        Write-Host "Ready for local confirmation: $identity · $($files -join ', ')."
        Set-LocalSigningProgress $Batch ready
        try {
            if (!(Show-SigningReadyDialog $message $seconds)) { throw 'Local signing confirmation cancelled or timed out.' }
        } catch { Set-LocalSigningProgress $Batch stopping; throw }
        Set-LocalSigningProgress $Batch recheck
        Write-Host "Local signing confirmation received. Rechecking $identity."
        Assert-RequestTime $Deadline
        Confirm-LiveRequest
        Assert-LiveSigningProject $Batch
        Assert-LiveSigningCertificate $Policy.Sha256
        # If a new renewal threshold was crossed while the dialog was open, present the reminder and the file list again.
        $atSigning = Get-CertificateStatus $Certificate $Policy
        Assert-CurrentCertificate $atSigning
    } while (($status.Reasons -join '|') -cne ($atSigning.Reasons -join '|'))
    Assert-RequestTime $Deadline
    $process = [Diagnostics.Process]::Start($StartInfo)
    Set-LocalSigningProgress $Batch sign
    return $process
}

function Wait-ConfirmedSigningProcess([Diagnostics.Process]$Process, [string]$Batch, [long]$Deadline, [DateTime]$Expires) {
    # Drain both streams concurrently. SignTool can report the HRESULT on stdout and the final error on stderr.
    $stdout = $Process.StandardOutput.ReadToEndAsync()
    $stderr = $Process.StandardError.ReadToEndAsync()
    while (-not $Process.WaitForExit(250)) {
        $now = [DateTimeOffset]::UtcNow
        if ($now.ToUnixTimeSeconds() -ge $Deadline -or $now.UtcDateTime -ge $Expires) { throw 'The signing window or certificate expired. Discard this batch.' }
    }
    $output = $stdout.GetAwaiter().GetResult()
    $errors = $stderr.GetAwaiter().GetResult()
    # Preserve native output only inside the private signing job. The operator channel accepts a fixed diagnostic ID.
    if ($output) { [Console]::Out.Write($output) }
    if ($errors) { [Console]::Error.Write($errors) }
    if ($Process.ExitCode -eq 0) { return }

    $code = 1u
    foreach ($stream in $output, $errors) {
        if ($stream -match '(?im)^[^"\r\n]+:[ \t]*"[^"\r\n]*"[ \t]*\(-?\d+/(0x801000(?:04|6b|6c))\)[ \t]*\r?$') {
            $code = [Convert]::ToUInt32($Matches[1], 16)
            break
        }
    }
    Set-LocalSigningProgress $Batch stopping -DiagnosticCode $code
    throw "Signing failed (SignTool exit $($Process.ExitCode)). $(Get-SigningDiagnosticMessage $code) No automatic retry."
}
