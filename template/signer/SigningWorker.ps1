#requires -Version 7.6
[CmdletBinding()]
param(
    [ValidateSet('Check', 'Install', 'Register', 'Start', 'Review')][string]$Mode = 'Start',
    [ValidatePattern('\A[A-Za-z0-9][A-Za-z0-9_.-]{0,63}\z')][string]$WorkerName = [Environment]::MachineName,
    [ValidateSet('approved','rejected')][string]$Decision,
    [scriptblock]$EventSink,
    [scriptblock]$ProgressSink,
    [string]$ClientVersion,
    [switch]$RequirePending,
    [object[]]$Selections,
    [string]$SelectedRepository,
    [long]$SelectedRun,
    [int]$SelectedAttempt
)
$ErrorActionPreference = 'Stop'
# Earlier desktop adapters identify a GUI review through EventSink but cannot send a client version.
if ($Mode -eq 'Review' -and $EventSink) {
    $marker = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'signbouncer-worker.json') -Raw | ConvertFrom-Json -AsHashtable
    $versionPattern = '\A(?:0|[1-9][0-9]{0,8})\.(?:0|[1-9][0-9]{0,8})\.(?:0|[1-9][0-9]{0,8})\z'
    if ($marker -isnot [Collections.IDictionary] -or ($marker.schema -isnot [int] -and $marker.schema -isnot [long]) -or
        ($marker.workerProtocol -isnot [int] -and $marker.workerProtocol -isnot [long]) -or $marker.schema -ne 1 -or $marker.workerProtocol -ne 1 -or
        $marker.minimumAppVersion -isnot [string] -or $marker.minimumAppVersion -cnotmatch $versionPattern -or
        $marker.templateVersion -isnot [string] -or $marker.templateVersion -cnotmatch $versionPattern) {
        throw 'Unsupported worker compatibility declaration. Review signbouncer-worker.json before approving this request.'
    }
    $minimum = [version]$marker.minimumAppVersion
    if ([version]$marker.templateVersion -gt $minimum) { $minimum = [version]$marker.templateVersion }
    if ($ClientVersion -cnotmatch $versionPattern -or [version]$ClientVersion -lt $minimum) {
        throw "Update SignBouncer to a compatible release (v$minimum or later) before approving this request."
    }
}
. (Join-Path $PSScriptRoot 'SigningTools.ps1')
. (Join-Path $PSScriptRoot 'SigningHost.ps1')
Assert-SigningPlatform

$hostSettings = Get-SigningHost
$repoUrl = "https://github.com/$($hostSettings.Coordinator)"
$runnerLabel = $hostSettings.RunnerLabel
$workerRoot = $hostSettings.Root
$runnerDir = Join-Path $workerRoot 'actions-runner'
$runnerConfig = Join-Path $runnerDir '.runner'

if ($Mode -in 'Register', 'Start', 'Review') { Assert-SigningSession }
if ($Mode -in 'Start', 'Review') {
    . (Join-Path $PSScriptRoot 'SigningProjects.ps1')
    . (Join-Path $PSScriptRoot 'WaitingConsole.ps1')
}

