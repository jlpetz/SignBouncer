#Requires -Version 7.6
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../tools/WorkerTemplate.ps1"
. "$PSScriptRoot/../tools/WorkerCompatibility.ps1"
function Assert($Condition, [string]$Message) { if (!$Condition) { throw $Message } }
function Expect-Error([scriptblock]$Action, [string]$Pattern) {
    try { $null = & $Action } catch { if ($_.Exception.Message -match $Pattern) { return }; throw }
    throw "Expected an error matching $Pattern"
}
function Test-Git([string[]]$Arguments) {
    $out = & git -C $checkout @Arguments 2>$null
    if ($LASTEXITCODE) { throw "Fixture git $($Arguments[0]) failed." }
    $out
}
function Get-Resource([string]$Path, [switch]$AllowMissing) {
    switch -Regex ($Path) {
        '^repos/example/private$' { return @{private=$true;permissions=@{push=$true};full_name=$repo;default_branch='main'} }
        '/git/ref/heads/main$' { return @{ref='refs/heads/main';object=@{type='commit';sha=$state.main}} }
        '/pulls\?state=open&base=main&sort=created&direction=asc&per_page=100&page=1$' { return }
        '/git/ref/heads/signbouncer/update-[0-9a-f]{12}-[0-9a-f]{12}$' { return $state.ref }
        '/git/commits/[0-9a-f]{40}$' {
            if ($Path.EndsWith("/$head")) { return @{sha=$head;tree=@{sha=(Test-Git @('rev-parse',"${head}^{tree}"))}} }
            return @{tree=@{sha=$state.branchTree};parents=@(@{sha=$head})}
        }
        '/pulls\?state=all&base=main&head=example%3Asignbouncer%2Fupdate-' { return $state.pull }
        default { throw "Unexpected API read: $Path" }
    }
}
function Write-TemplateGitHub([string]$Path, [hashtable]$Body) {
    switch -Regex ($Path) {
        '/git/trees$' {
            Assert ($Body.base_tree -ceq (Test-Git @('rev-parse',"${head}^{tree}"))) 'Missing the original base tree.'
            Assert (@($Body.tree.path | Sort-Object) -join ',' -ceq $state.expected) 'Proposal included private files or omitted an expected change.'
            foreach ($e in $Body.tree) {
                Assert ($e.type -ceq 'blob' -and $e.mode -ceq '100644') 'Unexpected file mode.'
                if ($e.path -ceq 'signing-policy.json') {
                    $changed = $e.content | ConvertFrom-Json -AsHashtable
                    Assert ($changed.privatePolicy -eq $true -and $changed.Count -eq 2 -and $changed.renewalReminder.afterMonths -eq 12 -and
                        $changed.renewalReminder.beforeExpiryDays -eq 75) 'Private settings were overwritten by the stock template.'
                } else { Assert ($e.content -ceq (Read-WorkerTemplateText $e.path)) 'Unexpected stock file content.' }
            }
            $state.treeWrites++
            return @{sha='b'*40}
        }
        '/git/commits$' {
            Assert ($Body.parents.Count -eq 1 -and $Body.parents[0] -ceq $head -and $Body.tree -ceq ('b'*40)) 'Unexpected commit parent or tree.'
            $state.commits++
            return @{sha='c'*40}
        }
        '/git/refs$' {
            Assert (!$state.ref -and $Body.ref -ceq "refs/heads/signbouncer/update-$($head.Substring(0,12))-$('b'*12)") 'The proposal must only create its own branch.'
            $state.ref = @{ref=$Body.ref;object=@{sha=$Body.sha;type='commit'}}
            if ($state.lostRefReply) { $state.lostRefReply = $false; throw 'Fixture lost response after creating the branch.' }
            return $state.ref
        }
        '/pulls$' {
            Assert (!$state.pull -and $Body.draft -eq $true -and $Body.base -ceq 'main' -and "refs/heads/$($Body.head)" -ceq $state.ref.ref) 'Unexpected PR target.'
            $state.pull = @{state='open';number=7;base=@{ref='main';repo=@{full_name='example/private'}}
                head=@{ref=$Body.head;sha=$state.ref.object.sha;repo=@{full_name='example/private'}}}
            if ($state.lostPullReply) { $state.lostPullReply = $false; throw 'Fixture lost response after creating the draft.' }
            $state.pull
        }
        default { throw "Unexpected API mutation: $Path" }
    }
}

