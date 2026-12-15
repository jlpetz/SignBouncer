#requires -Version 7.6
# Shared by the attended worker and the private signing job.
function Assert-SigningPlatform {
    if (-not $IsWindows -or [Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture -ne 'X64') {
        throw 'Use PowerShell 7.6 or later for Windows x64.'
    }
}

function Assert-SigningSession {
    # Calling the getter directly propagates Windows token-query errors in PowerShell.
    if ([Environment]::get_IsPrivilegedProcess()) {
        throw 'The signing worker is running elevated. Open a normal PowerShell 7.6+ window on your desktop and try again.'
    }
    if (-not [Environment]::UserInteractive -or [Diagnostics.Process]::GetCurrentProcess().SessionId -eq 0) {
        throw 'Start the runner in the signed-in desktop session to receive the Windows smart-card PIN prompt.'
    }
}

function Test-RdpSigningSession {
    # Query the protocol of this process's session. SESSIONNAME can be absent in a runner or after Run as.
    if (-not ('SignBouncer.DesktopSession' -as [type])) {
        Add-Type -Namespace SignBouncer -Name DesktopSession -MemberDefinition @'
[DllImport("wtsapi32.dll", EntryPoint = "WTSQuerySessionInformationW", ExactSpelling = true, SetLastError = true)]
[DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
private static extern bool WTSQuerySessionInformation(IntPtr server, int session, int infoClass, out IntPtr buffer, out int bytes);
[DllImport("wtsapi32.dll", ExactSpelling = true)]
[DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
private static extern void WTSFreeMemory(IntPtr buffer);

public static bool IsRdp() {
    // WTS_CURRENT_SESSION = -1. WTSClientProtocolType (16) returns a USHORT, where 2 means RDP.
    if (!WTSQuerySessionInformation(IntPtr.Zero, -1, 16, out var buffer, out var bytes)) {
        throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
    }
    try {
        if (buffer == IntPtr.Zero || bytes < sizeof(ushort)) throw new InvalidOperationException("Windows returned no session protocol.");
        return Marshal.ReadInt16(buffer) == 2;
    } finally {
        WTSFreeMemory(buffer);
    }
}
'@
    }
    try { [SignBouncer.DesktopSession]::IsRdp() }
    catch { throw "Windows could not check whether this is a Remote Desktop session. Reopen the worker in your signed-in desktop and retry. $($_.Exception.GetBaseException().Message)" }
}

function Find-YubicoMinidriver {
    # The x64 installer maps ykmd64.dll to System32\ykmd.dll. Plug and Play can stage the INF before first insertion.
    $installed = Get-Item -LiteralPath (Join-Path ([Environment]::SystemDirectory) 'ykmd.dll') -ErrorAction SilentlyContinue
    if ($installed -is [IO.FileInfo]) { return $installed.FullName }
    $driverStore = Join-Path ([Environment]::SystemDirectory) 'DriverStore\FileRepository'
    $staged = Get-Item -Path (Join-Path $driverStore 'ykmd.inf_*\ykmd.inf') -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($staged) { return $staged.FullName }
}

function Assert-RdpYubicoMinidriver([string]$Driver = (Find-YubicoMinidriver)) {
    if (-not (Test-RdpSigningSession)) { return }
    $nativeDll = Join-Path ([Environment]::SystemDirectory) 'ykmd.dll'
    if ($Driver -ieq $nativeDll) {
        $registrations = 'HKLM:\SOFTWARE\Microsoft\Cryptography\Calais\SmartCards'
        foreach ($card in (Get-ChildItem -LiteralPath $registrations -ErrorAction SilentlyContinue)) {
            $provider = $card.GetValue('80000001') # Windows smart-card module (minidriver) DLL
            if ($provider -in 'ykmd.dll', $nativeDll) { return }
        }
        $reason = 'The YubiKey driver file is installed, but Windows has no smart-card registration pointing to it.'
    } elseif ($Driver) {
        $reason = 'Windows has staged the YubiKey driver files, but the driver for a forwarded key is missing from System32.'
    } else {
        $reason = 'The YubiKey Smart Card Minidriver is missing.'
    }
    $instructions = @("Remote Desktop signing needs setup. $reason Open PowerShell as administrator on the remote host.")
    if ($Driver) {
        $instructions += 'If the default package is installed, remove it first.'
        $instructions += 'winget uninstall Yubico.YubiKeySmartCardMinidriver'
    }
    $instructions += 'Install the driver with Remote Desktop support.'
    $instructions += 'winget install Yubico.YubiKeySmartCardMinidriver --custom "INSTALL_LEGACY_NODE=1"'
    throw (($instructions -join [Environment]::NewLine) + [Environment]::NewLine + 'Retry from your normal signing session. ' +
        'https://github.com/jlpetz/SignBouncer#use-a-yubikey-over-remote-desktop')
}

function Test-TrustedPublisher([string]$Path, [string]$Publisher) {
    $signature = Get-AuthenticodeSignature -LiteralPath $Path
    $publisherPattern = '(?:^|,\s*)O=' + [regex]::Escape($Publisher) + '(?:,|$)'
    return $signature.Status -eq 'Valid' -and $signature.SignerCertificate.Subject -match $publisherPattern
}

function Find-WindowsSignTool {
    $preferred = [version]'10.0.28000.0'
    $keys = 'HKLM:\SOFTWARE\Microsoft\Windows Kits\Installed Roots', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows Kits\Installed Roots'
    $roots = @(
        foreach ($key in $keys) {
            Get-ItemPropertyValue -LiteralPath $key -Name KitsRoot10 -ErrorAction SilentlyContinue
        }
        Join-Path ([Environment]::GetFolderPath('ProgramFilesX86')) 'Windows Kits\10'
    )
    $candidates = foreach ($root in ($roots | Sort-Object -Unique)) {
        $bin = Join-Path $root 'bin'
        if (-not (Test-Path -LiteralPath $bin -PathType Container)) { continue }
        foreach ($directory in (Get-ChildItem -LiteralPath $bin -Directory)) {
            $version = $null
            if (-not [version]::TryParse($directory.Name, [ref]$version) -or $version.Major -lt 10) { continue }
            $file = Get-Item -LiteralPath (Join-Path $directory.FullName 'x64\signtool.exe') -ErrorAction SilentlyContinue
            if ($file -and $file.VersionInfo.OriginalFilename -eq 'SIGNTOOL.EXE') {
                [pscustomobject]@{ File = $file.FullName; Version = $version; Preferred = $version -eq $preferred }
            }
        }
    }
    foreach ($candidate in ($candidates | Sort-Object Preferred, Version -Descending)) {
        if (-not (Test-TrustedPublisher $candidate.File 'Microsoft Corporation')) { continue }
        $signHelp = (& $candidate.File sign /? 2>&1) -join "`n"
        if ($LASTEXITCODE -ne 0 -or $signHelp -notmatch '(?im)^\s*/td\s' -or $signHelp -notmatch '(?im)^\s*/tr\s' -or
            $signHelp -notmatch '(?im)^\s*/ds\s') { continue }
        $verifyHelp = (& $candidate.File verify /? 2>&1) -join "`n"
        if ($LASTEXITCODE -eq 0 -and $verifyHelp -match '(?im)^\s*/tw\s' -and $verifyHelp -match '(?im)^\s*/all\s') { return $candidate.File }
    }
}

function Get-SigningPolicy([string]$Path = (Join-Path $PSScriptRoot 'signing-policy.json')) {
    $policy = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json -AsHashtable
    if ($policy.certificateSha256 -isnot [string] -or $policy.certificateSha256 -cnotmatch '\A[0-9A-Fa-f]{64}\z') {
        throw 'Set certificateSha256 in signing-policy.json to the 64 hexadecimal digits of your EV leaf certificate SHA-256 fingerprint.'
    }
    $settings = $policy.renewalReminder
    if ($null -ne $settings -and $settings -isnot [System.Collections.IDictionary]) { throw 'renewalReminder must be a JSON object.' }
    $months = $settings.afterMonths ?? 12
    $days = $settings.beforeExpiryDays ?? 75
    if (($months -isnot [long] -and $months -isnot [int]) -or $months -lt 0 -or $months -gt 120 -or
        ($days -isnot [long] -and $days -isnot [int]) -or $days -lt 0 -or $days -gt 3660) {
        throw 'Renewal thresholds must be whole numbers: afterMonths 0–120 and beforeExpiryDays 0–3660.'
    }
    [pscustomobject]@{ Sha256 = $policy.certificateSha256.ToUpperInvariant(); AfterMonths = [int]$months; BeforeExpiryDays = [int]$days }
}

function Get-WorkerCertificate([string]$Sha256, $Certificates = @(Get-ChildItem -LiteralPath Cert:\CurrentUser\My)) {
    $eligible = @($Certificates | Where-Object { $_.Extensions['2.5.29.37'].EnhancedKeyUsages.Value -contains '1.3.6.1.5.5.7.3.3' })
    $matching = @($eligible | Where-Object { $_.GetCertHashString([Security.Cryptography.HashAlgorithmName]::SHA256) -ceq $Sha256 })
    if ($matching.Count -eq 1 -and $matching[0].HasPrivateKey) { return $matching[0] }
    Write-Host 'Public code-signing certificates visible in CurrentUser\My:'
    foreach ($candidate in $eligible) {
        Write-Host "$($candidate.Subject) | SHA-256 $($candidate.GetCertHashString([Security.Cryptography.HashAlgorithmName]::SHA256)) | Windows SHA-1 $($candidate.Thumbprint)"
    }
    if (-not $eligible.Count) { Write-Host 'No code-signing certificates are visible in this account.' }
    throw "Expected one code-signing certificate with SHA-256 $Sha256 and a private-key association. Insert the provisioned key and check the account, minidriver and signing-policy.json."
}

function Format-CertificateInterval([DateTimeOffset]$Start, [DateTimeOffset]$End) {
    $start = $Start.ToUniversalTime()
    $end = $End.ToUniversalTime()
    $sign = ''
    if ($end -lt $start) { $start, $end = $end, $start; $sign = '-' }
    # Anchor whole calendar months at the original instant, including AddMonths' last-day clamp. Divide only after comparing the anniversary.
    $months = ($end.Year - $start.Year) * 12 + $end.Month - $start.Month
    if ($start.AddMonths($months) -gt $end) { $months-- }
    $rest = $end - $start.AddMonths($months)
    $span = $end - $start
    function Format-Count([int]$Number, [string]$Unit) {
        if ($Number -ne 1) { $Unit += 's' }
        "$Number $Unit"
    }
    $days = if ($span.Days -eq 0 -and $span.Ticks -gt 0) { '<1 day' } else { Format-Count $span.Days 'day' }
    $years = Format-Count ([Math]::Floor($months / 12)) 'year'
    $monthPart = Format-Count ($months % 12) 'month'
    "$sign$days ($years, $monthPart, $(Format-Count $rest.Days 'day'))"
}

function Get-CertificateStatus($Certificate, $Policy, [DateTimeOffset]$Now = [DateTimeOffset]::UtcNow) {
    $now = $Now.ToUniversalTime()
    $start = [DateTimeOffset]$Certificate.NotBefore.ToUniversalTime()
    $end = [DateTimeOffset]$Certificate.NotAfter.ToUniversalTime()
    $validity = if ($now -lt $start) { 'Not yet valid' } elseif ($now -ge $end) { 'Expired' } else { 'Valid' }
    $reasons = @(
        if ($now -ge $start.AddMonths($Policy.AfterMonths)) { "Age threshold of $($Policy.AfterMonths) calendar months reached" }
        if ($end - $now -le [TimeSpan]::FromDays($Policy.BeforeExpiryDays)) { "Within $($Policy.BeforeExpiryDays) days of expiry" }
    )
    $display = @(
        "Certificate   $($Certificate.Subject)"
        "SHA-256       $($Policy.Sha256)"
        "Windows SHA-1 $($Certificate.Thumbprint)"
        "NotBefore UTC $($start.UtcDateTime.ToString('u'))"
        "NotAfter UTC  $($end.UtcDateTime.ToString('u'))"
        "As of UTC     $($now.UtcDateTime.ToString('u')) [$validity]"
        "Elapsed       $(Format-CertificateInterval $start $now)"
        "Remaining     $(Format-CertificateInterval $now $end)"
        foreach ($reason in $reasons) { "Renewal reminder: $reason" }
    ) -join [Environment]::NewLine
    [pscustomobject]@{ Display = $display; Validity = $validity; NotAfter = $end; Sha256 = $Policy.Sha256; Reasons = $reasons }
}

function Assert-CurrentCertificate($Status) {
    if ($Status.Validity -ne 'Valid') { throw "The configured certificate is $($Status.Validity.ToLowerInvariant()). Signing is blocked." }
}

function Show-SigningReadyDialog([string]$Message, [int]$Seconds) {
    # OK/Cancel, information icon, foreground and topmost. Only IDOK (including Enter) continues.
    $shell = New-Object -ComObject WScript.Shell
    try { return $shell.Popup($Message, $Seconds, 'SignBouncer · Ready to sign', 0x50041) -eq 1 }
    finally { $null = [Runtime.InteropServices.Marshal]::FinalReleaseComObject($shell) }
}

function Show-RenewalDialog([string]$Message, [int]$Seconds) {
    # MB_YESNO | MB_ICONWARNING | MB_DEFBUTTON2 | MB_TOPMOST. Closing the dialog or timing out cannot acknowledge the reminder.
    $shell = New-Object -ComObject WScript.Shell
    try { return $shell.Popup($Message, $Seconds, 'Signing certificate renewal reminder', 0x40134) -eq 6 }
    finally { $null = [Runtime.InteropServices.Marshal]::FinalReleaseComObject($shell) }
}

function Confirm-RenewalReminder($Status, [long]$Deadline, [string]$Run, [string]$Attempt, [string]$Directory, [string]$Repository) {
    Assert-CurrentCertificate $Status
    if (-not $Status.Reasons.Count) { return }
    if (!$Repository -or $Run -cnotmatch '\A[1-9][0-9]{0,18}\z' -or $Attempt -cnotmatch '\A[1-9][0-9]{0,8}\z') {
        throw 'The renewal acknowledgement needs the release repository, run ID and attempt.'
    }
    $limit = [DateTimeOffset]::FromUnixTimeSeconds($Deadline)
    if ($Status.NotAfter -lt $limit) { $limit = $Status.NotAfter }
    function Get-DialogSeconds {
        $remaining = [Math]::Floor(($limit - [DateTimeOffset]::UtcNow).TotalSeconds)
        if ($remaining -lt 1) { throw 'The signing request or certificate expired before the renewal acknowledgement.' }
        return [int]$remaining
    }
    $null = [IO.Directory]::CreateDirectory($Directory)
    $receipt = Join-Path $Directory "$Run-$Attempt.json"
    $lockPath = Join-Path $Directory 'renewal.lock'
    # Serialize the GUI and the local receipt, including overlapping attempts under this account. The OS releases the lock on process exit.
    $lock = $null
    while (-not $lock) {
        $null = Get-DialogSeconds
        try { $lock = [IO.File]::Open($lockPath, 'OpenOrCreate', 'ReadWrite', 'None') }
        catch [IO.IOException] {
            if (($_.Exception.HResult -band 0xffff) -ne 32) { throw }
            Start-Sleep -Milliseconds 200
        }
    }
    try {
        $expected = [ordered]@{ repository = $Repository; sha256 = $Status.Sha256; reasons = @($Status.Reasons) } | ConvertTo-Json -Compress
        if ([IO.File]::Exists($receipt) -and [IO.File]::ReadAllText($receipt) -ceq $expected) { return }
        $message = "$($Status.Display)`n`n$Repository release run $Run, attempt $Attempt.`nAcknowledge this renewal reminder and continue signing this release attempt?"
        if (-not (Show-RenewalDialog $message (Get-DialogSeconds))) { throw 'Renewal acknowledgement declined, cancelled or timed out. Signing stopped.' }
        $null = Get-DialogSeconds
        # Atomic replacement preserves an earlier receipt if writing the new reasons fails.
        $temp = Join-Path $Directory ([guid]::NewGuid().ToString() + '.tmp')
        try {
            [IO.File]::WriteAllText($temp, $expected)
            [IO.File]::Move($temp, $receipt, $true)
        } finally { if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) } }
        foreach ($old in (Get-ChildItem -LiteralPath $Directory -Filter '*.json' -File)) {
            if ($old.Name -cmatch '\A[1-9][0-9]{0,18}-[1-9][0-9]{0,8}\.json\z' -and $old.LastWriteTimeUtc -lt [DateTime]::UtcNow.AddDays(-45)) {
                Remove-Item -LiteralPath $old.FullName -ErrorAction SilentlyContinue
            }
        }
    } finally { $lock.Dispose() }
}
