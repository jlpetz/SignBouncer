#Requires -Version 7.6
# All arguments from the desktop arrive over stdin. Only the checked GitHub CLI receives secret material.
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/SetupGitHub.ps1"
. "$PSScriptRoot/WorkerCompatibility.ps1"
. "$PSScriptRoot/../template/signer/SigningProjects.ps1"
. "$PSScriptRoot/../template/signer/SigningHost.ps1"

function Get-SetupRepository([string]$Name, [switch]$Private, [switch]$AllowMissing) {
    if ($Name -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9][A-Za-z0-9_.-]*\z') { throw 'Enter an exact GitHub owner/repository name.' }
    $repo = Get-Resource "repos/$Name" -AllowMissing:$AllowMissing
    if (!$repo) {
        if ($AllowMissing) { return }
        throw "GitHub could not find $Name with the current login."
    }
    if ($repo.full_name -cne $Name -or $repo.private -ne $Private.IsPresent) {
        $visibility = if ($Private) { 'private' } else { 'public' }
        throw "Use the canonical owner/name of a $visibility repository. Check $Name."
    }
    return $repo
}

function Invoke-SetupGit([string]$Directory, [string[]]$Arguments) {
    $out = & git --no-replace-objects -c core.hooksPath=/dev/null -c core.fsmonitor=false -C $Directory @Arguments 2>$null
    if ($LASTEXITCODE) { throw "Git $($Arguments[0]) failed in $Directory. Check your git identity, github.com credentials, branch protection and any pending changes." }
    $out -join [Environment]::NewLine
}

function Get-CheckoutTarget([string]$Directory, [string]$Coordinator) {
    if (!$Directory -or ![IO.Path]::IsPathFullyQualified($Directory)) { throw 'Enter an absolute local folder for the private checkout.' }
    $target = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($Directory))
    $parent = [IO.Directory]::GetParent($target)
    if (!$parent -or !$parent.Exists -or [IO.File]::Exists($target)) { throw 'Choose a checkout under an existing local folder.' }
    Assert-OrdinaryPath $target
    if (Test-Path -LiteralPath $target) {
        $gitFolder = Join-Path $target '.git'
        if (Test-Path -LiteralPath $gitFolder) {
            Assert-OrdinaryPath $gitFolder
            $gitRoot = Invoke-SetupGit $target @('rev-parse','--show-toplevel')
            $origin = Invoke-SetupGit $target @('remote','get-url','origin')
            $pushUrl = Invoke-SetupGit $target @('remote','get-url','--push','--all','origin')
            $pattern = '\A(?:https://github\.com/|git@github\.com:|ssh://git@github\.com/)' + [regex]::Escape($Coordinator) + '(?:\.git)?/?\z'
            if ([IO.Path]::GetFullPath($gitRoot) -ine $target -or $origin -inotmatch $pattern -or $pushUrl -inotmatch $pattern) {
                throw 'The chosen checkout and its fetch and push remotes must identify exactly this private GitHub repository.'
            }
        } elseif (Get-ChildItem -Force -LiteralPath $target) { throw 'Choose an empty folder or the existing private coordinator checkout.' }
    }
    return $target
}

function Assert-OrdinaryPath([string]$Path) {
    for ($entry = [IO.FileInfo]::new($Path); $null -ne $entry; $entry = [IO.Directory]::GetParent($entry.FullName)) {
        if ($entry.Attributes -ne -1 -and $entry.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw 'Choose an ordinary local checkout without junctions or symbolic links.'
        }
    }
}

function Get-SetupProjectFiles($Form) {
    $project = [ordered]@{ repository = $Form.project; displayName = $Form.project.Split('/')[1]; workflow = 'release.yml'; environment = 'signing'
        sourceTokenSecret = $Form.sourceTokenSecret; batches = [ordered]@{app = $Form.appFiles} }
    if ($Form.installerFile) { $project.batches.setup = @($Form.installerFile) }
    return $project
}

function Assert-SetupProject($Form) {
    $project = Get-SetupProjectFiles $Form
    $null = ConvertFrom-SigningProjectPolicy (ConvertTo-Json -InputObject @($project) -Depth 6)
}

function Edit-SetupPolicy($Policy, [string]$RemoveRepository, $Append) {
    # Keep each independent project's JSON intact, including fields used by customized coordinators.
    $options = [Text.Json.JsonDocumentOptions]@{AllowTrailingCommas=$true; CommentHandling='Skip'; MaxDepth=1024}
    $document = [Text.Json.JsonDocument]::Parse([string]$Policy.json, $options)
    try {
        $entries = @(foreach ($item in $document.RootElement.EnumerateArray()) {
            if ($item.GetProperty('repository').GetString() -cne $RemoveRepository) { $item.GetRawText() }
        })
    } finally { $document.Dispose() }
    if ($Append) { $entries += (ConvertTo-Json -InputObject $Append -Depth 6) }
    if ($entries.Count) { return "[`n  " + ($entries -join ",`n  ") + "`n]`n" }
    return "[]`n"
}

function Get-RemoteSetupPolicy([string]$Coordinator) {
    $resource = "repos/$Coordinator/contents/signing-projects.json"
    $file = Get-Resource "${resource}?ref=refs%2Fheads%2Fmain"
    if ($file.type -cne 'file' -or $file.path -cne 'signing-projects.json' -or $file.encoding -cne 'base64' -or $file.sha -cnotmatch '\A[0-9a-f]{40}\z' -or
        $file.size -lt 2 -or $file.size -gt 1MB) {
        throw 'Expected an ordinary tracked signing-projects.json policy on the private main branch.'
    }
    $bytes = [Convert]::FromBase64String($file.content)
    if ($bytes.Length -ne $file.size) { throw 'Incomplete signing-projects.json received from GitHub.' }
    $json = [Text.UTF8Encoding]::new($false,$true).GetString($bytes).TrimStart([char]0xfeff)
    return @{resource=$resource; sha=$file.sha; json=$json; projects=@(ConvertFrom-SigningProjectPolicy $json)}
}

