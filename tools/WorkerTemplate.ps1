#Requires -Version 7.6
. "$PSScriptRoot/WorkerSettings.ps1"
# These are the only private paths eligible for a stock worker update. Workstation settings and
# project policy belong to the team. The caller verifies the checkout and canonical private repository.
function Get-WorkerTemplateFiles {
    '.github/workflows/sign.yml', 'AuthenticodeRequest.ps1', 'Invoke-SigningBatch.ps1', 'LiveSourceRun.ps1',
    'Receive-SigningInput.ps1', 'Sign-Files.ps1', 'SigningAdmission.ps1', 'SigningConfirmation.ps1', 'SigningDigests.ps1',
    'SigningHost.ps1', 'SigningProgress.ps1', 'SigningProjects.ps1', 'SigningQueue.ps1',
    'SigningRounds.ps1', 'SigningTools.ps1', 'SigningWorker.ps1', 'Source-Request.ps1', 'SourceTokenExpiry.ps1', 'Test-SigningCard.ps1', 'WaitingConsole.ps1'
}

function Read-WorkerTemplateText([string]$Path) {
    $utf8 = [Text.UTF8Encoding]::new($false, $true)
    $utf8.GetString([IO.File]::ReadAllBytes((Join-Path "$PSScriptRoot/../template/signer" $Path))).Replace("`r`n", "`n")
}

# Match git's blob identity, normalizing CRLF to LF and preserving all other bytes, including a UTF-8 BOM.
function Get-TemplateBlobId([string]$Text) {
    $bytes = [Text.Encoding]::UTF8.GetBytes($Text)
    $header = [Text.Encoding]::ASCII.GetBytes("blob $($bytes.Length)`0")
    $hash = [Security.Cryptography.IncrementalHash]::CreateHash('SHA1')
    try {
        $hash.AppendData($header)
        $hash.AppendData($bytes)
        [Convert]::ToHexStringLower($hash.GetHashAndReset())
    } finally { $hash.Dispose() }
}

function Read-WorkerBlobText([string]$Checkout, [string]$Blob, [int]$Size) {
    # Raw git output avoids PowerShell's newline conversion. Unknown bytes need never leave this process.
    $info = [Diagnostics.ProcessStartInfo]::new('git')
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    foreach ($arg in '--no-replace-objects','-C',$Checkout,'cat-file','blob',$Blob) { $info.ArgumentList.Add($arg) }
    $p = [Diagnostics.Process]::Start($info)
    try {
        $errorText = $p.StandardError.ReadToEndAsync()
        $bytes = [byte[]]::new($Size)
        $p.StandardOutput.BaseStream.ReadExactly($bytes, 0, $Size)
        $p.WaitForExit()
        $null = $errorText.GetAwaiter().GetResult()
        if ($p.ExitCode) { throw 'Could not read a tracked coordinator blob.' }
        $utf8 = [Text.UTF8Encoding]::new($false, $true)
        try { $text = $utf8.GetString($bytes) } catch [Text.DecoderFallbackException] { return }
        return $text
    } finally { $p.Dispose() }
}

function Get-NormalizedWorkerBlob([string]$Checkout, [string]$Blob, [int]$Size) {
    $text = Read-WorkerBlobText $Checkout $Blob $Size
    if ($null -ne $text) { Get-TemplateBlobId $text.Replace("`r`n", "`n") }
}

# The checkout can contain intentionally deleted worker files. A shallow clone cannot establish their history.
function Test-NewWorkerPath([string]$Checkout, [string]$Head, [string]$Path) {
    if (Test-Path -LiteralPath (Join-Path $Checkout $Path)) { return $false }
    $shallow = & git -C $Checkout rev-parse --is-shallow-repository 2>$null
    if ($LASTEXITCODE) { throw 'Cannot verify the coordinator history.' }
    if ($shallow -cne 'false') { return $false }
    $previous = & git --no-replace-objects -C $Checkout log -1 --format=%H $Head -- $Path 2>$null
    if ($LASTEXITCODE) { throw 'Cannot verify the history of an absent worker file.' }
    return !$previous
}

