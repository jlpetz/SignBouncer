#requires -Version 7.6
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('Status','Queue','Sign','Reject','Retry','Dismiss','Retention','Setup','Archive')][string]$Mode,
    [Parameter(Mandatory)][string]$WorkerCheckout,
    [string]$ExpectedCoordinator,
    [string]$AppVersion,
    [ValidatePattern('\A[A-Za-z0-9][A-Za-z0-9_.-]{0,63}\z')][string]$WorkerName = [Environment]::MachineName,
    [string]$Repository,
    [long]$RunId,
    [int]$Attempt,
    [ValidateRange(31,3650)][int]$ArchiveDays = 90,
    [ValidateRange(1,1000)][int]$ArchiveRecords = 120,
    [object[]]$ArchiveKnown = @(),
    [string[]]$ArchiveSkipped = @(),
    [hashtable]$ArchivePages,
    [switch]$UseLocalArchive,
    [string]$ArchiveFile,
    [switch]$WithRetention,
    [int]$ExpectedDays,
    [int]$ExpectedRecords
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
function Send-Trace([string]$Message, $GitHubAt, [switch]$Terminal) {
    $event = @{ type = 'trace'; message = $Message; at = [DateTimeOffset]::UtcNow.ToString('o') }
    if ($GitHubAt) { $event.githubAt = ([DateTimeOffset]$GitHubAt).ToUniversalTime().ToString('o') }
    if ($Terminal) { $event.terminal = $true }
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
    if ($ExpectedCoordinator) {
        if ($ExpectedCoordinator -cnotmatch $repoPattern -or $ExpectedCoordinator -ine $coordinator) {
            throw 'This checkout belongs to a different signing queue. Review the saved checkout in Queues.'
        }
    }
    $remote = & git -C $checkout remote get-url origin 2>$null
    if ($LASTEXITCODE -or $remote -inotmatch ('\A(?:https://github\.com/|git@github\.com:|ssh://git@github\.com/)' +
        [regex]::Escape($coordinator) + '(?:\.git)?/?\z')) { throw 'The checkout origin must be the configured private GitHub coordinator repository.' }
    $branch = & git -C $checkout branch --show-current 2>$null
    if ($LASTEXITCODE -or $branch -cne 'main') { throw 'Switch the trusted private signer checkout to main.' }
    $repoInfo = Read-GitHub "repos/$coordinator"
    $script:canWriteCoordinator = $repoInfo.permissions.push -eq $true
    if ($repoInfo.full_name -ine $coordinator -or $repoInfo.private -ne $true -or $repoInfo.default_branch -cne 'main') {
        throw 'The configured coordinator must be a private repository with default branch main.'
    }
    $files = @('signing-host.json','signing-projects.json','signing-policy.json','SigningHost.ps1','SigningProjects.ps1',
        'SigningTools.ps1','SigningQueue.ps1','SigningWorker.ps1','WaitingConsole.ps1')
    if (Test-Path -LiteralPath (Join-Path $checkout 'SigningProgress.ps1')) { $files += 'SigningProgress.ps1' }
    $null = & git -C $checkout ls-files --error-unmatch -- @files 2>$null
    if ($LASTEXITCODE) { throw 'The private checkout is missing tracked worker files. Commit the prepared template to private main and refresh the checkout.' }
    $changes = & git -C $checkout status --porcelain -- @files 2>$null
    if ($LASTEXITCODE -or $changes) { throw 'The local worker scripts or policy have pending edits. Review them on private main, then refresh this checkout.' }
    $head = & git -C $checkout rev-parse HEAD 2>$null
    if ($LASTEXITCODE -or $head -cnotmatch '\A[0-9a-f]{40}\z') { throw 'Could not identify the private worker revision.' }
    # Use main as the comparison base so the same response identifies its exact tip even if this checkout is several commits behind.
    $ancestry = Read-GitHub "repos/$coordinator/compare/main...${head}?per_page=1"
    if ($ancestry.status -cnotin 'identical','behind' -or $ancestry.merge_base_commit.sha -cne $head -or
        $ancestry.base_commit.sha -cnotmatch '\A[a-f0-9]{40}\z') { throw 'The private worker revision must be on the coordinator main branch.' }
    $script:checkoutHead = $head
    $script:coordinatorHead = $ancestry.base_commit.sha
    $script:coordinatorName = $repoInfo.full_name
    if ($Mode -ceq 'Archive') { $script:archivePolicyRevision = "$coordinatorName/${head}" }
    return $checkout
}