function Publish-SetupProject($Form) {
    $policy = Get-RemoteSetupPolicy $Form.coordinator
    $new = Get-SetupProjectFiles $Form
    $current = $policy.projects | Where-Object repository -IEQ $Form.project
    if ($current) {
        if ($current.repository -cne $new.repository -or $current.workflow -cne $new.workflow -or $current.environment -cne $new.environment -or
            ($current.sourceTokenSecret ?? 'SIGNING_SOURCE_READ_TOKEN') -cne $new.sourceTokenSecret -or
            ($current.batches.app -join ',') -cne ($new.batches.app -join ',') -or ($current.batches.setup -join ',') -cne ($new.batches.setup -join ',')) {
            throw 'This project already has a different private policy. Review the existing entry before changing its approved files, workflow or reader.'
        }
        return
    }
    $json = Edit-SetupPolicy $policy -Append $new
    $null = ConvertFrom-SigningProjectPolicy $json
    $null = Set-RemoteSetupPolicy $policy $json "Allow $($Form.project) release signing"
}

function Set-RemoteSetupPolicy($Policy, [string]$Json, [string]$Message) {
    # GitHub rejects this main-branch commit if another maintainer changed the reviewed policy blob.
    $body = @{message=$Message; branch='main'; sha=$Policy.sha
        content=[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Json))} | ConvertTo-Json -Compress
    Invoke-GitHub @('api','--method','PUT',$Policy.resource,'--input','-') $body
}

function Get-ProjectsSnapshot($Repo, [string]$Sha, [array]$Projects) {
    $entries = @(foreach ($project in $Projects) {
        @{repository=$project.repository; displayName=$project.displayName; workflow=$project.workflow
            environment=$project.environment; batches=$project.batches}
    })
    @{coordinator=$Repo.full_name; policySha=$Sha; canRevoke=($Repo.permissions.push -eq $true); projects=$entries}
}

function Get-ProjectOutstandingRuns([string]$Repository, [string]$Workflow, $ProjectFilter, [array]$Projects) {
    $result = @{check='unavailable'; runs=@(); unidentified=0}
    try {
        $page = Get-Resource "repos/$Repository/actions/workflows/$Workflow/runs?per_page=100"
        if ($page.workflow_runs -isnot [array] -or $null -eq $page.total_count) { return $result }
        $runs = @(foreach ($run in $page.workflow_runs) {
            if ($run.status -ceq 'completed') { continue }
            if ($run.status -cnotmatch '\A[a-z_]+\z' -or [string]$run.id -cnotmatch '\A[1-9][0-9]*\z' -or
                [string]$run.run_number -cnotmatch '\A[1-9][0-9]*\z') { throw 'Incomplete GitHub run metadata.' }
            if ($ProjectFilter) {
                # Old coordinators can use a project display name where the stock workflow uses owner/repository.
                if ($run.display_title -notmatch '\A(.+) [1-9][0-9]*/[1-9][0-9]* (?:app|setup)\z') {
                    $result.unidentified++
                    continue
                }
                $prefix = $Matches[1]
                # A custom title can coincide with another project's display name or slug.
                $owners = @($Projects | Where-Object { $_.displayName -ceq $prefix -or $_.repository -ieq $prefix })
                if ($owners.Count -ne 1) { $result.unidentified++; continue }
                if ($owners[0].repository -cne $ProjectFilter.repository) { continue }
            }
            @{id=$run.id; number=$run.run_number; status=$run.status; url="https://github.com/$Repository/actions/runs/$($run.id)"}
        })
        $result.runs = $runs
        $result.check = if ($page.total_count -gt $page.workflow_runs.Count -or $result.unidentified) { 'recent' } else { 'complete' }
    } catch {
        # Source and coordinator can have different owners and different Actions read permissions.
        $result.check = 'unavailable'
    }
    return $result
}

function Sync-LocalPolicyCommit($Form, [string[]]$Parents, [string]$Commit, [string]$PolicyPath) {
    if (!$Form.checkout -or $Parents.Count -ne 1 -or $Parents[0] -cnotmatch '\A[0-9a-f]{40}\z' -or
        $Commit -cnotmatch '\A[0-9a-f]{40}\z' -or $PolicyPath -cnotin 'signing-projects.json','signing-policy.json') { return $false }
    try {
        $sync = @{action='update-worker'; coordinator=$Form.coordinator; checkout=$Form.checkout; appVersion=$Form.appVersion
            checkoutHead=$Parents[0]; coordinatorHead=$Commit; expectedPolicyPath=$PolicyPath}
        $null = Invoke-WorkerMaintenance $sync
        return $true
    } catch { return $false }
}

