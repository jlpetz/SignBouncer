#Requires -Version 7.6
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('Preview','Prepare','Package','Verify')][string]$Mode,
    [Parameter(Mandatory)][ValidatePattern('\A\d+\.\d+\.\d+(?:-[A-Za-z0-9.-]+)?(?:\+[A-Za-z0-9.-]+)?\z')][string]$Version,
    [ValidatePattern('\A[A-Fa-f0-9]{64}\z')][string]$CertificateSha256,
    [string]$Executable,
    [string]$OutputDirectory
)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$root = Split-Path -Parent $PSScriptRoot
. "$root/template/source/Authenticode.ps1"
. "$root/template/source/SigningEnvironment.ps1"
. "$PSScriptRoot/Inno.ps1"

$appFile = 'SignBouncer.exe'
if (!$Executable) { $Executable = Join-Path $root "target/release/$appFile" }
if (!$OutputDirectory) { $OutputDirectory = Join-Path $root 'target/distribution' }
$out = [IO.Directory]::CreateDirectory($OutputDirectory).FullName
$state = Join-Path $out 'state'
$stage = Join-Path $state 'payload'
$inputApp = Join-Path $state 'original-app'
$inputSetup = Join-Path $state 'original-setup'
$signedApp = Join-Path $state 'signed-app'
# Existing coordinators authorize the exact lowercase filename in the detached signing request.
$signingFile = 'signbouncer.exe'
$appNames = @($signingFile,'uninstaller.exe')
$installerName = 'setup.exe'
$assets = Join-Path $out 'assets'

function New-ProductStage {
    $null = New-Item -Type Directory -Path $stage
    Copy-Item -LiteralPath $Executable -Destination (Join-Path $stage $appFile)
    Copy-Item -LiteralPath (Join-Path $root 'assets/SignBouncer.ico') -Destination (Join-Path $stage 'SignBouncer.ico')
    # Only tracked distribution inputs are eligible. This keeps local checkouts, configuration and key material out of packages.
    $files = @(git -C $root -c core.quotepath=false ls-files -- 'README.md' 'LICENSE*' 'docs' 'tools/*.ps1' 'tools/worker-template-history.json' 'template' '.github/workflows/request-signatures.yml')
    if ($LASTEXITCODE -ne 0) { throw 'Unable to list tracked support files.' }
    foreach ($required in 'README.md','LICENSE-APACHE','LICENSE-MIT','docs/setup.md','tools/GuiWorker.ps1','tools/Configure-Source.ps1',
        'tools/Initialize-Signer.ps1','tools/ProjectSetup.ps1','tools/SetupGitHub.ps1','tools/SigningArchive.ps1','tools/WorkerTemplate.ps1',
        'tools/WorkerCompatibility.ps1','tools/WorkerSettings.ps1','tools/QueueCertificate.ps1','tools/worker-template-history.json','template/signer/signbouncer-worker.json',
        'template/signer/LiveSourceRun.ps1','template/signer/SigningAdmission.ps1','template/signer/SigningRounds.ps1','template/signer/Test-SigningCard.ps1',
        'template/signer/.github/workflows/sign.yml','template/source/SigningEnvironment.ps1','template/source/SigningRequest.ps1','.github/workflows/request-signatures.yml') {
        if ($required -cnotin $files) { throw "Missing tracked distribution input $required." }
    }
    foreach ($file in $files) {
        # Ship the bridge as a ready-to-copy file with the source template.
        $relative = if ($file -ceq '.github/workflows/request-signatures.yml') { 'template/source/request-signatures.yml' } else { $file }
        $target = Join-Path $stage $relative
        $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($target))
        [IO.File]::Copy((Join-Path $root $file), $target)
    }
}
function Save-PortableZip([string]$Path) {
    $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path))
    [IO.Compression.ZipFile]::CreateFromDirectory($stage, $Path, [IO.Compression.CompressionLevel]::Optimal, $false)
}
function Assert-SameFile([string]$First, [string]$Second) {
    if ((Get-FileHash -LiteralPath $First).Hash -cne (Get-FileHash -LiteralPath $Second).Hash) { throw "Installed bytes differ for $First." }
}

if ($Mode -in 'Preview','Prepare') { New-ProductStage }
if ($Mode -eq 'Preview') {
    Save-PortableZip (Join-Path $assets "SignBouncer-$Version-unsigned-preview-windows-x64.zip")
    return
}