function Get-WorkerTemplateStatus {
    param([Parameter(Mandatory)][string]$Checkout, [Parameter(Mandatory)][string]$Repository,
        [Parameter(Mandatory)][ValidatePattern('\A[a-f0-9]{40}\z')][string]$Head, [string]$AppVersion)
    $paths = @(Get-WorkerTemplateFiles)
    $markerName = 'signbouncer-worker.json'
    $bundledMarker = Read-WorkerTemplateText $markerName | ConvertFrom-Json -AsHashtable
    if (!$AppVersion) { $AppVersion = $bundledMarker.templateVersion }
    $bundledCheck = Get-WorkerCompatibility -Marker $bundledMarker -AppVersion $AppVersion
    if (!$bundledCheck.Compatible) { throw $bundledCheck.Reason }
    $marker = Get-WorkerMarkerAtCommit -Checkout $Checkout -Commit $Head
    $compatibility = Get-WorkerCompatibility -Marker $marker -AppVersion $AppVersion
    if (!$compatibility.Compatible) { throw "Review the coordinator compatibility declaration before proposing updates. $($compatibility.Reason)" }
    if ($marker -and [version]$marker.templateVersion -gt [version]$bundledMarker.templateVersion) {
        throw "Private main declares a newer worker template (v$($marker.templateVersion)) than this bundle (v$($bundledMarker.templateVersion)). Keep the newer worker files."
    }
    $history = Get-Content "$PSScriptRoot/worker-template-history.json" -Raw | ConvertFrom-Json -AsHashtable
    $index = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::OrdinalIgnoreCase)
    # Include ancestor directories so a case collision, submodule or symlink cannot be replaced by a tree.
    $lines = @(& git --no-replace-objects -C $Checkout ls-tree -r -t -l $Head 2>$null)
    if ($LASTEXITCODE) { throw 'Could not read the reviewed coordinator commit.' }
    foreach ($line in $lines) {
        if ($line -cnotmatch '\A(\d+) (blob|tree|commit) ([a-f0-9]{40}) +(-|\d+)\t(.+)\z') { continue }
        $path = $Matches[5]
        if ($path -in $paths -or $path -in $markerName,'.github','.github/workflows') {
            $entry = @{path=$path; mode=$Matches[1]; blob=$Matches[3]; size=$Matches[4]}
            if ($index.ContainsKey($path)) { $entry.mode = 'ambiguous' }
            $index[$path] = $entry
        }
    }
    $groups = [ordered]@{current=@(); outdated=@(); missing=@(); customized=@()}
    $absent = @()
    $oldIds = @{}
    $stockIds = @{}
    foreach ($path in $paths) {
        $parents = if ($path.StartsWith('.github/')) { @('.github','.github/workflows') } else { @() }
        if ($parents | Where-Object { $index[$_] -and ($index[$_].path -cne $_ -or $index[$_].mode -cne '040000') }) {
            $groups.customized += $path
            continue
        }
        $entry = $index[$path]
        if (!$entry) { $absent += $path; continue }
        if ($entry.path -cne $path -or $entry.mode -cne '100644' -or [long]$entry.size -gt 1MB) {
            $groups.customized += $path
            continue
        }
        $current = Get-TemplateBlobId (Read-WorkerTemplateText $path)
        $older = @($history.Values | ForEach-Object { $_[$path] } | Where-Object { $_ })
        $id = $entry.blob
        if ($id -cne $current -and $id -cnotin $older) {
            $id = Get-NormalizedWorkerBlob $Checkout $entry.blob $entry.size
        }
        if ($id -ceq $current) { $groups.current += $path }
        elseif ($id -and $id -cin $older) { $groups.outdated += $path; $oldIds[$path] = $id }
        else { $groups.customized += $path }
        if ($id) { $stockIds[$path] = $id }
    }
    foreach ($path in $absent) {
        # A genuinely new module can be introduced for a stock predecessor. Missing long-standing files,
        # a tracked deletion, or incomplete ancestry might be an intentional customization.
        $predecessor = $history.Values | Where-Object {
            $version = $_
            !$version.Contains($path) -and (($oldIds.Keys | Where-Object { $oldIds[$_] -ceq $version[$_] }) -or
                !($version.Keys | Where-Object { $_ -cin $paths -and $stockIds[$_] -cne $version[$_] }))
        } | Select-Object -First 1
        if ($predecessor -and (Test-NewWorkerPath $Checkout $Head $path)) {
            $groups.missing += $path
        } else { $groups.customized += $path }
    }
    $markerEntry = $index[$markerName]
    if ($markerEntry -and ($markerEntry.path -cne $markerName -or $markerEntry.mode -cne '100644')) {
        throw 'The coordinator compatibility declaration must be a single ordinary file named signbouncer-worker.json.'
    }
    if ($marker) {
        # Earlier releases shipped no marker. Only a known historical stock marker may ever be updated.
        # Unrecognized fields and team-defined compatibility floors remain owned by that coordinator.
        $same = $marker.Count -eq $bundledMarker.Count
        foreach ($key in $bundledMarker.Keys) { $same = $same -and $marker[$key] -ceq $bundledMarker[$key] }
        if ($same) { $groups.current += $markerName }
        else {
            $known = @($history.Values | ForEach-Object { $_[$markerName] } | Where-Object { $_ })
            $previous = if ($markerEntry -and $known.Count -and [long]$markerEntry.size -le 1MB) {
                Get-NormalizedWorkerBlob $Checkout $markerEntry.blob $markerEntry.size
            }
            if (!$groups.customized.Count -and $previous -and $previous -cin $known -and
                [Management.Automation.SemanticVersion]$bundledMarker.minimumAppVersion -ge [Management.Automation.SemanticVersion]$marker.minimumAppVersion) {
                $groups.outdated += $markerName
            } else { $groups.customized += $markerName }
        }
    } else {
        $mayAdopt = !$groups.customized.Count -and (Test-NewWorkerPath $Checkout $Head $markerName)
        if ($mayAdopt) { $groups.missing += $markerName }
        else { $groups.customized += $markerName }
    }
    # These stock releases share feature contracts. An unrecognized implementation can remain in the
    # coordinator, but a staged stock consumer must have its reviewed prerequisites in the resulting tree.
    # Both ends of the round's source check and the private policy checks must roll out together.
    $liveChecks = @('.github/workflows/sign.yml','Source-Request.ps1','Invoke-SigningBatch.ps1','SigningConfirmation.ps1','SigningAdmission.ps1','Sign-Files.ps1','LiveSourceRun.ps1','SigningRounds.ps1')
    $requirements = [ordered]@{
        'SigningQueue.ps1' = @('SigningHost.ps1')
        'WaitingConsole.ps1' = @('SigningProgress.ps1','SigningQueue.ps1')
        'SigningWorker.ps1' = @($markerName,'SigningHost.ps1','SigningTools.ps1','SigningProjects.ps1','SigningQueue.ps1','WaitingConsole.ps1','SigningRounds.ps1','LiveSourceRun.ps1')
    }
    foreach ($path in $liveChecks) { $requirements[$path] = $liveChecks + 'SigningProjects.ps1' + 'SigningProgress.ps1' + 'SigningTools.ps1' + 'Test-SigningCard.ps1' }
    $requirements['SigningRounds.ps1'] += 'SigningQueue.ps1','WaitingConsole.ps1'
    # A dependency can itself depend on customized code. Resolve the whole set before advancing the version marker.
    do {
        $before = $groups.customized.Count
        foreach ($path in $requirements.Keys) {
            if ($path -cin ($groups.outdated + $groups.missing) -and ($requirements[$path] | Where-Object { $_ -cin $groups.customized })) {
                $groups.outdated = @($groups.outdated | Where-Object { $_ -cne $path })
                $groups.missing = @($groups.missing | Where-Object { $_ -cne $path })
                $groups.customized += $path
            }
        }
    } while ($groups.customized.Count -ne $before)
    return $groups
}