function Remove-RemoteSetupProject($Form, $Repo, $Policy, $Project) {
    if (!$Repo.permissions.push) { throw 'Revoking a project requires write access to the private coordinator.' }
    $json = Edit-SetupPolicy $Policy -RemoveRepository $Project.repository
    $remaining = @(ConvertFrom-SigningProjectPolicy $json)
    if ($remaining.Count -ne $Policy.projects.Count - 1 -or $Project.repository -iin $remaining.repository) {
        throw 'Could not remove exactly the reviewed project from signing-projects.json.'
    }
    $reply = Set-RemoteSetupPolicy $Policy $json "Revoke release signing for $($Project.repository)" | ConvertFrom-Json
    if ($reply.commit.sha -cnotmatch '\A[0-9a-f]{40}\z' -or $reply.content.sha -cnotmatch '\A[0-9a-f]{40}\z') {
        throw "GitHub accepted the policy write but its commit could not be verified. Refresh Projects and check $($Repo.full_name)'s main history."
    }
    $result = Get-ProjectsSnapshot $Repo $reply.content.sha $remaining
    $result.revoked = $Project.repository
    $result.commitSha = $reply.commit.sha
    $result.message = "Revoked $($Project.repository) in $($Repo.full_name) main."
    $result.localSynced = $false
    if ($Form.checkout) {
        $result.localSynced = Sync-LocalPolicyCommit $Form @($reply.commit.parents.sha) $reply.commit.sha 'signing-projects.json'
        if ($result.localSynced) {
            $result.message += ' The local worker checkout is current.'
        } else {
            $result.message += ' The local worker could not fast-forward to the revocation commit. Review and update the checkout in Setup.'
        }
    } else { $result.message += ' Refresh the signing host checkout in Setup.' }
    return $result
}

function Invoke-ProjectsAction($Form) {
    $repo = Get-SetupRepository $Form.coordinator -Private
    if ($repo.default_branch -cne 'main') { throw 'The private coordinator must use main as its default branch.' }
    $policy = Get-RemoteSetupPolicy $repo.full_name
    if ($Form.action -ceq 'list-projects') {
        $result = Get-ProjectsSnapshot $repo $policy.sha $policy.projects
    } else {
        if ($Form.policySha -cne $policy.sha) { throw 'The private project policy has changed. Refresh Projects and review the current authorization.' }
        $project = $policy.projects | Where-Object repository -CEQ $Form.project
        if (!$project) { throw 'The selected project is absent from this policy. Refresh Projects.' }
        if ($Form.action -ceq 'review-revocation') {
            $source = Get-ProjectOutstandingRuns $project.repository $project.workflow
            $coordinator = Get-ProjectOutstandingRuns $repo.full_name 'sign.yml' $project $policy.projects
            $result = @{coordinator=$repo.full_name; project=$project.repository; policySha=$policy.sha
                sourceWorkflowUrl="https://github.com/$($project.repository)/actions/workflows/$($project.workflow)"
                coordinatorWorkflowUrl="https://github.com/$($repo.full_name)/actions/workflows/sign.yml"
                sourceCheck=$source.check; sourceRuns=$source.runs; coordinatorCheck=$coordinator.check
                coordinatorRuns=$coordinator.runs; unidentifiedCoordinatorRuns=$coordinator.unidentified}
        } else { $result = Remove-RemoteSetupProject $Form $repo $policy $project }
    }
    $result | ConvertTo-Json -Depth 8 -Compress
}

function Test-CoordinatorPolicy([string]$Directory, [string]$Name) {
    $hostPolicy = Get-SigningHost (Join-Path $Directory 'signing-host.json')
    $null = Get-SigningProjects (Join-Path $Directory 'signing-projects.json')
    if ($hostPolicy.Coordinator -cne $Name) { throw 'The checkout has a different configured coordinator. Review signing-host.json.' }
}

function Assert-WorkerCheckoutState([string]$Path, [string]$Head) {
    if ((Invoke-SetupGit $Path @('branch','--show-current')) -cne 'main' -or (Invoke-SetupGit $Path @('rev-parse','HEAD')) -cne $Head) {
        throw 'The checkout revision or branch has changed. Refresh the worker status and review the update again.'
    }
    if (Invoke-SetupGit $Path @('status','--porcelain=v1','--untracked-files=all','--ignore-submodules=none')) {
        throw 'The private checkout has pending changes. Review them before updating the worker.'
    }
    foreach ($marker in 'MERGE_HEAD','CHERRY_PICK_HEAD','REVERT_HEAD','rebase-merge','rebase-apply','sequencer','BISECT_START') {
        if (Test-Path -LiteralPath (Join-Path $Path ".git/$marker")) { throw 'Complete the ongoing Git operation before updating the worker.' }
    }
}

function Assert-WorkerRevisions($Form) {
    $local = $Form.checkoutHead
    $remote = $Form.coordinatorHead
    if ($local -cnotmatch '\A[0-9a-f]{40}\z' -or $remote -cnotmatch '\A[0-9a-f]{40}\z') {
        throw 'Refresh the worker status before choosing a coordinator update.'
    }
    $ancestry = Get-Resource "repos/$($Form.coordinator)/compare/main...${local}?per_page=1"
    if ($ancestry.status -cnotin 'identical','behind' -or $ancestry.merge_base_commit.sha -cne $local -or $ancestry.base_commit.sha -cne $remote) {
        throw 'Private main has changed or diverged. Refresh the worker status and review the new revisions.'
    }
}

function Get-BundledWorkerVersion {
    (Get-Content -LiteralPath "$PSScriptRoot/../template/signer/signbouncer-worker.json" -Raw | ConvertFrom-Json).templateVersion
}

function Assert-BundledWorkerCompatibility([string]$AppVersion) {
    $marker = Read-WorkerMarker (Get-Content -LiteralPath "$PSScriptRoot/../template/signer/signbouncer-worker.json" -Raw)
    $check = Get-WorkerCompatibility -Marker $marker -AppVersion $AppVersion
    if (!$check.Compatible) { throw "A compatible SignBouncer application version is required. $($check.Reason)" }
}

