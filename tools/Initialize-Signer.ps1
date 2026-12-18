#requires -Version 7.6
[CmdletBinding(DefaultParameterSetName='Fingerprint')]
param(
    [Parameter(Mandatory)][string]$Destination,
    [Parameter(Mandatory)][ValidatePattern('\A[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9][A-Za-z0-9_.-]*\z')][string]$Coordinator,
    [Parameter(Mandatory)][ValidatePattern('\A[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9][A-Za-z0-9_.-]*\z')][string]$SourceRepository,
    [Parameter(Mandatory,ParameterSetName='Certificate')][string]$CertificatePath,
    [Parameter(Mandatory,ParameterSetName='Fingerprint')][ValidatePattern('\A[0-9a-fA-F]{64}\z')][string]$CertificateSha256,
    [Parameter(Mandatory)][string[]]$AppFiles,
    [string]$InstallerFile,
    [string]$DisplayName,
    [string]$StorageDirectory,
    [string]$SourceTokenSecret = 'SIGNING_SOURCE_READ_TOKEN'
)
$ErrorActionPreference = 'Stop'
if (!$StorageDirectory) {
    $hash = [Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Coordinator.ToLowerInvariant()))
    $StorageDirectory = 'Signing Worker-' + [Convert]::ToHexStringLower($hash).Substring(0,24)
}
$template = (Get-Item -LiteralPath "$PSScriptRoot/../template/signer").FullName
$target = [IO.Path]::GetFullPath($Destination, (Get-Location -PSProvider FileSystem).Path)
$parent = [IO.Directory]::GetParent($target)
if (!$parent -or ![IO.Directory]::Exists($parent.FullName)) { throw 'Choose a new folder under an existing parent, or an empty private checkout.' }
if ([IO.File]::Exists($target)) { throw 'Destination is a file.' }
if ([IO.Directory]::Exists($target)) {
    $existing = @(Get-ChildItem -Force -LiteralPath $target | Where-Object Name -CNE '.git')
    if ($existing.Count) { throw 'Choose an empty folder or a new checkout containing only .git. Existing signer settings are never overwritten.' }
}
if ($CertificatePath) {
    $path = (Get-Item -LiteralPath $CertificatePath).FullName
    $cert = [Security.Cryptography.X509Certificates.X509CertificateLoader]::LoadCertificateFromFile($path)
    try {
        if ($cert.Extensions['2.5.29.37'].EnhancedKeyUsages.Value -notcontains '1.3.6.1.5.5.7.3.3' -or
            $cert.PublicKey.Oid.Value -ne '1.2.840.113549.1.1.1') { throw 'Choose the public RSA code-signing leaf certificate.' }
        $CertificateSha256 = $cert.GetCertHashString([Security.Cryptography.HashAlgorithmName]::SHA256)
    } finally { $cert.Dispose() }
}
$project = [ordered]@{ repository = $SourceRepository; displayName = if ($DisplayName) { $DisplayName } else { $SourceRepository.Split('/')[1] }
    workflow = 'release.yml'; environment = 'signing'; sourceTokenSecret = $SourceTokenSecret; batches = [ordered]@{ app = @($AppFiles) } }
if ($InstallerFile) { $project.batches.setup = @($InstallerFile) }
$stage = [IO.Directory]::CreateDirectory((Join-Path $parent.FullName ('.signer-' + [guid]::NewGuid().ToString('N'))))
try {
    Get-ChildItem -LiteralPath $template -Force | Copy-Item -Destination $stage.FullName -Recurse -ErrorAction Stop
    $hostPath = Join-Path $stage.FullName 'signing-host.json'
    $projectsPath = Join-Path $stage.FullName 'signing-projects.json'
    $policyPath = Join-Path $stage.FullName 'signing-policy.json'
    [ordered]@{ coordinator = $Coordinator; storageDirectory = $StorageDirectory; runnerLabel = 'windows-ev-signing' } |
        ConvertTo-Json | Set-Content -LiteralPath $hostPath -Encoding utf8NoBOM
    ConvertTo-Json -InputObject @($project) -Depth 5 | Set-Content -LiteralPath $projectsPath -Encoding utf8NoBOM
    $policy = Get-Content -LiteralPath $policyPath -Raw | ConvertFrom-Json
    $policy.certificateSha256 = $CertificateSha256.ToUpperInvariant()
    $policy | ConvertTo-Json | Set-Content -LiteralPath $policyPath -Encoding utf8NoBOM
    foreach ($lib in 'SigningHost.ps1','SigningProjects.ps1','SigningTools.ps1') { . (Join-Path $template $lib) }
    $null = Get-SigningHost $hostPath
    $null = Get-SigningProjects $projectsPath
    $null = Get-SigningPolicy $policyPath
    if (![IO.Directory]::Exists($target)) {
        [IO.Directory]::Move($stage.FullName, $target)
    } else {
        $installed = [Collections.Generic.List[IO.FileSystemInfo]]::new()
        try {
            foreach ($entry in (Get-ChildItem -LiteralPath $stage.FullName -Force)) {
                $destinationEntry = Join-Path $target $entry.Name
                if ($entry.PSIsContainer) { [IO.Directory]::Move($entry.FullName, $destinationEntry) }
                else { [IO.File]::Move($entry.FullName, $destinationEntry, $false) }
                $installed.Add($entry)
            }
        } catch {
            foreach ($entry in $installed) {
                $installedPath = Join-Path $target $entry.Name
                if ($entry.PSIsContainer) { [IO.Directory]::Move($installedPath, $entry.FullName) }
                else { [IO.File]::Move($installedPath, $entry.FullName, $false) }
            }
            throw
        }
    }
} finally {
    if ($stage.Exists -and [IO.Directory]::Exists($stage.FullName) -and $stage.Parent.FullName -eq $parent.FullName -and
        $stage.Name -cmatch '\A\.signer-[a-f0-9]{32}\z') { Remove-Item -LiteralPath $stage.FullName -Recurse -Force }
}
Write-Host "Created the private signer files in $target. Review README.md before committing them to the private $Coordinator main branch."