function Write-TemplateGitHub([string]$Path, [hashtable]$Body) {
    $json = Invoke-GitHub @('api','--method','POST',$Path,'--input','-') (ConvertTo-Json -InputObject $Body -Depth 6 -Compress)
    $json | ConvertFrom-Json
}

# Stock workers have local approval, GitHub dispatch and hardware signing contracts. Preserve customized
# implementations. Changes within the same contract need a review of those callers before installation.
function Get-WorkerReviewDependencies([string[]]$Files, [string[]]$Customized) {
    $contracts = @(
        ,@('SigningWorker.ps1','WaitingConsole.ps1','SigningQueue.ps1','SigningHost.ps1','SigningTools.ps1','SigningProgress.ps1','SigningProjects.ps1')
        ,@('WaitingConsole.ps1','SigningWorker.ps1','.github/workflows/sign.yml','Source-Request.ps1')
        ,@('SigningRounds.ps1','SigningAdmission.ps1','LiveSourceRun.ps1','WaitingConsole.ps1','SigningWorker.ps1','SigningQueue.ps1','Source-Request.ps1','.github/workflows/sign.yml')
        ,@('Test-SigningCard.ps1','SigningProgress.ps1','SigningConfirmation.ps1','Sign-Files.ps1')
        ,@('.github/workflows/sign.yml','Receive-SigningInput.ps1','Source-Request.ps1','LiveSourceRun.ps1','AuthenticodeRequest.ps1','SourceTokenExpiry.ps1','SigningProjects.ps1','SigningTools.ps1')
        ,@('.github/workflows/sign.yml','Invoke-SigningBatch.ps1','Sign-Files.ps1','SigningConfirmation.ps1','SigningDigests.ps1','SigningHost.ps1','Source-Request.ps1','SigningTools.ps1','SigningProgress.ps1')
    )
    foreach ($contract in $contracts) {
        if ($contract | Where-Object { $_ -cin $Files }) {
            $contract | Where-Object { $_ -cin $Customized }
        }
    }
}

