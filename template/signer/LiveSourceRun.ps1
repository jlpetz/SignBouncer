#Requires -Version 7.6
function Stop-LiveSourceCheck([string]$Message) {
    # The controller exposes only these vetted messages in Trace. CLI diagnostics and response bodies stay private.
    $failure = [InvalidOperationException]::new($Message)
    $failure.Data['SignBouncerSourceDiagnostic'] = $Message
    throw $failure
}

# Both hosted intake and the local controller validate the same live GitHub evidence.
function Get-ActiveSourceRun([string]$SourceRun, [string]$SourceAttempt, $Project = $sourceProject,
    [scriptblock]$ReadData = { param($resource) Get-SourceData $resource }, $ExpectedItem) {
    if ($SourceRun -cnotmatch '\A[1-9][0-9]{0,18}\z' -or $SourceAttempt -cnotmatch '\A[1-9][0-9]{0,18}\z') {
        Stop-LiveSourceCheck 'Invalid public run ID or attempt.'
    }
    $run = & $ReadData "actions/runs/$SourceRun"
    if ([string]$run.id -cne $SourceRun -or [string]$run.run_attempt -cne $SourceAttempt -or $run.status -isnot [string] -or $run.status -cne 'in_progress' -or
        $run.repository.full_name -isnot [string] -or $run.repository.full_name -cne $Project.repository -or
        $run.head_repository.full_name -isnot [string] -or $run.head_repository.full_name -cne $Project.repository -or
        $run.repository.private -isnot [bool] -or $run.repository.private -or
        $run.head_repository.private -isnot [bool] -or $run.head_repository.private -or
        $run.path -isnot [string] -or $run.path -cne ".github/workflows/$($Project.workflow)" -or
        $run.head_branch -isnot [string] -or $run.event -isnot [string] -or $run.head_sha -isnot [string] -or $run.head_sha -cnotmatch '\A[0-9a-f]{40}\z') {
        Stop-LiveSourceCheck 'The public release workflow is no longer active at the requested attempt.'
    }
    if ($ExpectedItem -and ($run.head_sha -cne $ExpectedItem.Sha -or $run.head_branch -cne $ExpectedItem.Ref -or
            [string]$run.run_number -cne [string]$ExpectedItem.Number)) { Stop-LiveSourceCheck 'The selected public release identity changed.' }
    $tagPattern = '\Av(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-(?<pre>[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*))?(\+[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?\z'
    if ($run.event -ceq 'push' -and $run.head_branch -cmatch $tagPattern) {
        if ($Matches.pre -match '(^|\.)0[0-9]+(\.|$)') { Stop-LiveSourceCheck 'Numeric SemVer prerelease identifiers cannot contain leading zeroes.' }
        $tag = & $ReadData "git/ref/tags/$($run.head_branch)"
        if ($tag.ref -isnot [string] -or $tag.ref -cne "refs/tags/$($run.head_branch)") { Stop-LiveSourceCheck 'The exact release tag was not found.' }
        $target = $tag.object
        $visited = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        while ($target.type -is [string] -and $target.type -ceq 'tag') {
            if ($target.sha -isnot [string] -or $target.sha -cnotmatch '\A[0-9a-f]{40}\z' -or !$visited.Add($target.sha)) { Stop-LiveSourceCheck 'Invalid annotated tag object.' }
            $target = (& $ReadData "git/tags/$($target.sha)").object
        }
        if ($target.type -isnot [string] -or $target.type -cne 'commit' -or $target.sha -isnot [string] -or $target.sha -cne $run.head_sha) {
            Stop-LiveSourceCheck 'The release tag moved or names another commit.'
        }
    } elseif ($run.event -cne 'workflow_dispatch' -or $run.head_branch -cne 'main') {
        Stop-LiveSourceCheck 'Signing requires a version tag push or a manual rehearsal on main.'
    }
    # Main may have advanced while the operator was confirming files.
    $comparison = & $ReadData "compare/$($run.head_sha)...main?per_page=1"
    if ($comparison.status -isnot [string] -or $comparison.status -cnotin 'identical','ahead' -or
        $comparison.merge_base_commit.sha -isnot [string] -or $comparison.merge_base_commit.sha -cne $run.head_sha) {
        Stop-LiveSourceCheck 'The public release commit is not on main.'
    }
    $run
}