function Read-WorkerMainMarker([string]$Checkout) {
    # The tree is addressed by the same immutable commit shown in Setup. A missing entry is legacy;
    # an API failure, unexpected object mode or unreadable blob cannot establish compatibility.
    $rootTree = Read-GitHub "repos/$coordinatorName/git/trees/$coordinatorHead"
    if ($rootTree.truncated -ne $false -or $rootTree.tree -isnot [array]) { throw 'Could not verify the private main compatibility declaration.' }
    $entry = @($rootTree.tree | Where-Object path -IEQ 'signbouncer-worker.json')
    $script:policyUpdateRequired = $false
    foreach ($name in 'signing-projects.json','signing-policy.json') {
        $policy = @($rootTree.tree | Where-Object path -IEQ $name)
        if ($policy.Count -ne 1 -or $policy[0].mode -cne '100644' -or $policy[0].path -cne $name -or
            $policy[0].type -cne 'blob' -or $policy[0].sha -cnotmatch '\A[0-9a-f]{40}\z') { throw "Could not verify $name on private main." }
        $localPolicy = & git --no-replace-objects -C $checkout rev-parse "${checkoutHead}:$name" 2>$null
        if ($LASTEXITCODE -ne 0 -or $localPolicy -cnotmatch '\A[0-9a-f]{40}\z') { throw "Could not identify $name in the worker checkout." }
        if ($localPolicy -cne $policy[0].sha) { $script:policyUpdateRequired = $true }
    }
    if (!$entry.Count) { return }
    if ($entry.Count -ne 1 -or $entry[0].path -cne 'signbouncer-worker.json' -or $entry[0].type -cne 'blob' -or $entry[0].mode -cne '100644' -or
        $entry[0].size -lt 2 -or $entry[0].size -gt 4096 -or $entry[0].sha -cnotmatch '\A[a-f0-9]{40}\z') { throw 'Invalid private main worker compatibility declaration.' }
    $blob = Read-GitHub "repos/$coordinatorName/git/blobs/$($entry[0].sha)"
    if ($blob.encoding -cne 'base64' -or $blob.sha -cne $entry[0].sha -or !$blob.content) { throw 'Could not verify the worker declaration on private main.' }
    Read-WorkerMarker ([Text.UTF8Encoding]::new($false,$true).GetString([Convert]::FromBase64String($blob.content)))
}

