#Requires -Version 7.6
# All arguments from the desktop arrive over stdin. Only the checked GitHub CLI receives secret material.
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/SetupGitHub.ps1"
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
    $out = & git -C $Directory @Arguments 2>$null
    if ($LASTEXITCODE) { throw "Git $($Arguments[0]) failed in $Directory. Check your git identity, github.com credentials, branch protection and any pending changes." }
    ($out -join [Environment]::NewLine).Trim()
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
        if ([IO.Path]::Exists($entry.FullName) -and [IO.File]::GetAttributes($entry.FullName) -band [IO.FileAttributes]::ReparsePoint) {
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

function Write-SetupPolicy([string]$Path, [array]$Projects) {
    [IO.File]::WriteAllText($Path, ((ConvertTo-Json -InputObject $Projects -Depth 6) + [Environment]::NewLine))
    $null = Get-SigningProjects $Path
}

function Assert-SetupProject($Form) {
    $project = Get-SetupProjectFiles $Form
    $testFile = [IO.Path]::GetTempFileName()
    try { Write-SetupPolicy $testFile @($project) } finally { [IO.File]::Delete($testFile) }
}

function Add-SetupPolicyProject([string]$Path, $Form) {
    $projects = @(Get-SigningProjects $Path)
    $new = Get-SetupProjectFiles $Form
    $current = $projects | Where-Object repository -IEQ $Form.project
    if ($current) {
        if ($current.repository -cne $new.repository -or $current.workflow -cne $new.workflow -or $current.environment -cne $new.environment -or
            ($current.sourceTokenSecret ?? 'SIGNING_SOURCE_READ_TOKEN') -cne $new.sourceTokenSecret -or
            ($current.batches.app -join ',') -cne ($new.batches.app -join ',') -or ($current.batches.setup -join ',') -cne ($new.batches.setup -join ',')) {
            throw 'This project already has a different private policy. Review the existing entry before changing its approved files, workflow or reader.'
        }
        return $false
    }
    Write-SetupPolicy $Path @($projects + $new)
    return $true
}

function Publish-SetupProject($Form) {
    $resource = "repos/$($Form.coordinator)/contents/signing-projects.json"
    $file = Get-Resource "${resource}?ref=main"
    if ($file.type -cne 'file' -or $file.encoding -cne 'base64' -or $file.sha -cnotmatch '\A[0-9a-f]{40}\z' -or $file.size -gt 1MB) {
        throw 'Expected an ordinary tracked signing-projects.json policy on the private main branch.'
    }
    $temporary = [IO.Path]::GetTempFileName()
    try {
        [IO.File]::WriteAllBytes($temporary, [Convert]::FromBase64String($file.content))
        if (Add-SetupPolicyProject $temporary $Form) {
            # GitHub rejects the write if another maintainer changed this file after it was read.
            $body = @{message="Allow $($Form.project) release signing"; branch='main'; sha=$file.sha
                content=[Convert]::ToBase64String([IO.File]::ReadAllBytes($temporary))} | ConvertTo-Json -Compress
            $null = Invoke-GitHub @('api','--method','PUT',$resource,'--input','-') $body
        }
    } finally { [IO.File]::Delete($temporary) }
}

function Test-CoordinatorPolicy([string]$Directory, [string]$Name) {
    $hostPolicy = Get-SigningHost (Join-Path $Directory 'signing-host.json')
    $null = Get-SigningProjects (Join-Path $Directory 'signing-projects.json')
    if ($hostPolicy.Coordinator -cne $Name) { throw 'The checkout has a different configured coordinator. Review signing-host.json.' }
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
        if (!$existsLocally) { $null = Invoke-GitHub @('repo','clone',$name,$target) }
        $null = Get-CheckoutTarget $target $name
        if ((Invoke-SetupGit $target @('branch','--show-current')) -cne 'main' -or (Invoke-SetupGit $target @('status','--porcelain'))) {
            throw 'Select a clean private main checkout. Review any pending changes first.'
        }
        $null = Invoke-SetupGit $target @('fetch','origin','refs/heads/main:refs/remotes/origin/main')
        $head = Invoke-SetupGit $target @('rev-parse','HEAD')
        $tip = Invoke-SetupGit $target @('rev-parse','refs/remotes/origin/main')
        if ($head -cne $tip) {
            $base = Invoke-SetupGit $target @('merge-base','HEAD','refs/remotes/origin/main')
            if ($base -cne $head) { throw 'Private main contains unpublished changes. Review and push or resolve them in the checkout first.' }
            $null = Invoke-SetupGit $target @('merge','--ff-only','refs/remotes/origin/main')
        }
        Test-CoordinatorPolicy $target $name
        if ($AddProject) {
            Publish-SetupProject $Form
            $null = Invoke-SetupGit $target @('pull','--ff-only','origin','main')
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
            @{path="repos/$name/actions/secrets/SIGNING_CERTIFICATE_BASE64"; message='Select the public code-signing certificate and configure the source.'}
            @{path="$path/secrets/SIGNING_REPOSITORY"; message='Configure the private coordinator in the source signing environment.'}
            @{path="$path/variables/SIGNING_APP_CLIENT_ID"; message='Configure the GitHub App client ID.'}
            @{path="$path/secrets/SIGNING_APP_PRIVATE_KEY"; message='Authorize this project on the computer holding its GitHub App PEM.'}
        )) {
            if (!(Get-Resource $setting.path -AllowMissing)) { $problems += $setting.message }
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
    if (!$Form.sourceTokenSecret) { $Form.sourceTokenSecret = 'SIGNING_SOURCE_READ_TOKEN' }
    if ($Form.sourceTokenSecret -cnotmatch '\ASIGNING_SOURCE_READ_TOKEN(?:_[A-Z0-9_]+)?\z') { throw 'Choose a SIGNING_SOURCE_READ_TOKEN secret name.' }
    switch -CaseSensitive ($Form.action) {
        check { Get-ProjectSetupStatus $Form }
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

function Set-ProjectSource($Form, [switch]$KeyOnly) {
    $options = @{ SourceRepository = $Form.project; CoordinatorRepository = $Form.coordinator; KeyOnly = $KeyOnly }
    foreach ($name in 'appKeyPath','clientId','certificatePath','reviewer') {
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
