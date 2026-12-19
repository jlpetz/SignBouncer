#Requires -Version 7.6
# Runs in the interactive hardware job after the verified inputs are on this PC. Each invocation starts at most one SignTool process.
. "$PSScriptRoot/SigningProgress.ps1"
function Open-NativeSigningJob([string]$Name = 'Global\SignBouncer-NativeSigning', [string]$Batch) {
    # Windows retains a named job while any assigned process still lives, even if a runner is killed.
    # The machine-wide hardware mutex serializes checks and assignment. Fail closed on inaccessible jobs.
    if (!('SignBouncerNativeJob' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

[assembly: DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
public static class SignBouncerNativeJob {
    [StructLayout(LayoutKind.Sequential)]
    struct Accounting {
        public long User, Kernel, PeriodUser, PeriodKernel;
        public uint Faults, TotalProcesses, ActiveProcesses, TerminatedProcesses;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct Limits {
        public long ProcessTime, JobTime;
        public uint Flags;
        public UIntPtr MinWorkingSet, MaxWorkingSet;
        public uint ActiveLimit;
        public UIntPtr Affinity;
        public uint Priority, Scheduling;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct ExtendedLimits {
        public Limits Basic;
        public ulong ReadOps, WriteOps, OtherOps, ReadBytes, WriteBytes, OtherBytes;
        public UIntPtr ProcessMemory, JobMemory, PeakProcessMemory, PeakJobMemory;
    }
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode, ExactSpelling=true, SetLastError=true)]
    static extern SafeFileHandle CreateJobObjectW(IntPtr attributes, string name);
    [DllImport("kernel32.dll", SetLastError=true)]
    static extern bool QueryInformationJobObject(SafeFileHandle job, int kind, out Accounting info, uint size, IntPtr returned);
    [DllImport("kernel32.dll", SetLastError=true)]
    static extern bool SetInformationJobObject(SafeFileHandle job, int kind, ref ExtendedLimits info, uint size);
    [DllImport("kernel32.dll", SetLastError=true)]
    static extern bool AssignProcessToJobObject(SafeFileHandle job, SafeProcessHandle process);
    public static SafeFileHandle Open(string name) {
        var job = CreateJobObjectW(IntPtr.Zero, name);
        try {
            if (job.IsInvalid || !QueryInformationJobObject(job, 1, out var info, (uint)Marshal.SizeOf<Accounting>(), IntPtr.Zero))
                throw new Win32Exception();
            if (info.ActiveProcesses != 0)
                throw new InvalidOperationException("Windows is still releasing the previous signing process. Reconnect the key before retrying.");
            var limits = new ExtendedLimits();
            limits.Basic.Flags = 0x2000; // JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
            if (!SetInformationJobObject(job, 9, ref limits, (uint)Marshal.SizeOf<ExtendedLimits>()))
                throw new Win32Exception();
            return job;
        } catch { job.Dispose(); throw; }
    }
    public static void Attach(SafeFileHandle job, Process process) {
        if (!AssignProcessToJobObject(job, process.SafeHandle)) throw new Win32Exception();
    }
}
'@
    }
    try { [SignBouncerNativeJob]::Open($Name) }
    catch {
        if ($Batch -cin 'app','setup' -and $_.Exception.GetBaseException() -is [InvalidOperationException]) {
            Set-LocalSigningProgress $Batch stopping -DiagnosticCode 7
        }
        throw
    }
}

function Assert-LocalSigningCard([string]$Fingerprint, [string]$Batch, [long]$Deadline) {
    Assert-RequestTime $Deadline
    $ms = [int][Math]::Min(10000, [Math]::Max(1, $Deadline * 1000 - [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()))
    $info = [Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME 'pwsh.exe'))
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    foreach ($arg in '-NoLogo','-NoProfile','-NonInteractive','-File',(Join-Path $PSScriptRoot 'Test-SigningCard.ps1'),$Fingerprint) {
        $info.ArgumentList.Add($arg)
    }
    $process = [Diagnostics.Process]::Start($info)
    try {
        $code = if (!$process.WaitForExit($ms)) { 5 } elseif ($process.ExitCode -lt 0) {
            [BitConverter]::ToUInt32([BitConverter]::GetBytes($process.ExitCode), 0)
        } else {
            switch ($process.ExitCode) { 0 { 0 }; 10 { 2 }; 11 { 3 }; default { 4 } }
        }
    } finally {
        if (!$process.HasExited) {
            try { $process.Kill() } catch [InvalidOperationException] { if (!$process.HasExited) { throw } }
            $null = $process.WaitForExit(500)
        }
        $process.Dispose()
    }
    if ($code) {
        Set-LocalSigningProgress $Batch stopping -DiagnosticCode $code
        throw (Get-SigningDiagnosticMessage $code)
    }
    Assert-RequestTime $Deadline
}

function Stop-SigningProcess($Process, [string]$Batch, [bool]$Attached) {
    if ($Process.HasExited) { return }
    try { $Process.Kill() }
    catch {
        if (!$Process.HasExited) {
            # A failed external termination request still cannot release an unguarded process.
            Write-Warning 'Windows did not confirm the request to stop the signing process.'
        }
    }
    if (!$Process.WaitForExit(1000)) {
        try { Set-LocalSigningProgress $Batch stopping -DiagnosticCode 7 } catch { }
        Write-Warning (Get-SigningDiagnosticMessage 7)
        # Normally the kernel job remains its witness even after our handle closes. If Windows
        # rejected assignment, keep the machine-wide mutex until this specific process actually exits.
        if (!$Attached) { while (!$Process.WaitForExit(1000)) {} }
    }
}

function Assert-RoundNotStopped($View, [string]$Batch) {
    if (Test-StopSigningRound $View $Batch) {
        Set-LocalSigningProgress $Batch stopping -DiagnosticCode 6
        throw (Get-SigningDiagnosticMessage 6)
    }
}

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
        Assert-LocalSigningCard $Policy.Sha256 $Batch $Deadline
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
    Assert-LocalSigningCard $Policy.Sha256 $Batch $Deadline
    $view = Open-LocalSigningProgress
    try { Assert-RoundNotStopped $view $Batch } finally { if ($view) { $view.Dispose() } }
    Assert-RequestTime $Deadline
    return [Diagnostics.Process]::Start($StartInfo)
}

function Wait-ConfirmedSigningProcess([Diagnostics.Process]$Process, [string]$Batch, [long]$Deadline, [DateTime]$Expires,
    [TimeSpan]$DelayNotice = [TimeSpan]::FromSeconds(60)) {
    # Drain both streams concurrently. SignTool can report the HRESULT on stdout and the final error on stderr.
    $stdout = $Process.StandardOutput.ReadToEndAsync()
    $stderr = $Process.StandardError.ReadToEndAsync()
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $delayed = $false
    Set-LocalSigningProgress $Batch sign
    $view = Open-LocalSigningProgress
    try {
        while (-not $Process.WaitForExit(250)) {
            $now = [DateTimeOffset]::UtcNow
            if ($now.ToUnixTimeSeconds() -ge $Deadline -or $now.UtcDateTime -ge $Expires) { throw 'The signing window or certificate expired. Discard this batch.' }
            Assert-RoundNotStopped $view $Batch
            if (!$delayed -and $watch.Elapsed -ge $DelayNotice) {
                $delayed = $true
                Set-LocalSigningProgress $Batch delayed
                Write-Host "SignTool is still running after $($DelayNotice.TotalSeconds) seconds. Check Windows Security on the signing desktop and on the Remote Desktop client."
            }
        }
        # An operator stop can race an otherwise successful native exit. Do not return that result.
        Assert-RoundNotStopped $view $Batch
    } finally { if ($view) { $view.Dispose() } }
    # A subordinate provider process can inherit a pipe and outlive SignTool. Discard on missing EOF.
    if (![Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]@($stdout, $stderr), 2000)) {
        Set-LocalSigningProgress $Batch stopping -DiagnosticCode 8
        throw (Get-SigningDiagnosticMessage 8)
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