function Get-CheckedDownload([string]$Uri, [string]$Path, [string]$Sha256, [string]$Publisher) {
    Invoke-WebRequest -Uri $Uri -OutFile $Path
    if ((Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash -ne $Sha256) {
        throw "The downloaded $([IO.Path]::GetFileName($Path)) failed its pinned SHA-256 check."
    }
    if ($Publisher -and -not (Test-TrustedPublisher $Path $Publisher)) {
        throw "The downloaded installer does not have a valid $Publisher signature."
    }
}

function Install-MissingPrerequisites([bool]$NeedSdk, [bool]$NeedDriver) {
    if (-not ($NeedSdk -or $NeedDriver)) { Write-Host 'The Windows signing prerequisites are installed.'; return }
    $principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'Run SigningWorker.ps1 -Mode Install in an elevated PowerShell 7.6+ window to install the missing machine prerequisites.'
    }
    $scratch = [IO.Directory]::CreateTempSubdirectory('signing-worker-')
    try {
        if ($NeedSdk) {
            $exe = Join-Path $scratch.FullName 'winsdksetup.exe'
            Get-CheckedDownload 'https://download.microsoft.com/download/e6cfffdc-0d3e-4c6c-96d7-d491da459a07/KIT_BUNDLE_WINDOWSSDK_MEDIACREATION/winsdksetup.exe' `
                $exe 'e8e264aca8bc34abdf592352bf09f986a85cdb96db0efba405ca9e149181fe61' 'Microsoft Corporation'
            $process = Start-Process -FilePath $exe -ArgumentList '/quiet /norestart /features OptionId.SigningTools' -Wait -PassThru -WindowStyle Hidden
            if ($process.ExitCode -notin 0, 3010) { throw "Windows SDK Signing Tools installer failed ($($process.ExitCode))." }
            if ($process.ExitCode -eq 3010) { Write-Warning 'Windows SDK setup requested a restart.' }
        }
        if ($NeedDriver) {
            $msi = Join-Path $scratch.FullName 'YubiKey-Minidriver.msi'
            Get-CheckedDownload 'https://downloads.yubico.com/support/YubiKey-Minidriver-5.0.4.273-x64.msi' `
                $msi '4c657c148c6da60127094f8a64345317906a49df25c3aad0898c0fefa6e07fb3' 'Yubico AB'
            $msiexec = Join-Path ([Environment]::SystemDirectory) 'msiexec.exe'
            $arguments = "/i `"$msi`" /qn /norestart"
            if (Test-RdpSigningSession) { $arguments += ' INSTALL_LEGACY_NODE=1' }
            $process = Start-Process -FilePath $msiexec -ArgumentList $arguments -Wait -PassThru -WindowStyle Hidden
            if ($process.ExitCode -notin 0, 3010) { throw "Yubico minidriver installer failed ($($process.ExitCode))." }
            if ($process.ExitCode -eq 3010) { Write-Warning 'Yubico setup requested a restart.' }
        }
    } finally {
        foreach ($name in 'winsdksetup.exe', 'YubiKey-Minidriver.msi') {
            $file = Join-Path $scratch.FullName $name
            if (Test-Path -LiteralPath $file) { Remove-Item -LiteralPath $file }
        }
        $scratch.Delete()
    }
    Write-Host 'Reinsert the token after any requested restart. Run the worker from the signing account.'
}

function Install-RunnerArchive {
    if (Test-Path -LiteralPath $runnerDir) {
        $listener = Join-Path $runnerDir 'bin\Runner.Listener.exe'
        if (-not (Test-Path -LiteralPath $listener -PathType Leaf) -or -not (Test-Path -LiteralPath (Join-Path $runnerDir 'run.cmd') -PathType Leaf)) {
            throw "Incomplete installation at $runnerDir. Stop the worker and move that directory aside before retrying."
        }
        return
    }
    if ($Mode -eq 'Start' -and (Read-Host 'Install the pinned GitHub Actions runner in this signing account now? [y/N]') -notin 'y', 'yes') {
        throw 'Runner setup stopped. Use -Mode Register when ready.'
    }
    $scratch = [IO.Directory]::CreateDirectory((Join-Path $workerRoot ('runner-' + [guid]::NewGuid())))
    try {
        $zip = Join-Path $scratch.FullName 'runner.zip'
        Get-CheckedDownload 'https://github.com/actions/runner/releases/download/v2.339.0/actions-runner-win-x64-2.339.0.zip' `
            $zip '49e22434985b55afba13e17301bdb2a67eee043f5528f65f261a6e7dda2bfded' ''
        $unpack = Join-Path $scratch.FullName 'unpacked'
        [IO.Compression.ZipFile]::ExtractToDirectory($zip, $unpack)
        [IO.Directory]::Move($unpack, $runnerDir)
    } finally {
        # This new random directory is private to this download and is inside workerRoot, including if extraction was interrupted.
        $cleanup = [IO.Path]::GetFullPath($scratch.FullName)
        if ([IO.Path]::GetDirectoryName($cleanup) -ne [IO.Path]::GetFullPath($workerRoot)) { throw 'Unexpected runner staging directory.' }
        Remove-Item -LiteralPath $cleanup -Recurse -Force
    }
}

function Get-RegistrationTokenFromCli {
    $cli = Get-Command gh.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    $path = if ($cli) { $cli.Source } else { Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'GitHub CLI\gh.exe' }
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return }
    $info = [Diagnostics.ProcessStartInfo]::new($path)
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardInput = $info.RedirectStandardOutput = $info.RedirectStandardError = $true
    $info.Environment['GH_PROMPT_DISABLED'] = '1'
    $null = $info.Environment.Remove('GH_DEBUG')
    foreach ($argument in 'api', '--hostname', 'github.com', '--method', 'POST', "repos/$($hostSettings.Coordinator)/actions/runners/registration-token", '--jq', '.token') {
        $info.ArgumentList.Add($argument)
    }
    $process = $null
    try {
        $process = [Diagnostics.Process]::Start($info)
        $process.StandardInput.Close()
        $output = $process.StandardOutput.ReadToEndAsync()
        $discard = $process.StandardError.BaseStream.CopyToAsync([IO.Stream]::Null)
        if (-not $process.WaitForExit(30000)) { $process.Kill($true); $process.WaitForExit(); return }
        $null = $discard.GetAwaiter().GetResult()
        $token = $output.GetAwaiter().GetResult().Trim()
        if ($process.ExitCode -eq 0 -and $token -cne 'null' -and $token -cmatch '\A[!-~]+\z') {
            return ConvertTo-SecureString -String $token -AsPlainText -Force
        }
    } catch {
        # Offline, inaccessible or unauthenticated CLIs fall back to the same hidden owner-supplied token prompt.
        return
    } finally { if ($process) { $process.Dispose() } }
}