function Get-WorkerUpdatePullRequests([string]$Repository, [hashtable]$Blobs) {
    # Oldest first so an existing coordinated change takes precedence over a later duplicate. Never merge a PR here.
    $api = "repos/$Repository/pulls"
    for ($page = 1; ; $page++) {
        $pulls = @(Get-Resource "${api}?state=open&base=main&sort=created&direction=asc&per_page=100&page=$page" | Where-Object { $_ })
        foreach ($pull in $pulls) {
            if ($pull.state -cne 'open' -or $pull.base.repo.full_name -cne $Repository -or $pull.base.ref -cne 'main' -or
                [string]$pull.number -cnotmatch '\A[1-9][0-9]*\z') { throw 'Could not verify an open coordinator pull request.' }
            $number = $pull.number
            $overlap = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
            $different = $false
            for ($filePage = 1; ; $filePage++) {
                $changes = @(Get-Resource "$api/$number/files?per_page=100&page=$filePage" | Where-Object { $_ })
                foreach ($change in $changes) {
                    if (!$change.filename) { throw "Could not identify a changed file in pull request #$number." }
                    foreach ($path in $change.filename,$change.previous_filename) {
                        if ($path -and $Blobs.Contains($path)) {
                            [void]$overlap.Add($path)
                            if ($change.status -cnotin 'added','modified' -or $change.filename -cnotin $Blobs.Keys -or $change.sha -cne $Blobs[$path]) {
                                $different = $true
                            }
                        }
                    }
                }
                if ($changes.Count -lt 100) { break }
                # GitHub caps the files endpoint at 3000 changes. An incomplete overlap check cannot establish independence.
                if ($filePage -ge 30) { throw "Pull request #$number has at least 3000 files. Review it before updating worker scripts." }
            }
            if ($overlap.Count) { @{number=$number; url="https://github.com/$Repository/pull/$number"; files=@($overlap | Sort-Object); different=$different} }
        }
        if ($pulls.Count -lt 100) { return }
    }
}