function Test-CurrentWorkerCompatibility([string]$Checkout) {
    try {
        $local = Get-WorkerMarkerAtCommit $Checkout $checkoutHead
        $check = Get-WorkerCompatibility $local $AppVersion
        if (!$check.Compatible -or $checkoutHead -ceq $coordinatorHead) { return $check }
        $target = Read-WorkerMainMarker $Checkout
        $check = Get-WorkerCompatibility $target $AppVersion
        if ($check.Compatible -and $null -ne $local -and ($null -eq $target -or
            [version]$target.templateVersion -lt [version]$local.templateVersion -or [version]$target.minimumAppVersion -lt [version]$local.minimumAppVersion)) {
            throw 'Private main removed or lowered the worker compatibility declaration. Review the change with the coordinator administrator.'
        }
        return $check
    } catch { return @{ Compatible=$false; Reason=$_.Exception.Message; RequiredAppVersion=$null } }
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
    if (!(Get-Command Get-WorkerCompatibility -CommandType Function -ErrorAction SilentlyContinue)) { . "$PSScriptRoot/WorkerCompatibility.ps1" }
    if (!$PSBoundParameters.ContainsKey('AppVersion')) {
        $AppVersion = (Get-Content -LiteralPath "$PSScriptRoot/../template/signer/signbouncer-worker.json" -Raw | ConvertFrom-Json).templateVersion
    }
    $checkout = Get-TrustedCheckout
    $compatibility = Test-CurrentWorkerCompatibility $checkout
    if (!$compatibility.Compatible) {
        if ($Mode -ceq 'Status') {
            Send-Record @{ type='status'; connected=$true; account=(Read-GitHub 'user').login; worker=$WorkerName; message='Connected to the private coordinator.'
                coordinator=$coordinatorName; checkoutHead=$checkoutHead; coordinatorHead=$coordinatorHead
                compatibilityError=$compatibility.Reason; requiredAppVersion=$compatibility.RequiredAppVersion }
            return
        }
        throw $compatibility.Reason
    }
    if ($policyUpdateRequired -and $Mode -cin 'Queue','Sign','Reject','Retry','Dismiss') {
        throw 'The signing policy changed on private main. Use Setup → Worker script updates to update this checkout.'
    }
    # Parameter discovery can execute dynamicparam. Check compatibility before loading any checkout code.
    $workerParameters = (Get-Command (Join-Path $checkout 'SigningWorker.ps1')).Parameters
    if ($workerParameters.ContainsKey('ProgressSink') -and !(Test-Path -LiteralPath (Join-Path $checkout 'SigningProgress.ps1') -PathType Leaf)) {
        throw 'The private worker is missing its tracked signing progress helper.'
    }
    . (Join-Path $checkout 'SigningHost.ps1')
    $settings = Get-SigningHost
    if ($settings.Coordinator -ine $coordinatorName) { throw 'The worker settings differ from the selected signing queue.' }
    $registered = Join-Path $settings.Root 'actions-runner/.runner'
    $hasRunner = Test-Path -LiteralPath $registered -PathType Leaf
    if ($hasRunner -and $Mode -cin 'Status','Sign','Setup','Reject') {
        $registration = Get-Content -LiteralPath $registered -Raw | ConvertFrom-Json
        if (!$registration.gitHubUrl -or $registration.gitHubUrl.TrimEnd('/') -ine "https://github.com/$coordinatorName" -or
            $registration.agentName -ine $WorkerName) { throw 'The local runner registration belongs to a different repository or worker name. Review the worker folder and name for this queue.' }
    }
    if ($Mode -eq 'Status') {
        $account = (Read-GitHub 'user').login
        $message = "Connected to $($settings.Coordinator). Run Setup to register this worker."
        if ($hasRunner) {
            $message = "Connected to $($settings.Coordinator). Worker registered. The hardware listener starts when you approve a release."
        }
        Send-Record @{ type = 'status'; connected = $true; account = $account; worker = $WorkerName; message = $message
            coordinator = $coordinatorName; checkoutHead = $checkoutHead; coordinatorHead = $coordinatorHead; policyUpdateRequired = [bool]$policyUpdateRequired }
        return
    }
    if ($Mode -in 'Queue','Retry','Dismiss','Retention','Archive') {
        foreach ($script in 'SigningProjects.ps1','SigningQueue.ps1','WaitingConsole.ps1') { . (Join-Path $checkout $script) }
        $projects = @(Get-SigningProjects)
        if ($Mode -eq 'Archive') {
            # The signed desktop binary embeds this helper. This branch supports invoking the shipped script directly.
            if (!(Get-Command -Name Write-SigningArchive -CommandType Function -ErrorAction SilentlyContinue)) {
                . (Join-Path $PSScriptRoot 'SigningArchive.ps1')
            }
            Write-SigningArchive $projects $ArchiveDays $ArchiveRecords $ArchiveKnown $archivePolicyRevision $ArchiveSkipped $ArchivePages -UseLocalArchive:$UseLocalArchive -ArchiveFile $ArchiveFile
            return
        }
        # Older coordinator checkouts still support ordinary approvals. Only opted-in clients receive setup failures.
        $options = @{}
        if ((Get-Command Get-SigningWaiting).Parameters.ContainsKey('IncludeSetupFailures')) { $options.IncludeSetupFailures = $true }
        $canDismiss = $canWriteCoordinator -and [bool](Get-Command Hide-FailedSigningQueueItem -CommandType Function -ErrorAction SilentlyContinue)
        $hasPolicy = [bool](Get-Command Set-QueueRetention -CommandType Function -ErrorAction SilentlyContinue)
        if ($Mode -eq 'Retention') {
            if (!$hasPolicy -or !$canWriteCoordinator) { throw 'Saving shared retention requires an updated coordinator checkout and Contents write access.' }
            Set-QueueRetention $ArchiveDays $ArchiveRecords $ExpectedDays $ExpectedRecords
            Send-Record @{type='retention'; days=$ArchiveDays; records=$ArchiveRecords; canEdit=$true}
            return
        }
        if ($Mode -eq 'Queue' -and $WithRetention -and $hasPolicy) {
            $shared = Get-QueueDismissals
            $options.DismissalState = $shared
            Send-Record @{type='retention'; days=$shared.Days; records=$shared.Limit; canEdit=$canWriteCoordinator}
        }
        if ($Mode -eq 'Dismiss') {
            if (!$canDismiss) { throw 'Dismiss requires an updated private coordinator checkout and write access to its queue state branch.' }
            Hide-FailedSigningQueueItem $projects $Repository $RunId $Attempt
            Send-Trace "Dismissed $Repository run $RunId attempt $Attempt from the shared Waiting list. Its release result stays in Archive."
            return
        }
        if ($Mode -eq 'Retry') {
            $failed = Get-SelectedQueueItem $projects $Repository $RunId $Attempt @options
            if ($failed.Kind -cnotin 'Retry','SetupFailure') { throw 'This signing job is no longer waiting for a retry. Refresh Waiting.' }
            if ($failed.Kind -ceq 'SetupFailure') { Restart-SigningQueueItem $failed -SetupFailure } else { Restart-SigningQueueItem $failed }
            Send-Trace "GitHub accepted the retry for $Repository run $RunId. Refresh Waiting to approve the new attempt."
            return
        }
        $history = @{}
        $hasProgress = $workerParameters.ContainsKey('ProgressSink')
        foreach ($item in (Get-SigningWaiting -Projects $projects @options)) {
            $files = @($item.Project.batches[$item.Batch])
            if ($item.Batch -ceq 'app' -and 'setup' -cin $item.Project.batches.Keys) { $files += $item.Project.batches.setup }
            $since = if ($item.WaitingSince) { $item.WaitingSince.ToUniversalTime().ToString('o') }
            Send-Record @{ type = 'item'; repository = $item.Repository; runId = $item.RunId; attempt = $item.Attempt
                sha = $item.Sha
                kind = $item.Kind; canDismiss = ($canDismiss -and $item.Kind -cin 'SetupFailure','Retry')
                title = Get-SigningRowLabel $item; waitingSince = $since; submittedAt = $item.CreatedAt.ToUniversalTime().ToString('o')
                batches = $item.Project.batches; batch = $item.Batch; isTag = $item.Ref -cne 'main'; hasProgress = $hasProgress
                url = $item.Url; changesUrl = Get-ReviewLink $item; files = @($files); failedStep = $item.FailedStep }
        }
        return
    }
    $arguments = @{ WorkerName = $WorkerName; EventSink = { param($message,$at) Send-Trace $message $at } }
    if ($workerParameters.ContainsKey('ClientVersion')) { $arguments.ClientVersion = $AppVersion }
    if ($Mode -ceq 'Sign' -and $workerParameters.ContainsKey('ProgressSink')) {
        $arguments.ProgressSink = { param($record) Send-Record $record }
    }
    if ($Mode -eq 'Setup') {
        $arguments.Mode = 'Register'
        Send-Trace 'Checking the SDK, minidriver, certificate and private runner registration.'
    } else {
        if ($Repository -cnotmatch $repoPattern -or $RunId -lt 1 -or $Attempt -lt 1) { throw 'Choose a release from Waiting and refresh if its attempt has changed.' }
        if ($workerParameters.ContainsKey('RequirePending')) {
            $arguments.RequirePending = $true
        } else {
            # Older worker versions can retry a completed selection. Verify the displayed attempt again before handing off.
            foreach ($file in 'SigningProjects.ps1','SigningQueue.ps1') { . (Join-Path $checkout $file) }
            $item = Get-SelectedQueueItem @(Get-SigningProjects) $Repository $RunId $Attempt
            if ($item.Kind -cne 'Pending') { throw 'This signing request is no longer awaiting approval. Refresh Waiting.' }
        }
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
    } else { Send-Trace $_.Exception.Message -Terminal }
    exit 1
}