function Get-CompatibleWorkerMarker([string]$Path, [string]$Revision, [string]$AppVersion) {
    $marker = Get-WorkerMarkerAtCommit -Checkout $Path -Commit $Revision
    $check = Get-WorkerCompatibility -Marker $marker -AppVersion $AppVersion
    if (!$check.Compatible) { throw "Update SignBouncer before using this worker revision. $($check.Reason)" }
    return $marker
}

function Open-WorkerUpdateLock($Settings) {
    $lockPath = Join-Path $Settings.Root 'worker.lock'
    Assert-OrdinaryPath $lockPath
    $null = [IO.Directory]::CreateDirectory($Settings.Root)
    try { return [IO.File]::Open($lockPath, 'OpenOrCreate', 'ReadWrite', 'None') }
    catch [IO.IOException] { throw 'Another worker is active or the signing account cannot lock its worker folder. Finish local work and try again.' }
}

function Read-CommittedSigningHost([string]$Path, [string]$Revision, [string]$Name) {
    $entry = Invoke-SetupGit $Path @('ls-tree','-l',$Revision,'--','signing-host.json')
    if ($entry -cnotmatch '\A100644 blob ([0-9a-f]{40})\s+([0-9]+)\tsigning-host\.json\z' -or [long]$Matches[2] -gt 1MB) {
        throw 'The coordinator must have an ordinary committed signing-host.json.'
    }
    $content = Invoke-SetupGit $Path @('cat-file','blob',$Matches[1])
    $temporary = [IO.Path]::GetTempFileName()
    try {
        [IO.File]::WriteAllText($temporary,$content)
        $settings = Get-SigningHost $temporary
    } finally { [IO.File]::Delete($temporary) }
    if ($settings.Coordinator -cne $Name) { throw 'The checkout policy names a different private coordinator.' }
    return $settings
}

function Get-ReviewedWorkerTip($Form, [string]$Path) {
    $head = $Form.checkoutHead
    $tip = $Form.coordinatorHead
    $null = Invoke-SetupGit $Path @('fetch','--no-tags','--no-recurse-submodules','--no-auto-maintenance','--refmap=','origin','refs/heads/main')
    if ((Invoke-SetupGit $Path @('rev-parse','FETCH_HEAD')) -cne $tip -or (Invoke-SetupGit $Path @('merge-base',$head,$tip)) -cne $head) {
        throw 'Fetched private main no longer matches the reviewed fast-forward. Refresh and review again.'
    }
}

function Update-WorkerCheckout($Form, [string]$Path, $Settings, $CurrentMarker, [switch]$AlreadyLocked) {
    $head = $Form.checkoutHead
    $tip = $Form.coordinatorHead
    $lock = if (!$AlreadyLocked) { Open-WorkerUpdateLock $Settings }
    $nextLock = $null
    try {
        if ($head -cne $tip) {
            Get-ReviewedWorkerTip $Form $Path
            if ($Form.expectedPolicyPath -and ((Invoke-SetupGit $Path @('rev-list','--parents','-n','1',$tip)) -cne "$tip $head" -or
                (Invoke-SetupGit $Path @('diff','--no-renames','--name-only',$head,$tip,'--')) -cne $Form.expectedPolicyPath)) {
                throw 'The fetched commit differs from the single reviewed policy change. Update the checkout in Setup.'
            }
            $nextMarker = Get-CompatibleWorkerMarker $Path $tip $Form.appVersion
            if ($CurrentMarker -and (!$nextMarker -or
                [version]$nextMarker.templateVersion -lt [version]$CurrentMarker.templateVersion -or
                [version]$nextMarker.minimumAppVersion -lt [version]$CurrentMarker.minimumAppVersion)) {
                throw 'The update removes or lowers the worker compatibility declaration. Review this change in the private coordinator.'
            }
            $nextSettings = Read-CommittedSigningHost $Path $tip $Form.coordinator
            if ($nextSettings.Root -ine $Settings.Root) { $nextLock = Open-WorkerUpdateLock $nextSettings }
            # Use NUL-delimited paths so a legitimate leading space or Unicode name remains part of the checked path.
            $changes = [string](Invoke-SetupGit $Path @('diff','--no-ext-diff','--no-renames','--raw','-z',$head,$tip,'--'))
            $parts = $changes.Split([char]0)
            for ($i = 0; $i + 1 -lt $parts.Length; $i += 2) {
                if ($parts[$i] -notmatch '^:(?:000000|100644|100755) (?:000000|100644|100755) ') {
                    throw 'The update changes a link or submodule. Review it in Git.'
                }
                $relative = $parts[$i + 1]
                if ($relative -imatch '[\x00-\x1f"\\:<>|?*]|(?:\A|/)(?:\.\.?|\.git)(?:/|\z)' -or [IO.Path]::IsPathRooted($relative)) {
                    throw 'The update includes an unsupported Windows checkout path. Review it in Git.'
                }
                Assert-OrdinaryPath (Join-Path $Path $relative)
            }
        }
        Assert-WorkerCheckoutState $Path $head
        Assert-WorkerRevisions $Form
        if ($head -cne $tip) {
            $null = Invoke-SetupGit $Path @('-c','submodule.recurse=false','merge','--ff-only','--no-autostash','--no-overwrite-ignore',$tip)
        }
        Assert-WorkerCheckoutState $Path $tip
        return @{message="The local worker checkout is current with $($Form.coordinator) main at $($tip.Substring(0,7))."}
    } finally {
        if ($nextLock) { $nextLock.Dispose() }
        if ($lock) { $lock.Dispose() }
    }
}