function Test-WorkerBranchNeedsReview([string]$Repository, [string]$Head) {
    $api = "repos/$Repository"
    $branch = Get-Resource "$api/branches/main"
    if ($branch.name -cne 'main' -or $branch.commit.sha -cne $Head -or $branch.protected -isnot [bool]) {
        throw 'The coordinator branch changed or could not be verified. Refresh the update.'
    }
    if (!$branch.protected) { return $false }
    # A generic "protected" flag also covers deletion and force-push rules, which allow a normal commit.
    # Read only affirmative requirements. When the account cannot inspect them, the ordinary GitHub write enforces them.
    try {
        $rules = @(Get-Resource "$api/rules/branches/main")
        if ($rules | Where-Object { $_.type -cin 'pull_request','required_status_checks','workflows','merge_queue' }) { return $true }
    } catch { }
    try {
        $classic = Get-Resource "$api/branches/main/protection" -AllowMissing
        return $null -ne $classic.required_pull_request_reviews -or $classic.required_status_checks.contexts.Count -gt 0 -or
            $classic.required_status_checks.checks.Count -gt 0
    } catch { return $false }
}

function Get-WorkerUpdateContents([string]$Checkout, [string]$Head, $Status) {
    $content = @{}
    foreach ($path in ($Status.outdated + $Status.missing)) { $content[$path] = Read-WorkerTemplateText $path }
    $settings = Get-WorkerSettingsChanges -Checkout $Checkout -Head $Head
    foreach ($path in $settings.Keys) {
        if ($path -cnotin 'signing-host.json','signing-policy.json','signing-projects.json' -or $settings[$path] -isnot [string]) {
            throw 'The bundled settings update returned an unexpected file.'
        }
        $content[$path] = $settings[$path]
    }
    return $content
}