function Register-PrivateRunner {
    if (-not (Test-Path -LiteralPath $runnerConfig -PathType Leaf)) {
        $secret = Get-RegistrationTokenFromCli
        if (-not $secret) {
            if ($EventSink) { throw "Open a terminal, sign in with gh auth login to an account with runner administration on $repoUrl, then retry Setup." }
            Write-Host "Get a token from $repoUrl/settings/actions/runners/new and paste it into the hidden prompt."
            $secret = Read-Host 'GitHub runner registration token' -AsSecureString
        }
        if ($secret.Length -eq 0) { throw 'Runner registration needs a fresh registration token.' }
        $info = [Diagnostics.ProcessStartInfo]::new((Join-Path $runnerDir 'bin\Runner.Listener.exe'))
        $info.UseShellExecute = $false
        $info.WorkingDirectory = $runnerDir
        if ($EventSink) {
            $info.CreateNoWindow = $true
            $info.RedirectStandardError = $info.RedirectStandardOutput = $true
        }
        foreach ($arg in 'configure', '--unattended', '--url', $repoUrl, '--labels', $runnerLabel, '--name', $WorkerName, '--work', '_work') {
            $info.ArgumentList.Add($arg)
        }
        # Runner.Listener accepts ACTIONS_RUNNER_INPUT_TOKEN, masks it in its own logs and removes it from its environment at startup.
        try {
            $info.Environment['ACTIONS_RUNNER_INPUT_TOKEN'] = [Net.NetworkCredential]::new('', $secret).Password
            $process = [Diagnostics.Process]::Start($info)
        } finally {
            $null = $info.Environment.Remove('ACTIONS_RUNNER_INPUT_TOKEN')
            $secret.Dispose()
        }
        try {
            if ($EventSink) { $process.BeginOutputReadLine(); $process.BeginErrorReadLine() }
            $process.WaitForExit()
            if ($process.ExitCode -ne 0) { throw "GitHub runner registration failed ($($process.ExitCode))." }
        } finally { $process.Dispose() }
    }
    $registration = Get-Content -LiteralPath $runnerConfig -Raw | ConvertFrom-Json
    if (([string]$registration.gitHubUrl).TrimEnd('/') -ne $repoUrl) {
        throw "The registration in $runnerDir must belong to $repoUrl."
    }
    if ($EventSink -and $registration.agentName -ine $WorkerName) {
        throw "This folder already contains runner '$($registration.agentName)'. Select that worker name in the app or configure a fresh storageDirectory."
    }
    if (Test-Path -LiteralPath (Join-Path $runnerDir '.service')) { throw 'This registration is installed as a service. Use an interactive runner.' }
    Write-Host "Runner '$($registration.agentName)' is registered for $repoUrl."
}