function Invoke-WorkerMaintenance($Form) {
    Assert-BundledWorkerCompatibility $Form.appVersion
    $repo = Get-SetupRepository $Form.coordinator -Private
    if ($repo.default_branch -cne 'main') { throw 'The private coordinator must use main as its default branch.' }
    $target = Get-CheckoutTarget $Form.checkout $Form.coordinator
    $gitDirectory = Join-Path $target '.git'
    if (!(Test-Path -LiteralPath $gitDirectory -PathType Container)) { throw 'Choose the existing private coordinator checkout on main.' }
    if ([IO.Path]::GetFullPath((Invoke-SetupGit $target @('rev-parse','--absolute-git-dir'))) -ine $gitDirectory) {
        throw 'The private checkout must use its own Git directory.'
    }
    Assert-WorkerRevisions $Form
    Assert-WorkerCheckoutState $target $Form.checkoutHead
    $currentMarker = Get-CompatibleWorkerMarker $target $Form.checkoutHead $Form.appVersion
    Assert-OrdinaryPath (Join-Path $target 'signing-host.json')
    $settings = Read-CommittedSigningHost $target $Form.checkoutHead $Form.coordinator
    if ($Form.action -ceq 'update-worker') { $result = Update-WorkerCheckout $Form $target $settings $currentMarker }
    else {
        . "$PSScriptRoot/WorkerTemplate.ps1"
        if ($Form.checkoutHead -cne $Form.coordinatorHead) { Get-ReviewedWorkerTip $Form $target }
        $result = Get-WorkerUpdateReview $Form $target $repo.permissions.push
        if ($Form.action -ceq 'apply-template' -or ($Form.action -ceq 'propose-template' -and $Form.reviewId)) {
            if ($Form.reviewId -cne $result.reviewId) { throw 'The update differs from the reviewed files or revisions. Refresh the update.' }
        }
        if ($Form.action -ceq 'propose-template') {
            if (!$repo.permissions.push) { throw 'Creating a pull request requires write access to the private coordinator.' }
            if (!$result.files.Count) { throw 'No standard worker files need updating.' }
            if (!$result.pullRequest) {
                $result.pullRequest = New-WorkerTemplateProposal -Checkout $target -Repository $Form.coordinator -Head $Form.coordinatorHead -AppVersion $Form.appVersion -LocalHead $Form.checkoutHead
                $result.message = "Review the worker changes in $($Form.coordinator)."
            }
        }
        if ($Form.action -ceq 'apply-template' -and !$result.reviewRequired) {
            if (!$repo.permissions.push -and $result.files.Count) { throw 'Installing worker files on the coordinator requires write access.' }
            $tip = $Form.coordinatorHead
            if ($Form.checkoutHead -cne $tip) {
                $null = Update-WorkerCheckout $Form $target $settings $currentMarker
                $settings = Read-CommittedSigningHost $target $tip $Form.coordinator
                $currentMarker = Get-CompatibleWorkerMarker $target $tip $Form.appVersion
            }
            if ($result.files.Count) {
                $lock = Open-WorkerUpdateLock $settings
                try {
                    Assert-WorkerCheckoutState $target $tip
                    Assert-WorkerRevisions $Form
                    foreach ($status in 'queued','in_progress','waiting','pending','requested') {
                        $active = Get-Resource "repos/$($Form.coordinator)/actions/workflows/sign.yml/runs?status=$status&per_page=1"
                        if ($null -eq $active.total_count -or $active.workflow_runs -isnot [array]) { throw 'Could not verify current signing jobs. Check the worker update again.' }
                        if ($active.total_count -gt 0) {
                            $result.deferred = $true
                            $result.message = "A signing job is $status on this coordinator. The worker update will be checked again after it finishes."
                            return ($result | ConvertTo-Json -Depth 4 -Compress)
                        }
                    }
                    # A pull request can be opened or edited while the PC syncs or queries active signing jobs.
                    # Revalidate its contents immediately before committing. GitHub atomically enforces the main SHA.
                    $latestContent = $null
                    $latest = Get-WorkerUpdateReview $Form $target $repo.permissions.push ([ref]$latestContent)
                    if ($latest.reviewId -cne $Form.reviewId) { throw 'The reviewed worker files changed. Refresh the update.' }
                    if ($latest.reviewRequired) { return ($latest | ConvertTo-Json -Depth 4 -Compress) }
                    try { $commit = Install-WorkerTemplateFiles $Form $latestContent }
                    catch {
                        if (!$_.Exception.Data['WorkerReviewRequired']) { throw }
                        $result.reviewRequired = $true
                        $result.message = 'GitHub requires a pull request or passing checks for this worker update. Submit the listed files for review.'
                        return ($result | ConvertTo-Json -Depth 4 -Compress)
                    }
                    $sync = $Form.Clone()
                    $sync.checkoutHead = $tip
                    $sync.coordinatorHead = $commit
                    try { $null = Update-WorkerCheckout $sync $target $settings $currentMarker -AlreadyLocked }
                    catch { throw "The coordinator was updated at $($commit.Substring(0,7)). Sync this PC from its latest private main. $($_.Exception.Message)" }
                    $result.message = "Installed $($result.files.Count) worker files on $($Form.coordinator) and this PC at $($commit.Substring(0,7))."
                } finally { $lock.Dispose() }
            } else { $result.message = "The worker on this PC is current with $($Form.coordinator) at $($tip.Substring(0,7))." }
            $result.templateStatus = if ($result.customized.Count) { 'customized' } else { 'current' }
        }
    }
    $result | ConvertTo-Json -Depth 4 -Compress
}