function Get-WorkerUpdateReview($Form, [string]$Checkout, [bool]$CanWrite, [ref]$Contents) {
    $tip = $Form.coordinatorHead
    $status = Get-WorkerTemplateStatus -Checkout $Checkout -Repository $Form.coordinator -Head $tip -AppVersion $Form.appVersion
    $content = Get-WorkerUpdateContents $Checkout $tip $status
    if ($Contents) { $Contents.Value = $content }
    $files = @($content.Keys | Sort-Object)
    $blobs = @{}
    foreach ($path in $files) { $blobs[$path] = Get-TemplateBlobId $content[$path] }
    $privateFiles = @($status.customized | Sort-Object)
    $bundle = Get-BundledWorkerVersion
    $review = [ordered]@{coordinator=$Form.coordinator; checkoutHead=$Form.checkoutHead; coordinatorHead=$tip; appVersion=$Form.appVersion; bundle=$bundle;
        files=@(foreach ($path in $files) { "$path $($blobs[$path])" }); customized=$privateFiles}
    $digest = [Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes(($review | ConvertTo-Json -Depth 3 -Compress)))
    $kind = if ($files.Count) { 'available' } elseif ($privateFiles.Count) { 'customized' } else { 'current' }
    $result = @{templateStatus=$kind; files=$files; customized=$privateFiles; bundleVersion=$bundle; canWrite=$CanWrite;
        reviewId=[Convert]::ToHexStringLower($digest); reviewRequired=$false}
    if (!$files.Count) {
        $result.message = if ($privateFiles.Count) { 'No standard files need updating. Team-maintained files are kept.' }
            else { 'The coordinator has the worker files shipped with this app.' }
        return $result
    }
    # These two exact transitions preserve the previous helper interfaces, including the signing progress
    # shared-memory format. This exception cannot apply to another bundled revision or private implementation.
    $diagnostics = @{
        'SigningTools.ps1'=@('24ee4bb53ef4f50cfd4bb2b05fc12d094af87d18','237ef68df5615631e7fc81d8a1cda42a7dd38edf')
        'SigningProgress.ps1'=@('bbb3026d1fa2e69ad1c5c6419fd3085420415f30','3f1b4761b024d744f087199410935fdca142d500')
    }
    $dependent = @(foreach ($path in $files) {
        $pair = $diagnostics[$path]
        if ($pair -and $blobs[$path] -ceq $pair[1] -and $path -cin $status.outdated) {
            $entry = Invoke-SetupGit $Checkout @('ls-tree','-l',$tip,'--',$path)
            if ($entry -cmatch '\A100644 blob ([a-f0-9]{40})\s+(\d+)\t' -and
                ($Matches[1] -ceq $pair[0] -or (Get-NormalizedWorkerBlob $Checkout $Matches[1] $Matches[2]) -ceq $pair[0])) { continue }
        }
        $path
    })
    $shared = @(Get-WorkerReviewDependencies $dependent $privateFiles | Sort-Object -Unique)
    $reviews = @(Get-WorkerUpdatePullRequests $Form.coordinator $blobs)
    $divergent = @($reviews | Where-Object { $_.different })
    if ($reviews.Count) {
        $links = @($divergent) + @($reviews | Where-Object { !$_.different })
        $result.pullRequest = $links[0].url
        $result.pullRequests = @($links | ForEach-Object { $_.url })
    }
    if ($divergent.Count) {
        $result.reviewRequired = $true
        $list = @($divergent | ForEach-Object { "#$($_.number) ($($_.files -join ', '))" })
        $result.message = "The worker needs a review because these pull requests change the same files differently. $($list -join ' · ')."
    } elseif ($shared.Count) {
        $result.reviewRequired = $true
        $result.message = "These changes affect signing steps that use team-maintained code ($($shared -join ', ')). Review the changes together before installing."
    } else {
        $result.reviewRequired = Test-WorkerBranchNeedsReview $Form.coordinator $tip
        $result.message = if ($result.reviewRequired) { 'The coordinator requires a pull request or checks on main. Submit the listed changes for review.' }
            elseif (!$CanWrite) { 'This PC downloads the files after a coordinator maintainer installs them.' }
            else { 'SignBouncer can install these files automatically on the coordinator and this PC.' }
    }
    # These operator-facing notes describe the exact bundled diagnostic revisions.
    $matching = @($reviews | Where-Object { !$_.different } | ForEach-Object { "#$($_.number) ($($_.files -join ', '))" })
    if ($matching.Count) { $result.message += " These pull requests already contain the same file contents. $($matching -join ' · '). The update installs only the listed files." }
    if ($blobs['SigningTools.ps1'] -ceq $diagnostics['SigningTools.ps1'][1]) {
        $result.message += ' SigningTools adds a check for the YubiKey driver used over Remote Desktop.'
    }
    if ($blobs['SigningProgress.ps1'] -ceq $diagnostics['SigningProgress.ps1'][1]) {
        $result.message += ' SigningProgress can distinguish an incorrect PIN from a blocked key when SignTool fails.'
    }
    if ($shared.Count -and $reviews.Count) { $result.message += " Team-maintained signing steps may need changes to use the updated files ($($shared -join ', '))." }
    if ($files -like '*.json' | Where-Object { $_ -cne 'signbouncer-worker.json' }) {
        $result.message += ' New settings use the installed defaults. Existing private values are preserved.'
    }
    return $result
}