function Invoke-SelectedReview {
    . (Join-Path $PSScriptRoot 'SigningQueue.ps1')
    if (!$Decision) { throw 'A signing decision is required.' }
    if ($Selections) {
        if ($Decision -cne 'approved' -or !$RequirePending -or !$EventSink -or !$ProgressSink) { throw 'The attended desktop must confirm this selection.' }
        . "$PSScriptRoot/SigningRounds.ps1"
        $registration = Get-Content -LiteralPath $runnerConfig -Raw | ConvertFrom-Json
        Invoke-SigningRounds -Projects @(Get-SigningProjects) -Selections $Selections -Coordinator $hostSettings.Coordinator -Registration $registration -RunnerFactory {
            param($selected) Start-SelectedSigningRunner $runnerDir $selected
        }
        return
    }
    $item = Get-SelectedQueueItem @(Get-SigningProjects) $SelectedRepository $SelectedRun $SelectedAttempt
    if ($RequirePending -and $item.Kind -cne 'Pending') {
        throw 'This attempt is no longer waiting for approval. Refresh Waiting to see its available actions.'
    }
    Invoke-SigningSelection $item $Decision { param($selected) Start-SelectedSigningRunner $runnerDir $selected } -FailOnError
}

if ($Mode -eq 'Review' -and $Decision -eq 'rejected') { Invoke-SelectedReview; return }
$signTool = Find-WindowsSignTool
$driver = Find-YubicoMinidriver
Write-Host "Windows SDK SignTool   $($signTool ?? 'missing')"
Write-Host "YubiKey Minidriver     $($driver ?? 'missing')"
if ($Mode -ne 'Install' -or $driver) { Assert-RdpYubicoMinidriver $driver }
if ($Mode -eq 'Install') {
    Install-MissingPrerequisites (-not $signTool) (-not $driver)
    return
}
if ($Mode -eq 'Check') {
    $cli = Get-Command -Name ykman.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    Write-Host "ykman (optional)       $($cli.Source ?? 'absent from PATH')"
    $authenticator = Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'Yubico\Yubico Authenticator\authenticator.exe'
    Write-Host "Authenticator          $(if (Test-Path -LiteralPath $authenticator) { $authenticator } else { 'optional, absent from default location' })"
    Write-Host "Runner registration    $(Test-Path -LiteralPath $runnerConfig -PathType Leaf)"
}
if (-not $signTool -or -not $driver) { Write-Warning 'Run SigningWorker.ps1 -Mode Install in an elevated PowerShell 7.6+ window for the missing prerequisites.' }
$policy = Get-SigningPolicy
$cert = Get-WorkerCertificate $policy.Sha256
$status = Get-CertificateStatus $cert $policy
Write-Host $status.Display
Assert-CurrentCertificate $status
if (-not $signTool -or -not $driver) { throw 'The worker is missing machine prerequisites. See the Install command above.' }
if ($Mode -eq 'Check') { return }

# The public repository API returns 404 for a private repo without credentials. Refuse a public repo or indeterminate response.
$visibility = Invoke-WebRequest "https://api.github.com/repos/$($hostSettings.Coordinator)" -SkipHttpErrorCheck -TimeoutSec 20
if ($visibility.StatusCode -ne 404) { throw "Expected a private signing repository (anonymous API status $($visibility.StatusCode)). Check its visibility." }
$null = [IO.Directory]::CreateDirectory($workerRoot)
try {
    $lock = [IO.File]::Open((Join-Path $workerRoot 'worker.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
} catch [IO.IOException] {
    if (($_.Exception.HResult -band 0xffff) -eq 32 -and $Mode -eq 'Start') {
        Write-Host 'Another signing worker is already registering or running under this account.'
        return
    }
    throw "Another worker is active or the signing account cannot lock $workerRoot."
}
$callerGhToken = $env:GH_TOKEN
$callerGitHubToken = $env:GITHUB_TOKEN
try {
    # Registration uses the CLI's stored login. Configuration and every runner job start without the caller's ambient GitHub tokens.
    $env:GH_TOKEN = $null
    $env:GITHUB_TOKEN = $null
    if ($Mode -eq 'Review' -and !(Test-Path -LiteralPath $runnerConfig -PathType Leaf)) { throw 'Register this worker using Setup before signing.' }
    Install-RunnerArchive
    Register-PrivateRunner
    if ($Mode -eq 'Review') {
        Invoke-SelectedReview
    } elseif ($Mode -eq 'Start') {
        . (Join-Path $PSScriptRoot 'SigningQueue.ps1')
        Start-SigningConsole -Projects @(Get-SigningProjects) -RunnerDirectory $runnerDir -TraceDirectory (Join-Path $workerRoot logs)
    }
} finally {
    $env:GH_TOKEN = $callerGhToken
    $env:GITHUB_TOKEN = $callerGitHubToken
    $lock.Dispose()
}
