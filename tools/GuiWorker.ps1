#requires -Version 7.6
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('Status','Queue','Sign','Reject','Retry','Setup','Archive')][string]$Mode,
    [Parameter(Mandatory)][string]$WorkerCheckout,
    [ValidatePattern('\A[A-Za-z0-9][A-Za-z0-9_.-]{0,63}\z')][string]$WorkerName = [Environment]::MachineName,
    [string]$Repository,
    [long]$RunId,
    [int]$Attempt,
    [ValidateRange(1,3650)][int]$ArchiveDays = 90,
    [ValidateRange(1,1000)][int]$ArchiveRecords = 120,
    [object[]]$ArchiveKnown = @(),
    [string[]]$ArchiveSkipped = @()
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$repoPattern = '\A[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9][A-Za-z0-9_.-]*\z'
$env:GH_PROMPT_DISABLED = '1'
# Use the operator's stored GitHub CLI login. Never hand an ambient CI token or verbose HTTP headers to a listener.
foreach ($key in 'GH_TOKEN', 'GITHUB_TOKEN', 'GH_ENTERPRISE_TOKEN', 'GITHUB_ENTERPRISE_TOKEN', 'GH_DEBUG') {
    [Environment]::SetEnvironmentVariable($key, $null)
}
function Send-Record([hashtable]$Record) {
    [Console]::Out.WriteLine(($Record | ConvertTo-Json -Depth 5 -Compress))
    [Console]::Out.Flush()
}
function Send-Trace([string]$Message, $GitHubAt) {
    $event = @{ type = 'trace'; message = $Message; at = [DateTimeOffset]::UtcNow.ToString('o') }
    if ($GitHubAt) { $event.githubAt = ([DateTimeOffset]$GitHubAt).ToUniversalTime().ToString('o') }
    Send-Record $event
}
function Read-GitHub([string]$Endpoint) {
    $output = & gh api --hostname github.com --method GET $Endpoint 2>&1
    if ($LASTEXITCODE) { throw "GitHub could not read $Endpoint. Check gh auth status and repository access. $($output -join ' ')" }
    ($output -join [Environment]::NewLine) | ConvertFrom-Json -DateKind String
}
function Get-TrustedCheckout {
    $checkout = (Get-Item -LiteralPath $WorkerCheckout -ErrorAction Stop).FullName
    $root = & git -C $checkout rev-parse --show-toplevel 2>$null
    if ($LASTEXITCODE -or !$root -or [IO.Path]::GetFullPath($root) -ine [IO.Path]::TrimEndingDirectorySeparator($checkout)) {
        throw 'Choose the root directory of a trusted private signer Git checkout.'
    }
    $configPath = Join-Path $checkout 'signing-host.json'
    if (!(Test-Path -LiteralPath $configPath -PathType Leaf)) { throw 'Update the private signer checkout to the version with signing-host.json and GUI support.' }
    $coordinator = (Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json).coordinator
    if ($coordinator -cnotmatch $repoPattern) { throw 'Set coordinator to owner/repository in signing-host.json.' }
    $remote = & git -C $checkout remote get-url origin 2>$null
    if ($LASTEXITCODE -or $remote -inotmatch ('\A(?:https://github\.com/|git@github\.com:|ssh://git@github\.com/)' +
        [regex]::Escape($coordinator) + '(?:\.git)?/?\z')) { throw 'The checkout origin must be the configured private GitHub coordinator repository.' }
    $branch = & git -C $checkout branch --show-current 2>$null
    if ($LASTEXITCODE -or $branch -cne 'main') { throw 'Switch the trusted private signer checkout to main.' }
    $repoInfo = Read-GitHub "repos/$coordinator"
    if ($repoInfo.full_name -ine $coordinator -or $repoInfo.private -ne $true -or $repoInfo.default_branch -cne 'main') {
        throw 'The configured coordinator must be a private repository with default branch main.'
    }
    $files = @('signing-host.json','signing-projects.json','signing-policy.json','SigningHost.ps1','SigningProjects.ps1',
        'SigningTools.ps1','SigningQueue.ps1','SigningWorker.ps1','WaitingConsole.ps1')
    $null = & git -C $checkout ls-files --error-unmatch -- @files 2>$null
    if ($LASTEXITCODE) { throw 'The private checkout is missing tracked worker files. Commit the prepared template to private main and refresh the checkout.' }
    $changes = & git -C $checkout status --porcelain -- @files 2>$null
    if ($LASTEXITCODE -or $changes) { throw 'The local worker scripts or policy have pending edits. Review them on private main, then refresh this checkout.' }
    $head = & git -C $checkout rev-parse HEAD 2>$null
    if ($LASTEXITCODE -or $head -cnotmatch '\A[0-9a-f]{40}\z') { throw 'Could not identify the private worker revision.' }
    $ancestry = Read-GitHub "repos/$coordinator/compare/${head}...main?per_page=1"
    if ($ancestry.status -cnotin 'identical','ahead' -or $ancestry.merge_base_commit.sha -cne $head) { throw 'The private worker revision must be on the coordinator main branch.' }
    if ($Mode -ceq 'Archive') { $script:archivePolicyRevision = $head }
    return $checkout
}
function Get-ReviewLink($Item) {
    $source = $Item.Repository
    if (!$history.ContainsKey($source)) {
        try { $history[$source] = @(Read-GitHub "repos/$source/releases?per_page=100") }
        catch { $history[$source] = @() }
    }
    $previous = $history[$source] | Where-Object {
        !$_.draft -and $_.published_at -and [DateTimeOffset]$_.published_at -lt $Item.CreatedAt -and $_.tag_name -cne $Item.Ref
    } | Sort-Object { [DateTimeOffset]$_.published_at } -Descending | Select-Object -First 1
    if ($previous) { return "https://github.com/$source/compare/$([Uri]::EscapeDataString($previous.tag_name))...$($Item.Sha)" }
    return "https://github.com/$source/commit/$($Item.Sha)"
}