$repo = 'example/private'
$tmp = [IO.Directory]::CreateTempSubdirectory('signbouncer-template-')
$checkout = Join-Path $tmp.FullName 'coordinator'
try {
    $bundle = Join-Path $tmp.FullName 'app'
    $null = New-Item -ItemType Directory -Path "$bundle/tools",$checkout
    Copy-Item -LiteralPath "$PSScriptRoot/../tools/WorkerTemplate.ps1","$PSScriptRoot/../tools/WorkerSettings.ps1","$PSScriptRoot/../tools/worker-template-history.json" -Destination "$bundle/tools"
    Copy-Item -LiteralPath "$PSScriptRoot/../template" -Destination $bundle -Recurse
    $mockWrite = ${function:Write-TemplateGitHub}
    . "$bundle/tools/WorkerTemplate.ps1"
    ${function:Write-TemplateGitHub} = $mockWrite

    $manifestPath = (Resolve-Path "$PSScriptRoot/../Cargo.toml").Path
    $metadata = & cargo metadata --manifest-path $manifestPath --no-deps --format-version 1 --locked | ConvertFrom-Json
    if ($LASTEXITCODE) { throw 'Could not load the application package version.' }
    $packageVersion = ($metadata.packages | Where-Object name -ceq 'signbouncer').version
    $bundled = Read-WorkerTemplateText 'signbouncer-worker.json' | ConvertFrom-Json -AsHashtable
    Assert ((Get-WorkerCompatibility $bundled $packageVersion).Compatible) 'The GUI release must support the worker shipped in its own installer.'
    $nextPatch = [version]$packageVersion
    $nextPatch = "$($nextPatch.Major).$($nextPatch.Minor).$($nextPatch.Build + 1)"
    Assert ((Get-WorkerCompatibility $bundled $nextPatch).Compatible) 'A GUI-only patch must be able to reuse the earlier compatible worker.'

    # Exercise the real stock entry point. Its first imported file stops this test before host checks, any
    # GitHub call or hardware use, and proves whether the client-version check ran before worker startup.
    $gate = Join-Path $tmp.FullName 'client-check'
    $null = [IO.Directory]::CreateDirectory($gate)
    Copy-Item -LiteralPath "$bundle/template/signer/SigningWorker.ps1","$bundle/template/signer/signbouncer-worker.json" -Destination $gate
    [IO.File]::WriteAllText("$gate/SigningTools.ps1", "throw 'Fixture reached worker startup.'")
    foreach ($old in '', '0.2.0') {
        $oldOptions = if ($old) { @{ClientVersion=$old} } else { @{} }
        Expect-Error { & "$gate/SigningWorker.ps1" -Mode Review -EventSink {} @oldOptions } 'Update SignBouncer'
        Expect-Error { & "$gate/SigningWorker.ps1" -Mode review -EventSink {} @oldOptions } 'Update SignBouncer'
    }
    foreach ($accepted in $packageVersion,$nextPatch) {
        Expect-Error { & "$gate/SigningWorker.ps1" -Mode Review -EventSink {} -ClientVersion $accepted } 'Fixture reached worker startup'
    }
    Expect-Error { & "$gate/SigningWorker.ps1" -Mode Review } 'Fixture reached worker startup'
    foreach ($badMarker in '{"schema":1,"workerProtocol":1}', '{"schema":"1","workerProtocol":1,"minimumAppVersion":"0.1.0","templateVersion":"0.1.0"}') {
        [IO.File]::WriteAllText("$gate/signbouncer-worker.json", $badMarker)
        Assert (!(Get-WorkerCompatibility (Read-WorkerMarker $badMarker) $packageVersion).Compatible) 'The GUI accepted an invalid declaration.'
        Expect-Error { & "$gate/SigningWorker.ps1" -Mode Review -EventSink {} -ClientVersion $packageVersion } 'Unsupported worker compatibility declaration'
    }

    $historyPath = "$bundle/tools/worker-template-history.json"
    $history = Get-Content -LiteralPath $historyPath -Raw | ConvertFrom-Json -AsHashtable
    $paths = @(Get-WorkerTemplateFiles)
    Assert ($paths.Count -eq ($paths | Select-Object -Unique).Count) 'Duplicate worker paths.'
    Assert (!($paths | Where-Object { $_ -cnotmatch '\A(?:[A-Za-z][A-Za-z-]+\.ps1|\.github/workflows/sign\.yml)\z' })) 'The allowlist contains a configuration or extra workflow.'
    foreach ($path in $paths) {
        $destination = Join-Path $checkout $path
        $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($destination))
        [IO.File]::WriteAllText($destination, (Read-WorkerTemplateText $path))
    }
    $workerPath = Join-Path $checkout 'SigningWorker.ps1'
    # Use a synthetic prior release to exercise the real 0.2.0 -> 0.2.1 dependency on the new marker without a tags fetch.
    $previousWorker = '# stock worker from before the GUI version handshake'
    $history['v0.2.0']['SigningWorker.ps1'] = Get-TemplateBlobId $previousWorker
    [IO.File]::WriteAllText($historyPath, ($history | ConvertTo-Json -Depth 4))
    [IO.File]::WriteAllText($workerPath, $previousWorker)
    $null = Test-Git @('init','-b','main')
    $null = Test-Git @('config','user.name','Fixture')
    $null = Test-Git @('config','user.email','signer@example.invalid')
    $null = Test-Git @('config','core.autocrlf','false')
    $null = Test-Git @('add','.')
    $null = Test-Git @('commit','-m','Current worker')
    $head = Test-Git @('rev-parse','HEAD')
    $status = Get-WorkerTemplateStatus $checkout $repo $head
    $markerName = 'signbouncer-worker.json'
    $markerPath = Join-Path $checkout $markerName
    Assert ($status.current.Count -eq ($paths.Count - 1) -and !$status.customized.Count -and ($status.outdated -join ',') -ceq 'SigningWorker.ps1' -and ($status.missing -join ',') -ceq $markerName) 'Clean unversioned worker cannot adopt the handshake and compatibility floor together.'
    $state = @{main=$head;treeWrites=0;commits=0;ref=$null;pull=$null;branchTree='b'*40;expected='signbouncer-worker.json,SigningWorker.ps1'}
    Assert ((New-WorkerTemplateProposal $checkout $repo $head) -ceq "https://github.com/$repo/pull/7") 'A stock 0.2.0 coordinator could not propose the declaration with its worker update.'
    [IO.File]::WriteAllText($workerPath, (Read-WorkerTemplateText 'SigningWorker.ps1'))
    $null = Test-Git @('add','SigningWorker.ps1')
    $null = Test-Git @('commit','-m','Current script before marker')
    $head = Test-Git @('rev-parse','HEAD')
    $status = Get-WorkerTemplateStatus $checkout $repo $head
    Assert (!$status.outdated.Count -and ($status.missing -join ',') -ceq $markerName) 'Fully stock scripts must still be able to adopt just their marker.'
    $marker = Read-WorkerTemplateText $markerName | ConvertFrom-Json -AsHashtable
    [IO.File]::WriteAllText($markerPath, ($marker | ConvertTo-Json -Compress))
    $null = Test-Git @('add',$markerName)
    $null = Test-Git @('commit','-m','Adopt stock compatibility floor')
    $head = Test-Git @('rev-parse','HEAD')
    $status = Get-WorkerTemplateStatus $checkout $repo $head
    Assert ($status.current.Count -eq $paths.Count + 1 -and !$status.customized.Count -and !$status.missing.Count) 'Identical semantic declaration marked pending.'
    $patchStatus = Get-WorkerTemplateStatus $checkout $repo $head -AppVersion $nextPatch
    Assert ($patchStatus.current.Count -eq $status.current.Count) 'Template comparison failed for a newer compatible GUI patch.'
    # Keep private policy enforcement and both ends of signing-time source checks together on upgrade.
    $liveFiles = @('.github/workflows/sign.yml','Source-Request.ps1','Invoke-SigningBatch.ps1','SigningConfirmation.ps1','SigningRounds.ps1','SigningAdmission.ps1')
    foreach ($path in $liveFiles) {
        $old = "# fixture previous version of $path"
        $history['v0.2.1'][$path] = Get-TemplateBlobId $old
        [IO.File]::WriteAllText((Join-Path $checkout $path), $old)
    }
    [IO.File]::WriteAllText($historyPath, ($history | ConvertTo-Json -Depth 4))
    $null = Test-Git @('add','.')
    $previous = Test-Git @('commit-tree',(Test-Git @('write-tree')),'-p',$head,'-m','Pre-live-policy worker')
    $previousStatus = Get-WorkerTemplateStatus $checkout $repo $previous
    Assert (($liveFiles | Where-Object { $_ -cnotin $previousStatus.outdated }).Count -eq 0) 'Clean coordinator cannot propose the complete live-policy upgrade.'
    [IO.File]::WriteAllText("$checkout/LiveSourceRun.ps1", '# private source verifier')
    $null = Test-Git @('add','LiveSourceRun.ps1')
    $customVerifier = Test-Git @('commit-tree',(Test-Git @('write-tree')),'-p',$previous,'-m','Team-maintained source verifier')
    $verifierStatus = Get-WorkerTemplateStatus $checkout $repo $customVerifier
    Assert (($liveFiles | Where-Object { $_ -cnotin $verifierStatus.customized }).Count -eq 0) 'Proposed a partial source-check upgrade with a team-maintained verifier.'
    $null = Test-Git @('restore','--source=HEAD','--staged','--worktree','--','LiveSourceRun.ps1')
    [IO.File]::WriteAllText((Join-Path $checkout $liveFiles[0]), '# customized coordinator workflow')
    $null = Test-Git @('add','.')
    $mixed = Test-Git @('commit-tree',(Test-Git @('write-tree')),'-p',$previous,'-m','Private workflow customization')
    $mixedStatus = Get-WorkerTemplateStatus $checkout $repo $mixed
    Assert (($liveFiles | Where-Object { $_ -cnotin $mixedStatus.customized }).Count -eq 0) 'Proposed partial live-policy integration without the private workflow credential.'
    $oldSigner = '# fixture signer before smart-card diagnostics'
    [IO.File]::WriteAllText((Join-Path $checkout 'Sign-Files.ps1'), $oldSigner)
    $history['v0.2.3']['Sign-Files.ps1'] = Get-TemplateBlobId $oldSigner
    [IO.File]::WriteAllText($historyPath, ($history | ConvertTo-Json -Depth 4))
    $null = Test-Git @('add','Sign-Files.ps1')
    $partial = Test-Git @('commit-tree',(Test-Git @('write-tree')),'-p',$mixed,'-m','Historical signer without an upgradable confirmation helper')
    $partialStatus = Get-WorkerTemplateStatus $checkout $repo $partial
    Assert ('Sign-Files.ps1' -cin $partialStatus.customized) 'Offered a Sign-Files upgrade without its matching confirmation helper.'
    $null = Test-Git @('restore','--source=HEAD','--staged','--worktree','--','Sign-Files.ps1')
    $null = Test-Git (@('restore','--source=HEAD','--staged','--worktree','--') + $liveFiles)
    $futureTemplate = $marker.Clone()
    $futureTemplate.templateVersion = $nextPatch
    [IO.File]::WriteAllText($markerPath, ($futureTemplate | ConvertTo-Json -Compress))
    $null = Test-Git @('add',$markerName)
    $null = Test-Git @('commit','-m','Private main already has a newer template')
    $futureHead = Test-Git @('rev-parse','HEAD')
    Expect-Error { Get-WorkerTemplateStatus $checkout $repo $futureHead -AppVersion $nextPatch } 'newer worker template'
    foreach ($item in @(@{key='minimumAppVersion';value='99.0.0'},@{key='templateVersion';value='99.0.0'},@{key='workerProtocol';value=999},@{key='schema';value=99})) {
        $incompatible = $marker.Clone()
        $incompatible[$item.key] = $item.value
        [IO.File]::WriteAllText($markerPath, ($incompatible | ConvertTo-Json -Compress))
        $null = Test-Git @('add',$markerName)
        $null = Test-Git @('commit','-m','Ahead of installed app')
        $head = Test-Git @('rev-parse','HEAD')
        Expect-Error { Get-WorkerTemplateStatus $checkout $repo $head } '.'
    }
    [IO.File]::WriteAllText($markerPath, 'totally invalid')
    $null = Test-Git @('add',$markerName)
    $null = Test-Git @('commit','-m','Malformed declaration')
    $head = Test-Git @('rev-parse','HEAD')
    Expect-Error { Get-WorkerTemplateStatus $checkout $repo $head } '.'
    $null = Test-Git @('rm',$markerName)
    $null = Test-Git @('commit','-m','Intentionally removed compatibility declaration')
    $head = Test-Git @('rev-parse','HEAD')
    $status = Get-WorkerTemplateStatus $checkout $repo $head
    Assert ($markerName -cin $status.customized -and !$status.missing.Count) 'A removed declaration was offered again.'

    # Build an independent historical checkout (no remote/tag history necessary on a shallow CI runner).
    $oldText = "# reviewing a historical worker`n"
    $history['v0.1.0']['SigningQueue.ps1'] = Get-TemplateBlobId $oldText
    [IO.File]::WriteAllText($historyPath, ($history | ConvertTo-Json -Depth 4))
    [IO.File]::WriteAllText("$checkout/SigningQueue.ps1", $oldText.Replace("`n","`r`n"))
    [IO.File]::WriteAllText($workerPath, $previousWorker)
    [IO.File]::WriteAllText("$checkout/Invoke-SigningBatch.ps1", '# private customization')
    [IO.File]::WriteAllText("$checkout/signing-policy.json", '{"privatePolicy":true}')
    [IO.File]::Delete("$checkout/SigningProgress.ps1")
    [IO.File]::Delete("$checkout/SigningProjects.ps1")
    $null = Test-Git @('add','-A')
    $null = Test-Git @('update-index','--chmod=+x','--','SigningTools.ps1')
    $rootTree = Test-Git @('write-tree')
    $head = Test-Git @('commit-tree',$rootTree,'-m','Private coordinator predates the progress module')
    $null = Test-Git @('reset','--hard',$head)
    $status = Get-WorkerTemplateStatus $checkout $repo $head
    Assert (($status.missing -join ',') -ceq 'SigningProgress.ps1' -and ($status.outdated -join ',') -ceq 'SigningQueue.ps1') 'Lost new modules or normalized older stock files.'
    foreach ($path in 'Invoke-SigningBatch.ps1','SigningProjects.ps1','SigningWorker.ps1','SigningTools.ps1') { Assert ($path -cin $status.customized) "Did not protect $path." }
    Assert ($markerName -cin $status.customized -and $markerName -cnotin $status.missing) 'Mixed legacy team would be declared fully stock.'
    Assert ('signing-policy.json' -cnotin @($status.Values | ForEach-Object { $_ })) 'Read a team policy as template data.'

    $state = @{main=$head;treeWrites=0;commits=0;ref=$null;pull=$null;branchTree='b'*40;lostRefReply=$true;lostPullReply=$true;expected='signing-policy.json,SigningProgress.ps1,SigningQueue.ps1'}
    Assert ((New-WorkerTemplateProposal $checkout $repo $head) -ceq "https://github.com/$repo/pull/7") 'Missing canonical private PR link.'
    Assert ((New-WorkerTemplateProposal $checkout $repo $head) -ceq "https://github.com/$repo/pull/7" -and $state.commits -eq 1) 'Retry created another branch or PR.'
    $state.branchTree = 'd'*40
    Expect-Error { New-WorkerTemplateProposal $checkout $repo $head } 'branch was edited'
    $state.main = 'e'*40
    $writes = $state.treeWrites
    Expect-Error { New-WorkerTemplateProposal $checkout $repo $head } 'revision changed'
    Assert ($writes -eq $state.treeWrites -and (Test-Git @('rev-parse','HEAD')) -ceq $head) 'Stale proposal wrote a tree or changed the working branch.'
    [IO.File]::WriteAllText("$checkout/SigningProgress.ps1", '# private module')
    $null = Test-Git @('add','SigningProgress.ps1')
    $null = Test-Git @('commit','-m','Private module')
    $null = Test-Git @('rm','SigningProgress.ps1')
    $null = Test-Git @('commit','-m','Retire module')
    $head = Test-Git @('rev-parse','HEAD')
    $status = Get-WorkerTemplateStatus $checkout $repo $head
    Assert ('SigningProgress.ps1' -cin $status.customized -and !$status.missing.Count) 'Reintroduced a previously deleted module.'
    $linkId = [string](Test-Git @('rev-parse',"${head}:SigningQueue.ps1"))
    $null = Test-Git @('update-index','--cacheinfo',"120000,$linkId,SigningQueue.ps1")
    $treeWithLink = Test-Git @('write-tree')
    $linkHead = Test-Git @('commit-tree',$treeWithLink,'-p',$head,'-m','Team-owned symbolic link')
    $status = Get-WorkerTemplateStatus $checkout $repo $linkHead
    Assert ('SigningQueue.ps1' -cin $status.customized -and !$status.outdated.Count) 'Classified a symlink to a known blob as an upgradable script.'
    # Preserve the original bytes on both sides of each added field, including CRLF, BOM, comments,
    # escape spelling, project order, a huge integer, empty objects, explicit nulls, and a missing final newline.
    $firstProject = '{"repository":"équipe/工具", "private":1.230000000000000000000000001}'
    $legacyProject = '{"sourceTokenSecret":null,"arbitrary":' + ('9' * 700) + '}'
    $eol = "`r`n"
    $policyText = [char]0xfeff + ' /* {"renewalReminder":{"beforeExpiryDays":12}} */ {' + $eol +
        '  "unknown\u0056alue"  : /* keep */ "family 🐾",' + $eol +
        '  "renewal\u0052eminder" : /* before brace */ {' + $eol + '    "afterMonths" : 8, // keep threshold' + $eol + '  },' + $eol + '}'
    $projectsText = "/* $firstProject */ [${eol}  $firstProject, // { }${eol}  $legacyProject, /* {} */ {},]"
    [IO.File]::WriteAllText("$checkout/signing-host.json", '{}')
    [IO.File]::WriteAllText("$checkout/signing-policy.json", $policyText)
    [IO.File]::WriteAllText("$checkout/signing-projects.json", $projectsText)
    $null = Test-Git @('add','-A')
    $null = Test-Git @('commit','-m','Fixture settings with layout, Unicode and comments')
    $settingsHead = Test-Git @('rev-parse','HEAD')
    $migration = Get-WorkerSettingsChanges $checkout $settingsHead
    $expectedPolicy = $policyText.Replace('/* before brace */ {', '/* before brace */ {' + $eol + '    "beforeExpiryDays": 75,')
    $field = '"sourceTokenSecret": "SIGNING_SOURCE_READ_TOKEN"'
    $expectedProjects = $projectsText.Replace("  $firstProject", "  {" + $field + ',' + $firstProject.Substring(1)).Replace('/* {} */ {}', '/* {} */ {' + $field + '}')
    Assert ($migration.Count -eq 2 -and $migration['signing-policy.json'] -ceq $expectedPolicy -and
        $migration['signing-projects.json'] -ceq $expectedProjects) 'Default migration rewrote independent bytes or inferred a host value.'
    foreach ($path in $migration.Keys) { [IO.File]::WriteAllText((Join-Path $checkout $path),$migration[$path]) }
    Assert ((Get-WorkerSettingsChanges $checkout $settingsHead)['signing-projects.json'] -ceq $expectedProjects) 'Migration depended on worktree data.'
    $null = Test-Git @('commit','-am','Adopt additive default settings')
    Assert ((Get-WorkerSettingsChanges $checkout (Test-Git @('rev-parse','HEAD'))).Count -eq 0) 'Repeated migration proposed extra edits.'
    foreach ($bad in '{"x":{"a":1,"a":2}}','{"renewalReminder":{"AfterMonths":24}}','{"RenewalReminder":{}}','{invalid JSON}') {
        [IO.File]::WriteAllText("$checkout/signing-policy.json", $bad)
        $null = Test-Git @('commit','-am','Ambiguous fixture policy')
        Expect-Error { Get-WorkerSettingsChanges $checkout (Test-Git @('rev-parse','HEAD')) } 'Could not add missing default settings'
    }
    Write-Host 'Worker template classification, private adaptations, safe proposals and interrupted retries passed.'
} finally {
    if ($tmp.Parent.FullName -ine [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetTempPath()) -or !$tmp.Name.StartsWith('signbouncer-template-')) { throw 'Unexpected fixture directory.' }
    Remove-Item -LiteralPath $tmp.FullName -Recurse -Force
}