function Get-ControllerSourceCredential {
    # Search absolute PATH entries only. A checkout or portable application's cwd can contain executables.
    $cli = foreach ($dir in $env:PATH.Split([IO.Path]::PathSeparator)) {
        $dir = $dir.Trim('"')
        if (![IO.Path]::IsPathFullyQualified($dir)) { continue }
        $candidate = [IO.Path]::Combine($dir, 'gh.exe')
        if ([IO.File]::Exists($candidate)) { $candidate; break }
    }
    if (!$cli) { return }
    $info = [Diagnostics.ProcessStartInfo]::new($cli)
    $info.WorkingDirectory = [Environment]::SystemDirectory
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardInput = $info.RedirectStandardOutput = $info.RedirectStandardError = $true
    foreach ($name in 'GH_TOKEN','GITHUB_TOKEN','GH_ENTERPRISE_TOKEN','GITHUB_ENTERPRISE_TOKEN','GH_DEBUG') {
        $null = $info.Environment.Remove($name)
    }
    $info.Environment['GH_HOST'] = 'github.com'
    $info.Environment['GH_PROMPT_DISABLED'] = $info.Environment['GH_NO_UPDATE_NOTIFIER'] = '1'
    foreach ($argValue in 'auth','token','--hostname','github.com') { $info.ArgumentList.Add($argValue) }
    $process = [Diagnostics.Process]::Start($info)
    try {
        $process.StandardInput.Close()
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (!$process.WaitForExit(10000)) { $process.Kill($true); Stop-LiveSourceCheck 'The controller timed out reading its GitHub CLI login.' }
        if (!$stdout.Wait(1000) -or !$stderr.Wait(1000)) { Stop-LiveSourceCheck 'The GitHub CLI did not finish returning its login.' }
        if ($process.ExitCode) {
            if ($process.ExitCode -eq 4 -or $stderr.Result -match 'no oauth token found for github\.com|not logged (in|into)|please run: gh auth login') { return }
            Stop-LiveSourceCheck 'The controller could not read its GitHub CLI login. Check gh auth status on the signing PC.'
        }
        $value = $stdout.Result.Trim()
        if ($value -cnotmatch '\A[!-~]{1,8192}\z') { Stop-LiveSourceCheck 'GitHub CLI returned an invalid credential.' }
        # Keep plaintext out of PowerShell cmdlet parameter-binding logs.
        $secret = [Security.SecureString]::new()
        foreach ($c in $value.GetEnumerator()) { $secret.AppendChar($c) }
        $secret.MakeReadOnly()
        return $secret
    } finally { $process.Dispose() }
}

function Invoke-ControllerSourceCheck($Item) {
    $repo = $Item.Project.repository
    if ($repo -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9][A-Za-z0-9_.-]*\z' -or $repo -cne $Item.Repository -or
        $Item.Project.workflow -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9_.-]*\.ya?ml\z' -or
        $Item.Sha -cnotmatch '\A[0-9a-f]{40}\z' -or [string]$Item.Number -cnotmatch '\A[1-9][0-9]{0,18}\z' -or
        [string]$Item.RunId -cnotmatch '\A[1-9][0-9]{0,18}\z' -or [string]$Item.Attempt -cnotmatch '\A[1-9][0-9]{0,8}\z') {
        Stop-LiveSourceCheck 'Invalid controller selection for the live source check.'
    }
    $credential = $null
    try {
        $credential = Get-ControllerSourceCredential
        if (!$credential) { return @{status='anonymous'} }
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $headers = @{ Accept='application/vnd.github+json'; 'X-GitHub-Api-Version'='2026-03-10'; 'Cache-Control'='no-cache' }
        $read = {
            param([string]$resource)
            $seconds = 30 - [int][Math]::Ceiling($clock.Elapsed.TotalSeconds)
            if ($seconds -lt 1) { Stop-LiveSourceCheck 'The controller timed out checking the public source.' }
            $uri = "https://api.github.com/repos/$repo"
            if ($resource) { $uri += "/$resource" }
            $http = @{ Method='Get'; Uri=$uri; Headers=$headers; Authentication='Bearer'; Token=$credential; MaximumRedirection=0
                ConnectionTimeoutSeconds=[Math]::Min(10,$seconds); OperationTimeoutSeconds=$seconds; ErrorAction='Stop'; Verbose=$false; Debug=$false }
            Invoke-RestMethod @http
        }
        $source = & $read ''
        if ($source.full_name -isnot [string] -or $source.full_name -cne $repo -or $source.visibility -isnot [string] -or
            $source.visibility -cne 'public' -or $source.private -isnot [bool] -or $source.private) {
            Stop-LiveSourceCheck 'The selected source must still be the canonical public GitHub repository.'
        }
        $run = Get-ActiveSourceRun $Item.RunId $Item.Attempt $Item.Project $read $Item
        return @{status='verified'; ref=$run.head_branch; number=[long]$run.run_number}
    } catch [Microsoft.PowerShell.Commands.HttpResponseException] {
        $code = [int]$_.Exception.Response.StatusCode
        if ($code -eq 401) { return @{status='anonymous'} }
        Stop-LiveSourceCheck "GitHub declined the controller's public source check (HTTP $code)."
    } catch {
        if ($_.Exception.Data.Contains('SignBouncerSourceDiagnostic')) { throw }
        Stop-LiveSourceCheck 'The controller could not complete the GitHub source check. Check the connection and retry.'
    } finally { if ($credential) { $credential.Dispose() } }
}
