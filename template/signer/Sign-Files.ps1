#requires -Version 7.6
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Directory,
    [Parameter(Mandatory)][ValidateSet('app', 'setup')][string]$Batch
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'SigningTools.ps1')
. (Join-Path $PSScriptRoot 'SigningHost.ps1')
. (Join-Path $PSScriptRoot 'Source-Request.ps1')
. (Join-Path $PSScriptRoot 'SigningConfirmation.ps1')
Assert-OperatorSelection
Assert-SigningPlatform
Assert-SigningSession
$policy = Get-SigningPolicy
$cert = Get-WorkerCertificate $policy.Sha256
$signTool = Find-WindowsSignTool
if (-not $signTool) { throw 'No supported Microsoft-signed Windows SDK SignTool was found. See README.md.' }

$lot = Get-Item -LiteralPath $Directory -Force
if ($lot -isnot [IO.DirectoryInfo]) { throw 'Expected a local staging directory.' }
for ($ancestor = $lot; $ancestor; $ancestor = $ancestor.Parent) {
    if ($ancestor.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'The batch path traverses a reparse point.' }
}
$names = @(Get-HardwareInputNames $Batch)
. "$PSScriptRoot/SigningDigests.ps1"
$items = @(Get-ChildItem -LiteralPath $lot.FullName -Force)
if ($items.Count -ne @($names).Count) { throw "Unexpected file count in signing batch '$Batch'." }
foreach ($item in $items) {
    if ($item -isnot [IO.FileInfo] -or $item.Attributes -band [IO.FileAttributes]::ReparsePoint -or $item.LinkType -or $item.Name -cnotin $names) {
        throw "Unexpected entry in signing batch '$Batch'."
    }
    $null = Read-SignToolBytes $item.FullName 32
}
$paths = @($names | ForEach-Object { Join-Path $lot.FullName $_ })
# One SignTool process per batch. A failed process may already have signed some inputs; the job discards this staging directory.
$deadline = [DateTimeOffset]::UtcNow.AddMinutes(45).ToUnixTimeSeconds()
if ($env:REQUEST_DEADLINE) {
    if (-not [long]::TryParse($env:REQUEST_DEADLINE, [ref]$deadline)) { throw 'Invalid request deadline.' }
}
if ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() -ge $deadline) { throw 'The signing request has expired.' }
$info = [Diagnostics.ProcessStartInfo]::new($signTool)
$info.UseShellExecute = $false
foreach ($argument in (@('sign', '/s', 'My', '/sha1', $cert.Thumbprint, '/fd', 'SHA256', '/ds') + $paths)) {
    $info.ArgumentList.Add($argument)
}
$receipts = Join-Path (Get-SigningHost).Root 'renewal-acknowledgements'
$expires = $cert.NotAfter.ToUniversalTime()
$process = Start-ConfirmedSigningProcess $info $cert $policy $deadline $receipts $Batch
try {
    Write-Host "SignTool PID $($process.Id)"
    while (-not $process.WaitForExit(250)) {
        $now = [DateTimeOffset]::UtcNow
        if ($now.ToUnixTimeSeconds() -ge $deadline -or $now.UtcDateTime -ge $expires) { throw 'The signing window or certificate expired. Discard this batch.' }
    }
    if ($process.ExitCode -ne 0) { throw "Signing failed (SignTool exit $($process.ExitCode)). No automatic retry." }
} finally {
    if (-not $process.HasExited) { $process.Kill($true); $process.WaitForExit() }
    $process.Dispose()
}
$finished = [DateTimeOffset]::UtcNow
if ($finished.ToUnixTimeSeconds() -ge $deadline -or $finished.UtcDateTime -ge $expires) { throw 'The signing window or certificate expired. Discard this batch.' }
foreach ($file in $paths) { Assert-DigestSignature $file $cert }