$account = ''
try {
    $checkout = Get-TrustedCheckout
    . (Join-Path $checkout 'SigningHost.ps1')
    $settings = Get-SigningHost
    if ($Mode -eq 'Status') {
        $account = (Read-GitHub 'user').login
        $registered = Join-Path $settings.Root 'actions-runner/.runner'
        $message = "Connected to $($settings.Coordinator). Run Setup to register this worker."
        if (Test-Path -LiteralPath $registered -PathType Leaf) {
            $registration = Get-Content -LiteralPath $registered -Raw | ConvertFrom-Json
            if ($registration.gitHubUrl.TrimEnd('/') -ine "https://github.com/$($settings.Coordinator)" -or
                $registration.agentName -ine $WorkerName) { throw 'The local runner registration belongs to a different repository or worker name. Check Settings.' }
            $message = "Connected to $($settings.Coordinator). Worker registered. The hardware listener starts when you approve a release."
        }
        Send-Record @{ type = 'status'; connected = $true; account = $account; worker = $WorkerName; message = $message }
        return
    }
    if ($Mode -in 'Queue','Retry','Archive') {
        foreach ($script in 'SigningProjects.ps1','SigningQueue.ps1','WaitingConsole.ps1') { . (Join-Path $checkout $script) }
        $projects = @(Get-SigningProjects)
        if ($Mode -eq 'Archive') {
            # The signed desktop binary embeds this helper. This branch supports invoking the shipped script directly.
            if (!(Get-Command -Name Write-SigningArchive -CommandType Function -ErrorAction SilentlyContinue)) {
                . (Join-Path $PSScriptRoot 'SigningArchive.ps1')
            }
            Write-SigningArchive $projects $ArchiveDays $ArchiveRecords $ArchiveKnown $archivePolicyRevision $ArchiveSkipped
            return
        }
        # Older coordinator checkouts still support ordinary approvals. Only opted-in clients receive setup failures.
        $options = @{}
        if ((Get-Command Get-SigningWaiting).Parameters.ContainsKey('IncludeSetupFailures')) { $options.IncludeSetupFailures = $true }
        if ($Mode -eq 'Retry') {
            if (!$options.IncludeSetupFailures) { throw 'Update the private coordinator checkout to retry a setup failure.' }
            $failed = Get-SelectedQueueItem $projects $Repository $RunId $Attempt -IncludeSetupFailures
            if ($failed.Kind -cne 'SetupFailure') { throw 'This attempt is no longer waiting for a setup repair. Refresh Waiting.' }
            Restart-SigningQueueItem $failed -SetupFailure
            Send-Trace "GitHub accepted the retry for $Repository run $RunId. Refresh Waiting to approve the new attempt."
            return
        }
        $history = @{}
        foreach ($item in (Get-SigningWaiting -Projects $projects @options)) {
            $files = @($item.Project.batches[$item.Batch])
            if ($item.Batch -ceq 'app' -and 'setup' -cin $item.Project.batches.Keys) { $files += $item.Project.batches.setup }
            $since = if ($item.WaitingSince) { $item.WaitingSince.ToUniversalTime().ToString('o') }
            Send-Record @{ type = 'item'; repository = $item.Repository; runId = $item.RunId; attempt = $item.Attempt
                title = Get-SigningRowLabel $item; waitingSince = $since; submittedAt = $item.CreatedAt.ToUniversalTime().ToString('o')
                url = $item.Url; changesUrl = Get-ReviewLink $item; files = @($files); failedStep = $item.FailedStep }
        }
        return
    }
    $arguments = @{ WorkerName = $WorkerName; EventSink = { param($message,$at) Send-Trace $message $at } }
    if ($Mode -eq 'Setup') {
        $arguments.Mode = 'Register'
        Send-Trace 'Checking the SDK, minidriver, certificate and private runner registration.'
    } else {
        if ($Repository -cnotmatch $repoPattern -or $RunId -lt 1 -or $Attempt -lt 1) { throw 'Choose a release from Waiting and refresh if its attempt has changed.' }
        $arguments.Mode = 'Review'
        $arguments.SelectedRepository = $Repository
        $arguments.SelectedRun = $RunId
        $arguments.SelectedAttempt = $Attempt
        $arguments.Decision = if ($Mode -eq 'Sign') { 'approved' } else { 'rejected' }
        Send-Trace "Checking $Repository run $RunId, attempt $Attempt."
    }
    & (Join-Path $checkout 'SigningWorker.ps1') @arguments 3>&1 6>&1 | ForEach-Object {
        if ($_ -is [Management.Automation.InformationRecord] -or $_ -is [Management.Automation.WarningRecord]) {
            Send-Trace $_.ToString()
        }
    }
    if ($Mode -eq 'Setup') { Send-Trace 'Setup complete. Open Waiting to select a release.' }
} catch {
    if ($Mode -eq 'Status') {
        Send-Record @{ type = 'status'; connected = $false; account = $account; worker = $WorkerName; message = $_.Exception.Message }
    } else { Send-Trace $_.Exception.Message }
    exit 1
}