function Sync-SetupWorker($Form, [string]$Path) {
    $main = Get-Resource "repos/$($Form.coordinator)/git/ref/heads/main"
    if ($main.ref -cne 'refs/heads/main' -or $main.object.type -cne 'commit' -or $main.object.sha -cnotmatch '\A[0-9a-f]{40}\z') {
        throw 'GitHub did not identify the private coordinator main commit.'
    }
    $sync = @{action='update-worker'; checkout=$Path; coordinator=$Form.coordinator
        checkoutHead=(Invoke-SetupGit $Path @('rev-parse','HEAD')); coordinatorHead=$main.object.sha
        appVersion=($Form.appVersion ?? (Get-BundledWorkerVersion))}
    $null = Invoke-WorkerMaintenance $sync
}

function Connect-Coordinator($Form, [bool]$AddProject) {
    $name = $Form.coordinator
    $target = Get-CheckoutTarget $Form.checkout $name
    $existsLocally = Test-Path -LiteralPath (Join-Path $target '.git')
    $repo = Get-SetupRepository $name -Private -AllowMissing
    if (!$repo -and ($AddProject -or $existsLocally)) { throw 'Cannot read that private coordinator. Check its name and your GitHub permissions.' }
    $first = !$repo
    if ($repo) {
        $branches = @(Get-Resource "repos/$name/branches?per_page=1" | Where-Object { $_ })
        $first = $branches.Count -eq 0
        if (!$first -and $repo.default_branch -cne 'main') { throw 'The existing private coordinator must use main as its default branch.' }
        if (($first -or $AddProject) -and !$repo.permissions.push) { throw 'GitHub write access to the private coordinator is required to publish this change.' }
    }
    Assert-BundledWorkerCompatibility ($Form.appVersion ?? (Get-BundledWorkerVersion))
    if ($AddProject -and $first) { throw 'Initialize the private coordinator before adding another project.' }
    if ($first -or $AddProject) {
        $null = Get-SetupRepository $Form.project
        Assert-SetupProject $Form
    }
    if ($first -and [string]::IsNullOrWhiteSpace($Form.certificatePath)) { throw 'Select the public RSA code-signing certificate for the first coordinator policy.' }
    if ($first) {
        # Validate and render the complete reviewed scaffold before publishing or touching the user's checkout.
        $staging = [IO.Directory]::CreateTempSubdirectory('signbouncer-bootstrap-')
        try {
            $draft = Join-Path $staging.FullName 'scaffold'
            $init = @{ Destination = $draft; Coordinator = $name; SourceRepository = $Form.project; CertificatePath = $Form.certificatePath
                AppFiles = [string[]]$Form.appFiles; SourceTokenSecret = $Form.sourceTokenSecret }
            if ($Form.installerFile) { $init.InstallerFile = $Form.installerFile }
            & "$PSScriptRoot/Initialize-Signer.ps1" @init 6>$null
            $paths = @(Get-ChildItem -LiteralPath $draft -Force -File -Recurse | ForEach-Object { [IO.Path]::GetRelativePath($draft,$_.FullName).Replace('\','/') })
            if (!$repo) {
                $null = Invoke-GitHub @('repo','create',$name,'--private')
                $repo = Get-SetupRepository $name -Private
            }
            if (!$existsLocally) { $null = Invoke-GitHub @('repo','clone',$name,$target) }
            $null = Get-CheckoutTarget $target $name
            if (Invoke-SetupGit $target @('ls-remote','--heads','origin')) { throw 'The coordinator acquired a branch. Refresh and review before applying setup.' }
            $localHeads = Invoke-SetupGit $target @('for-each-ref','--format=%(refname)','refs/heads/')
            if ($localHeads) {
                if ($localHeads -cne 'refs/heads/main' -or (Invoke-SetupGit $target @('branch','--show-current')) -cne 'main' -or (Invoke-SetupGit $target @('status','--porcelain')) -or
                    (Invoke-SetupGit $target @('show','-s','--format=%P','main'))) { throw 'The checkout already contains unrelated work.' }
            }
            $tracked = Invoke-SetupGit $target @('ls-files')
            if ($tracked -and @($tracked -split '\r?\n' | Where-Object { $_ -cnotin $paths }).Count) {
                throw 'The checkout already contains unrelated staged entries.'
            }
            if (!$localHeads) {
                # On retry we permit only files that match the reviewed scaffold, including their complete contents.
                $present = @(Get-ChildItem -LiteralPath $target -Force | Where-Object Name -CNE '.git' | ForEach-Object {
                    Assert-OrdinaryPath $_.FullName
                    if ($_.PSIsContainer) { Get-ChildItem -LiteralPath $_.FullName -Force -Recurse } else { $_ }
                })
                foreach ($item in $present) {
                    Assert-OrdinaryPath $item.FullName
                    if ($item.PSIsContainer) { continue }
                    $rel = [IO.Path]::GetRelativePath($target, $item.FullName).Replace('\','/')
                    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint -or $rel -cnotin $paths -or
                        (Get-FileHash -LiteralPath $item.FullName).Hash -cne (Get-FileHash -LiteralPath (Join-Path $draft $rel)).Hash) {
                        throw 'The local checkout contains files outside the prepared scaffold. Use a clean folder.'
                    }
                }
                foreach ($rel in $paths) {
                    $destination = Join-Path $target $rel
                    Assert-OrdinaryPath $destination
                    $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($destination))
                    if (![IO.File]::Exists($destination)) { [IO.File]::Copy((Join-Path $draft $rel), $destination) }
                }
                $null = Invoke-SetupGit $target @('symbolic-ref','HEAD','refs/heads/main')
                $null = Invoke-SetupGit $target (@('add','--') + $paths)
                $null = Invoke-SetupGit $target @('commit','-m','Configure hardware release signing')
            }
            $committed = (Invoke-SetupGit $target @('ls-tree','-r','--name-only','main')) -split '\r?\n'
            if (@(Compare-Object $paths $committed -CaseSensitive).Count) { throw 'The bootstrap commit contains a different file set. Inspect the checkout.' }
            foreach ($rel in $paths) {
                $object = Invoke-SetupGit $target @('ls-tree','main','--',$rel)
                $hash = Invoke-SetupGit $target @('hash-object','--path',$rel,(Join-Path $draft $rel))
                if ($object -cnotmatch ('\A100644 blob ' + [regex]::Escape($hash) + '\t')) { throw "The bootstrap commit differs from the template at $rel." }
            }
            $null = Invoke-SetupGit $target @('push','-u','origin','main:refs/heads/main')
            $remote = Get-SetupRepository $name -Private
            if ($remote.default_branch -cne 'main') { throw 'Set main as the private repository default branch in GitHub Settings.' }
        } finally {
            if ($staging.Parent.FullName -ne [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetTempPath()) -or !$staging.Name.StartsWith('signbouncer-bootstrap-')) { throw 'Unexpected staging location.' }
            Remove-Item -LiteralPath $staging.FullName -Recurse -Force
        }
    } else {
        if (!$existsLocally) {
            # Validate the remote revision in a fresh temporary clone before installing any worker scripts.
            # Stage beside the chosen path so its final move stays on the same filesystem.
            $parent = [IO.Path]::GetDirectoryName($target)
            $pending = Join-Path $parent ("signbouncer-connect-" + [guid]::NewGuid().ToString('N'))
            if ([IO.Path]::Exists($pending)) { throw 'The temporary coordinator staging path already exists.' }
            $null = [IO.Directory]::CreateDirectory($pending)
            try {
                $null = Invoke-GitHub @('repo','clone',$name,$pending,'--','--no-checkout','--single-branch','--branch','main')
                $null = Get-CheckoutTarget $pending $name
                $revision = Invoke-SetupGit $pending @('rev-parse','HEAD')
                $null = Get-CompatibleWorkerMarker $pending $revision ($Form.appVersion ?? (Get-BundledWorkerVersion))
                $null = Invoke-SetupGit $pending @('restore','--source=HEAD','--staged','--worktree','--','.')
                Assert-WorkerCheckoutState $pending $revision
                Test-CoordinatorPolicy $pending $name
                Assert-OrdinaryPath $target
                if ([IO.Directory]::Exists($target)) { [IO.Directory]::Delete($target) }
                [IO.Directory]::Move($pending,$target)
            } finally {
                if ([IO.Directory]::Exists($pending)) {
                    $cleanup = [IO.Path]::GetFullPath($pending)
                    if ([IO.Path]::GetDirectoryName($cleanup) -ine $parent -or [IO.Path]::GetFileName($cleanup) -cnotmatch '\Asignbouncer-connect-[a-f0-9]{32}\z') {
                        throw 'Unexpected coordinator staging path.'
                    }
                    Remove-Item -LiteralPath $cleanup -Recurse -Force
                }
            }
        }
        Sync-SetupWorker $Form $target
        Test-CoordinatorPolicy $target $name
        if ($AddProject) {
            Publish-SetupProject $Form
            Sync-SetupWorker $Form $target
            Write-Host "Confirmed $($Form.project) in the private signing policy."
        }
    }
    Write-Host "Private coordinator $name is ready at $target."
}

function Get-ProjectSetupStatus($Form) {
    $repo = Get-SetupRepository $Form.project
    $name = $repo.full_name
    $path = "repos/$name/environments/signing"
    $envInfo = Get-Resource $path -AllowMissing
    $workflow = Get-Resource "repos/$name/actions/workflows/release.yml" -AllowMissing
    Write-Host "Public source $name. Default branch $($repo.default_branch)."
    $problems = @()
    if ($repo.default_branch -cne 'main') { $problems += 'The release protocol expects main for rehearsals.' }
    if (!$workflow -or $workflow.state -cne 'active') { $problems += 'Install or enable .github/workflows/release.yml in the source repository.' }
    if (!$envInfo -or !($envInfo.protection_rules | Where-Object { $_.type -ceq 'required_reviewers' -and $_.reviewers.Count })) {
        $problems += 'Configure the signing environment and a required reviewer.'
    }
    if ($envInfo) {
        $rules = @(Get-SetupBranchRules $path | ForEach-Object { "$($_.type)/$($_.name)" })
        if (!$envInfo.deployment_branch_policy.custom_branch_policies -or $rules.Count -ne 2 -or
            'branch/main' -cnotin $rules -or 'tag/v*.*.*' -cnotin $rules) {
            $problems += 'Review the signing environment restrictions: use branch main and tag v*.*.*.'
        }
    }
    if ($repo.permissions.admin) {
        foreach ($setting in @(
            @{path="$path/secrets/SIGNING_REPOSITORY"; message='Configure the private coordinator in the source signing environment.'}
            @{path="$path/variables/SIGNING_APP_CLIENT_ID"; message='Configure the GitHub App client ID.'}
            @{path="$path/secrets/SIGNING_APP_PRIVATE_KEY"; message='Authorize this project on the computer holding its GitHub App PEM.'}
        )) {
            if (!(Get-Resource $setting.path -AllowMissing)) { $problems += $setting.message }
        }
        if (!(Get-Resource "repos/$name/actions/secrets/SIGNING_CERTIFICATE_BASE64" -AllowMissing) -and
            !(Get-Resource "repos/$name/actions/variables/SIGNING_CERTIFICATE_REPOSITORY" -AllowMissing).value) {
            $problems += 'Configure the queue certificate repository or the public code-signing certificate for the source.'
        }
    } else { $problems += 'A source administrator must check credential presence.' }
    if ($problems.Count) { foreach ($problem in $problems) { Write-Host $problem }; return }
    Write-Host 'GitHub confirmed the source workflow, reviewer and credential names. Rehearse to exercise the stored values.'
}

function Invoke-ProjectSetup($Form) {
    foreach ($entry in $Form.GetEnumerator()) {
        if ($entry.Key -ceq 'readerToken') { continue }
        foreach ($value in @($entry.Value)) {
            if ($value -is [string] -and ($value -match '(?:-----BEGIN (?:RSA |EC |ENCRYPTED |OPENSSH )?PRIVATE KEY-----|(?:github_pat_|gh[pousr]_)[A-Za-z0-9_]{20,})' -or
                ($Form.readerToken -and $value.Contains($Form.readerToken,[StringComparison]::Ordinal)))) {
                throw 'A setup field contains credential text. Use the masked artifact reader field or select the GitHub App PEM file.'
            }
        }
    }
    if ($Form.action -cin 'update-worker','check-template','propose-template','apply-template') {
        Invoke-WorkerMaintenance $Form
        return
    }
    if ($Form.action -cin 'list-projects','review-revocation','revoke-project') {
        Invoke-ProjectsAction $Form
        return
    }
    if ($Form.action -cin 'certificate-status','review-certificate','replace-certificate') {
        . "$PSScriptRoot/QueueCertificate.ps1"
        Invoke-QueueCertificate $Form | ConvertTo-Json -Depth 12 -Compress
        return
    }
    if (!$Form.sourceTokenSecret) { $Form.sourceTokenSecret = 'SIGNING_SOURCE_READ_TOKEN' }
    if ($Form.sourceTokenSecret -cnotmatch '\ASIGNING_SOURCE_READ_TOKEN(?:_[A-Z0-9_]+)?\z') { throw 'Choose a SIGNING_SOURCE_READ_TOKEN secret name.' }
    switch -CaseSensitive ($Form.action) {
        check {
            Get-ProjectSetupStatus $Form
            if ($Form.appKeyPath) { Set-ProjectSource $Form -KeyOnly -VerifyOnly }
        }
        coordinator { Connect-Coordinator $Form $false }
        allowlist { Connect-Coordinator $Form $true }
        source { Set-ProjectSource $Form }
        key { Set-ProjectSource $Form -KeyOnly }
        reader {
            $repo = Get-SetupRepository $Form.coordinator -Private
            if (!$repo.permissions.admin) { throw 'A coordinator administrator must save the source reader.' }
            if (!$Form.readerToken -or $Form.readerToken -match '[\s\p{C}]') { throw 'Enter the fine-grained source artifact reader token.' }
            $secret = $Form.sourceTokenSecret
            $null = Invoke-GitHub @('secret','set',$secret,'--repo',$Form.coordinator) $Form.readerToken
            if (!(Get-Resource "repos/$($Form.coordinator)/actions/secrets/$secret")) { throw 'GitHub did not confirm the source reader secret.' }
            Write-Host "Saved $secret in $($Form.coordinator). A rehearsal tests its artifact read permission."
        }
        rehearse {
            $repo = Get-SetupRepository $Form.project
            if (!$repo.permissions.push) { throw 'The current GitHub login needs workflow dispatch access on the source repository.' }
            $null = Invoke-GitHub @('workflow','run','release.yml','--repo',$Form.project,'--ref','main')
            Write-Host "Requested a rehearsal on $($Form.project) main. Open Actions for the build, then Waiting for signing."
        }
        default { throw 'Unknown project setup action.' }
    }
}

function Set-ProjectSource($Form, [switch]$KeyOnly, [switch]$VerifyOnly) {
    $options = @{ SourceRepository = $Form.project; CoordinatorRepository = $Form.coordinator; KeyOnly = $KeyOnly; VerifyOnly = $VerifyOnly }
    foreach ($name in 'appKeyPath','clientId','certificatePath','certificateRepository','reviewer') {
        if ($Form[$name]) { $options[$name] = $Form[$name] }
    }
    & "$PSScriptRoot/Configure-Source.ps1" @options
}

if ($MyInvocation.InvocationName -ne '.') {
    try {
        [Console]::InputEncoding = [Text.UTF8Encoding]::new($false)
        [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
        $cli = Get-SetupGitHubCli
        try { $form = [Console]::ReadLine() | ConvertFrom-Json -AsHashtable -ErrorAction Stop } catch { throw 'Invalid setup request.' }
        Invoke-ProjectSetup $form
    } catch {
        [Console]::Out.WriteLine("Setup failed. $($_.Exception.Message)")
        exit 1
    } finally { if ($form -is [Collections.IDictionary]) { $form.Clear() } }
}