$work = [IO.Directory]::CreateTempSubdirectory('signbouncer-release-')
try {
    $leaf = Join-Path $state 'public.cer'
    if ($Mode -eq 'Prepare') { Write-ReleaseCertificate $leaf }
    elseif (!(Test-Path -LiteralPath $leaf -PathType Leaf)) { throw 'The retained build is missing its signing certificate. Start a fresh build.' }
    $tool = Find-ReleaseSignTool
    if ($Mode -in 'Prepare','Package') {
        $compiler = Install-Inno $work.FullName
        $templates = [IO.Directory]::CreateDirectory((Join-Path $work.FullName 'templates')).FullName
        $output = [IO.Directory]::CreateDirectory((Join-Path $work.FullName 'compiled')).FullName
    }
    if ($Mode -eq 'Prepare') {
        Invoke-Inno $compiler $templates $output -Prepare
        $template = Get-Template $templates
        [void][IO.Directory]::CreateDirectory($inputApp)
        [IO.File]::Copy($template.FullName, (Join-Path $inputApp 'uninstaller.exe'))
        Set-Content -LiteralPath (Join-Path $state 'uninstaller-template.txt') -Value $template.Name -NoNewline
        [IO.File]::Copy((Join-Path $stage $appFile), (Join-Path $inputApp $signingFile))
        New-ReleaseSigningTemplates $tool $appNames $inputApp (Join-Path $state 'request-app') $leaf
        # The first Inno pass returns 2 when it produces the unsigned uninstaller.
        $global:LASTEXITCODE = 0
        return
    }
    if (!$CertificateSha256) { throw 'Pass the expected signing-policy certificate fingerprint.' }
    $batch = if ($Mode -eq 'Package') { 'app' } else { 'setup' }
    $names = if ($Mode -eq 'Package') { $appNames } else { @('setup.exe') }
    $timestamp = if ($env:SIGNING_TIMESTAMP_URL) { $env:SIGNING_TIMESTAMP_URL } else { 'http://timestamp.digicert.com' }
    $originals = Join-Path $state "original-$batch"
    $destination = Join-Path $state "signed-$batch"
    Complete-ReleaseSigningBatch $tool $names $originals (Join-Path $state "request-$batch") (Join-Path $out "signatures-$batch") $destination $leaf $CertificateSha256 $timestamp
    foreach ($name in $names) {
        Assert-SigningOnlyChange (Join-Path $originals $name) (Join-Path $destination $name)
        Assert-TrustedSignature (Join-Path $destination $name) $tool $CertificateSha256
    }
    if ($Mode -eq 'Package') {
        $template = Get-Content -LiteralPath (Join-Path $state 'uninstaller-template.txt') -Raw
        if ($template -cnotmatch '\Auninst-7\.1\.0-[a-fA-F0-9]{10}\.e64\z') { throw 'Unexpected uninstaller template name.' }
        [IO.File]::Copy((Join-Path $signedApp 'uninstaller.exe'), (Join-Path $templates $template))
        [IO.File]::Copy((Join-Path $signedApp $signingFile), (Join-Path $stage $appFile), $true)
        Invoke-Inno $compiler $templates $output
        [void][IO.Directory]::CreateDirectory($inputSetup)
        [IO.File]::Copy((Join-Path $output $installerName), (Join-Path $inputSetup $installerName))
        New-ReleaseSigningTemplates $tool @($installerName) $inputSetup (Join-Path $state 'request-setup') $leaf
        return
    }

    $setup = Join-Path $destination $installerName
    $installed = Join-Path $work.FullName 'install'
    $argsSetup = @('/VERYSILENT','/SUPPRESSMSGBOXES','/NORESTART','/SP-','/NOICONS',"/DIR=""$installed""")
    $process = Start-Process -FilePath $setup -ArgumentList $argsSetup -WindowStyle Hidden -Wait -PassThru
    if ($process.ExitCode) { throw "Verified installer returned exit code $($process.ExitCode)." }
    $installedFiles = @(Get-ChildItem -LiteralPath $installed -Recurse -File -Force | ForEach-Object { [IO.Path]::GetRelativePath($installed, $_.FullName) })
    foreach ($file in Get-ChildItem -LiteralPath $stage -File -Recurse -Force) {
        $relative = [IO.Path]::GetRelativePath($stage, $file.FullName)
        Assert-SameFile $file.FullName (Join-Path $installed $relative)
        $installedFiles = @($installedFiles | Where-Object { $_ -cne $relative })
    }
    # A signed Inno uninstaller keeps its localized messages in an external .msg file.
    if ($installedFiles.Count -ne 3 -or 'unins000.exe' -cnotin $installedFiles -or
        'unins000.dat' -cnotin $installedFiles -or 'unins000.msg' -cnotin $installedFiles) { throw 'Unexpected installed file set.' }
    Assert-SameFile (Join-Path $signedApp 'uninstaller.exe') (Join-Path $installed 'unins000.exe')
    Assert-TrustedSignature (Join-Path $installed 'unins000.exe') $tool $CertificateSha256
    Assert-TrustedSignature (Join-Path $installed $appFile) $tool $CertificateSha256
    Save-PortableZip (Join-Path $assets "SignBouncer-$Version-windows-x64.zip")
    [IO.File]::Copy($setup, (Join-Path $assets "SignBouncer-$Version-setup.exe"))
    $checksums = Get-ChildItem -LiteralPath $assets -File | Sort-Object Name | ForEach-Object { "$((Get-FileHash -LiteralPath $_.FullName).Hash.ToLowerInvariant())  $($_.Name)" }
    $checksums | Set-Content -LiteralPath (Join-Path $assets 'SHA256SUMS.txt') -Encoding ascii
} finally {
    $temp = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetTempPath())
    if ($work.Parent.FullName -ne $temp -or $work.Name -notlike 'signbouncer-release-*') { throw 'Unexpected temporary output directory.' }
    Remove-Item -LiteralPath $work.FullName -Recurse -Force
}