# GitHub checks expectedHeadOid atomically. Only additions/replacements from the installed bundle are submitted.
function Install-WorkerTemplateFiles($Form, [hashtable]$Content) {
    if (!$Content.Count) { throw 'No worker files need installing.' }
    $additions = @(foreach ($path in ($Content.Keys | Sort-Object)) {
        @{path=$path; contents=[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Content[$path]))}
    })
    $inputData = @{branch=@{repositoryNameWithOwner=$Form.coordinator; branchName='main'}; expectedHeadOid=$Form.coordinatorHead;
        message=@{headline="Update stock SignBouncer worker files from v$($Form.appVersion)"}; fileChanges=@{additions=$additions}}
    $query = 'mutation ($input: CreateCommitOnBranchInput!) { createCommitOnBranch(input: $input) { commit { oid parents(first: 2) { nodes { oid } } } } }'
    $json = @{query=$query; variables=@{input=$inputData}} | ConvertTo-Json -Depth 10 -Compress
    $reply = Invoke-GitHub @('api','graphql','--input','-') $json | ConvertFrom-Json
    $commit = $reply.data.createCommitOnBranch.commit
    if ($reply.errors -or $commit.oid -cnotmatch '\A[a-f0-9]{40}\z' -or $commit.parents.nodes.Count -ne 1 -or
        $commit.parents.nodes[0].oid -cne $Form.coordinatorHead) {
        throw 'GitHub did not confirm the reviewed worker commit. Refresh to check the coordinator before retrying.'
    }
    return $commit.oid
}

