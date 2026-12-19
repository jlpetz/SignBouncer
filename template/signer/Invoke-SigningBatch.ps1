#requires -Version 7.6
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Directory)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/Source-Request.ps1"
# Keep the temporary policy reader in this PowerShell session. Native SDK tools and PIN dialogs never inherit it.
$coordinatorPolicyToken = Read-CoordinatorPolicyToken
Assert-OperatorSelection -WaitForBridge
Assert-LiveSigningProject $env:BATCH
. "$PSScriptRoot/SigningTools.ps1"
$expectedCertificate = (Get-SigningPolicy).Sha256
Assert-LiveSigningCertificate $expectedCertificate

$expected = @(Get-HardwareInputNames $env:BATCH)
$inputHashes = $env:INPUT_HASHES | ConvertFrom-Json -AsHashtable
$files = @(Get-ChildItem -Force -LiteralPath $Directory)
if ($files.Count -ne $expected.Count -or $inputHashes.Count -ne $expected.Count) { throw 'Unexpected private input file count.' }
$digestLocks = [Collections.Generic.List[IO.FileStream]]::new()
try {
    foreach ($file in $files) {
        if ($file.Name -cnotin $expected -or $file -isnot [IO.FileInfo] -or $file.LinkType -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw 'Private input file differs from hosted intake.'
        }
        # Hold each approved digest read-only from its hash check through /ds and signature verification, including any PIN wait.
        $digestLocks.Add([IO.File]::Open($file.FullName, 'Open', 'Read', 'Read'))
        if ((Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash -cne $inputHashes[$file.Name]) {
            throw 'Private input SHA-256 differs from hosted intake.'
        }
    }
    Write-Host "Signing $env:BATCH for $sourceRepository public run $env:SOURCE_RUN attempt $env:SOURCE_ATTEMPT at $env:SOURCE_SHA."
    & "$PSScriptRoot/Sign-Files.ps1" -Directory $Directory -Batch $env:BATCH
    if (!$?) { throw 'The local signing script failed.' }
} finally {
    foreach ($stream in $digestLocks) { $stream.Dispose() }
}
$result = (New-Item -ItemType Directory -Path "$Directory-result").FullName
$totalBytes = 0L
foreach ($name in $expected) {
    $name += '.signed'
    $file = Get-Item -LiteralPath (Join-Path $Directory $name) -Force
    if ($file -isnot [IO.FileInfo] -or !$file.Length -or $file.LinkType -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "Expected a regular signing result file $name."
    }
    $totalBytes += $file.Length
    [IO.File]::Move($file.FullName, (Join-Path $result $name))
}
Confirm-LiveRequest
Assert-LiveSigningProject $env:BATCH
Assert-LiveSigningCertificate $expectedCertificate
Assert-RequestTime $env:REQUEST_DEADLINE
Write-Host "Returning $($expected.Count) verified $signingFormat result file(s), $totalBytes bytes."
