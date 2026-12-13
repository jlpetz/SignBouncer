#requires -Version 7.6
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$SourceRun,
    [Parameter(Mandatory)][string]$SourceAttempt,
    [Parameter(Mandatory)][string]$ArtifactId,
    [Parameter(Mandatory)][ValidateSet('app','setup')][string]$Batch,
    [Parameter(Mandatory)][string]$Directory
)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/Source-Request.ps1"

if ($env:SIGNING_TRUSTED_REF -cne 'true') { throw 'The signer runs only from main of its private repository.' }
if ($env:GITHUB_RUN_ATTEMPT -cne '1') { throw 'Retry from Waiting. The public release accepts only the original private dispatch attempt.' }
if (!$env:SIGNING_SOURCE_READ_TOKEN) { throw 'Configure SIGNING_SOURCE_READ_TOKEN on the private signing repository.' }
$expected = @(Get-BatchNames $Batch)
if ($ArtifactId -cnotmatch '^[1-9][0-9]{0,18}$') { throw 'Invalid input artifact ID.' }
$waitMinutes = 45
if ($env:SIGNING_WAIT_MINUTES) { $waitMinutes = [int]$env:SIGNING_WAIT_MINUTES }
if ($waitMinutes -lt 5 -or $waitMinutes -gt 50) { throw 'SIGNING_WAIT_MINUTES must be between 5 and 50.' }
$privateRun = Invoke-RestMethod -Uri "https://api.github.com/repos/$env:GITHUB_REPOSITORY/actions/runs/$env:GITHUB_RUN_ID" -Headers @{
    Authorization = "Bearer $env:PRIVATE_ACTIONS_TOKEN"
}
$deadline = ([DateTimeOffset]$privateRun.created_at).AddMinutes($waitMinutes).ToUnixTimeSeconds()
Assert-RequestTime $deadline
$run = Get-ActiveSourceRun $SourceRun $SourceAttempt

$artifact = Get-SourceData "actions/artifacts/$ArtifactId" -ReportTokenExpiry
$artifactName = "^input-$Batch-$SourceRun-(?<attempt>[1-9][0-9]{0,8})$"
if ([string]$artifact.id -cne $ArtifactId -or $artifact.expired -ne $false -or [string]$artifact.workflow_run.id -cne $SourceRun -or
    $artifact.workflow_run.repository_id -ne $run.repository.id -or $artifact.workflow_run.head_repository_id -ne $run.repository.id -or
    $artifact.workflow_run.head_sha -cne $run.head_sha -or $artifact.digest -cnotmatch '^sha256:[0-9a-f]{64}$' -or
    $artifact.name -cnotmatch $artifactName) { throw 'Input artifact does not match the approved source run and batch.' }
$producerAttempt = $Matches.attempt
if ([long]$producerAttempt -gt [long]$SourceAttempt) { throw 'Producer attempt is newer than the bridge request.' }
$producer = if ($Batch -ceq 'app') { 'build' } else { 'package' }
$jobs = Get-SourceData "actions/runs/$SourceRun/attempts/$producerAttempt/jobs?per_page=100"
$job = @($jobs.jobs | Where-Object { $_.name -ceq $producer -and $_.conclusion -ceq 'success' })
if ($job.Count -ne 1 -or !($job[0].steps | Where-Object {
    $_.name -ceq "Record signing input $ArtifactId" -and $_.conclusion -ceq 'success'
})) { throw "The successful $producer job did not record this artifact ID in attempt $producerAttempt." }

$Directory = (New-Item -ItemType Directory -Path $Directory).FullName
. "$PSScriptRoot/AuthenticodeRequest.ps1"
. "$PSScriptRoot/SigningTools.ps1"
$pin = (Get-SigningPolicy).Sha256
$templates = (New-Item -ItemType Directory -Path "$Directory-templates").FullName
$expectedEntries = @($expected | ForEach-Object { "$_.p7u" })
# Bound the archive and each expanded Authenticode template before parsing it.
$maxTemplateBytes = 256KB
if ($artifact.size_in_bytes -le 0 -or $artifact.size_in_bytes -gt (($maxTemplateBytes + 4KB) * $expected.Count)) {
    throw 'Invalid signing template archive size.'
}
$archivePath = Join-Path ([IO.Path]::GetDirectoryName($Directory)) "source-$ArtifactId.zip"
# PowerShell drops Authorization on the GitHub-to-artifact-store redirect.
Invoke-WebRequest -Uri "$sourceApi/actions/artifacts/$ArtifactId/zip" -Headers @{ Authorization = "Bearer $env:SIGNING_SOURCE_READ_TOKEN" } -OutFile $archivePath
if ("sha256:$((Get-FileHash -LiteralPath $archivePath -Algorithm SHA256).Hash.ToLowerInvariant())" -cne $artifact.digest) {
    throw 'Public artifact archive SHA-256 mismatch.'
}

$zip = [IO.Compression.ZipFile]::OpenRead($archivePath)
try {
    if ($zip.Entries.Count -ne $expectedEntries.Count) { throw 'Unexpected number of public artifact entries.' }
    $found = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($entry in $zip.Entries) {
        if ($entry.FullName -cnotin $expectedEntries -or !$found.Add($entry.FullName) -or $entry.Length -le 0) {
            throw 'Expected only the exact, nonempty, flat files for this batch.'
        }
        # Only create a regular file at a fixed allowlisted name. Never recreate archive links,
        # directory entries, alternate streams, or the entry's filesystem attributes.
        if ($entry.Length -gt $maxTemplateBytes) { throw 'Signing template exceeds its size limit.' }
        $bytes = [byte[]]::new([int]$entry.Length)
        $stream = $entry.Open()
        try {
            $stream.ReadExactly($bytes, 0, $bytes.Length)
            if ($stream.ReadByte() -ne -1) { throw 'Signing template has an inconsistent expanded length.' }
        } finally { $stream.Dispose() }
        $path = Join-Path $templates $entry.FullName
        [IO.File]::WriteAllBytes($path, $bytes)
        $digest = Get-AuthenticodeRequestDigest -Template $path -CertificateSha256 $pin
        if ($digest -isnot [string] -or $digest -cnotmatch '\A[A-Za-z0-9+/]{43}=\z') { throw 'Expected a validated SHA-256 signing digest.' }
        $digestName = [IO.Path]::ChangeExtension($entry.FullName, '.dig')
        [IO.File]::WriteAllText((Join-Path $Directory $digestName), $digest, [Text.Encoding]::ASCII)
    }
} finally {
    $zip.Dispose()
}
$hashes = [ordered]@{}
foreach ($name in (Get-HardwareInputNames $Batch)) {
    $hashes[$name] = (Get-FileHash -LiteralPath (Join-Path $Directory $name) -Algorithm SHA256).Hash
}
Assert-RequestTime $deadline
"deadline=$deadline" >> $env:GITHUB_OUTPUT
"source_sha=$($run.head_sha)" >> $env:GITHUB_OUTPUT
"source_run_number=$($run.run_number)" >> $env:GITHUB_OUTPUT
"source_ref=$($run.head_branch)" >> $env:GITHUB_OUTPUT
"hashes=$($hashes | ConvertTo-Json -Compress)" >> $env:GITHUB_OUTPUT
Write-Host "Validated $sourceRepository $($run.head_branch) at $($run.head_sha), $producer attempt $producerAttempt, artifact $ArtifactId."