function New-WorkerTemplateProposal {
    param([Parameter(Mandatory)][string]$Checkout,
        [Parameter(Mandatory)][ValidatePattern('\A[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9][A-Za-z0-9_.-]*\z')][string]$Repository,
        [Parameter(Mandatory)][ValidatePattern('\A[a-f0-9]{40}\z')][string]$Head, [string]$AppVersion,
        [ValidatePattern('\A[a-f0-9]{40}\z')][string]$LocalHead = $Head)
    $api = "repos/$Repository"
    $repo = Get-Resource $api
    if (!$repo.private -or !$repo.permissions.push -or $repo.full_name -cne $Repository -or $repo.default_branch -cne 'main') {
        throw 'Proposing a worker update requires write access to the configured private coordinator on main.'
    }
    $tip = Get-Resource "$api/git/ref/heads/main"
    $local = & git -C $Checkout rev-parse --verify HEAD 2>$null
    if ($LASTEXITCODE -or $local -cne $LocalHead -or $tip.ref -cne 'refs/heads/main' -or $tip.object.type -cne 'commit' -or $tip.object.sha -cne $Head) {
        throw 'The local or private main revision changed. Refresh the worker update check before proposing.'
    }
    $status = Get-WorkerTemplateStatus -Checkout $Checkout -Repository $Repository -Head $Head -AppVersion $AppVersion
    $content = Get-WorkerUpdateContents $Checkout $Head $status
    $paths = @($content.Keys | Sort-Object)
    if (!$paths.Count) { throw 'There are no stock worker file updates to propose. Customized files are preserved.' }
    $blobs = @{}
    foreach ($path in $paths) { $blobs[$path] = Get-TemplateBlobId $content[$path] }
    $existing = @(Get-WorkerUpdatePullRequests $Repository $blobs)
    if ($existing.Count) { return $existing[0].url }
    $entries = @(
        foreach ($path in $paths) {
            @{path=$path;mode='100644';type='blob';content=$content[$path]}
        }
    )
    $baseTree = & git --no-replace-objects -C $Checkout rev-parse --verify "${Head}^{tree}" 2>$null
    if ($LASTEXITCODE -or $baseTree -cnotmatch '\A[a-f0-9]{40}\z') { throw 'Cannot verify the coordinator tree.' }
    $baseCommit = Get-Resource "$api/git/commits/$Head"
    if ($baseCommit.sha -cne $Head -or $baseCommit.tree.sha -cne $baseTree) { throw 'The local checkout and private main disagree on the reviewed tree.' }
    $tree = Write-TemplateGitHub "$api/git/trees" @{base_tree=$baseTree;tree=$entries}
    if ($tree.sha -cnotmatch '\A[a-f0-9]{40}\z') { throw 'GitHub did not confirm the proposed worker files.' }
    # The branch identifies the exact base and proposed tree. An interrupted run can reuse only the same reviewed change.
    $branch = "signbouncer/update-$($Head.Substring(0,12))-$($tree.sha.Substring(0,12))"
    $refPath = "$api/git/ref/heads/$branch"
    $ref = Get-Resource $refPath -AllowMissing
    if (!$ref) {
        $commit = Write-TemplateGitHub "$api/git/commits" @{message='Update stock SignBouncer worker files';tree=$tree.sha;parents=@($Head)}
        if ($commit.sha -cnotmatch '\A[a-f0-9]{40}\z') { throw 'GitHub did not confirm the proposal commit.' }
        try { $null = Write-TemplateGitHub "$api/git/refs" @{ref="refs/heads/$branch";sha=$commit.sha} }
        catch { if (!(Get-Resource $refPath -AllowMissing)) { throw } }
        $ref = Get-Resource $refPath
    }
    if ($ref.ref -cne "refs/heads/$branch" -or $ref.object.type -cne 'commit' -or $ref.object.sha -cnotmatch '\A[a-f0-9]{40}\z') {
        throw 'The proposal branch changed. Review its history in the private coordinator.'
    }
    $branchCommit = Get-Resource "$api/git/commits/$($ref.object.sha)"
    if ($branchCommit.tree.sha -cne $tree.sha -or $branchCommit.parents.Count -ne 1 -or $branchCommit.parents[0].sha -cne $Head) {
        throw 'The existing proposal branch was edited. Review it in the private coordinator.'
    }
    $owner = $Repository.Split('/')[0]
    $query = "$api/pulls?state=all&base=main&head=" + [Uri]::EscapeDataString("${owner}:$branch")
    $pull = @(Get-Resource $query | Where-Object { $_ }) | Select-Object -First 1
    if (!$pull) {
        $tip = Get-Resource "$api/git/ref/heads/main"
        if ($tip.object.sha -cne $Head) { throw 'Private main changed while preparing the proposal. Refresh and review the new revision.' }
        $body = "Updates these stock worker files from the bundled SignBouncer template:`n`n" + (($paths | ForEach-Object { "- $_" }) -join "`n")
        if ($status.customized.Count) { $body += "`n`nTeam-maintained files excluded from this proposal:`n`n" + (($status.customized | ForEach-Object { "- $_" }) -join "`n") }
        if ('signbouncer-worker.json' -cin $status.customized) { $body += "`n`nAfter reviewing your customized worker, set its compatibility declaration to the minimum SignBouncer release that supports it." }
        try { $pull = Write-TemplateGitHub "$api/pulls" @{title='Update SignBouncer worker files';head=$branch;base='main';body=$body;draft=$true} }
        catch {
            $pull = @(Get-Resource $query | Where-Object { $_ }) | Select-Object -First 1
            if (!$pull) { throw }
        }
    }
    if ($pull.number -notmatch '\A[1-9][0-9]*\z' -or $pull.base.repo.full_name -cne $Repository -or $pull.base.ref -cne 'main' -or
        $pull.head.repo.full_name -cne $Repository -or $pull.head.ref -cne $branch -or $pull.head.sha -cne $ref.object.sha) {
        throw 'GitHub did not confirm the expected private pull request.'
    }
    $url = "https://github.com/$Repository/pull/$($pull.number)"
    if ($pull.state -ne 'open') { throw "The proposal already closed. Review it at $url." }
    return $url
}
