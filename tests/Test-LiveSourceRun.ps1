#Requires -Version 7.6
# Exercise the production credential handoff with a local CLI fixture. All GitHub replies are in memory.
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../template/signer/LiveSourceRun.ps1"
. "$PSScriptRoot/../template/signer/SigningQueue.ps1"
function Assert([bool]$Condition, [string]$Message) { if (!$Condition) { throw $Message } }
$fixture = [IO.Directory]::CreateTempSubdirectory('source-check-')
$previous = @{}
foreach ($key in 'PATH','GH_TOKEN','GITHUB_TOKEN','GH_ENTERPRISE_TOKEN','GITHUB_ENTERPRISE_TOKEN','GH_DEBUG','SOURCE_TEST_LOGIN') {
    $previous[$key] = [Environment]::GetEnvironmentVariable($key)
}
try {
    # The small Windows executable also proves that shell aliases, relative PATH entries and ambient tokens are unused.
    $cli = Join-Path $fixture.FullName 'gh.exe'
    $program = Join-Path $fixture.FullName 'fake.cs'
    @'
using System;
class FakeCli {
    static int Main(string[] args) {
        if (String.Join(" ", args) == "api --hostname github.com --method GET repos/example/release/actions/runs/742") {
            var failure = Environment.GetEnvironmentVariable("SOURCE_TEST_LOGIN");
            if (failure == "exit4") return 4;
            if (failure == "other") { Console.Error.WriteLine("network failure"); return 1; }
            Console.Error.WriteLine("gh: fixture error (HTTP " + failure + ")");
            return 1;
        }
        foreach (var key in new[] {"GH_DEBUG", "GH_TOKEN", "GITHUB_TOKEN", "GH_ENTERPRISE_TOKEN", "GITHUB_ENTERPRISE_TOKEN"})
            if (!String.IsNullOrEmpty(Environment.GetEnvironmentVariable(key))) return 90;
        if (String.Join(" ", args) != "auth token --hostname github.com" ||
            Environment.CurrentDirectory != Environment.SystemDirectory ||
            Environment.GetEnvironmentVariable("GH_PROMPT_DISABLED") != "1") return 91;
        switch (Environment.GetEnvironmentVariable("SOURCE_TEST_LOGIN")) {
        case "missing": Console.Error.Write("no oauth token found for github.com"); return 1;
        case "broken": Console.Error.Write("sensitive fixture diagnostic"); return 1;
        default: Console.WriteLine("offline-fixture-value"); return 0;
        }
    }
}
'@ | Set-Content -LiteralPath $program
    $compiler = Join-Path $env:SystemRoot 'Microsoft.NET/Framework64/v4.0.30319/csc.exe'
    & $compiler '/nologo' '/target:exe' "/out:$cli" $program
    if ($LASTEXITCODE) { throw 'Could not compile the offline CLI fixture.' }
    $env:PATH = '.;' + $fixture.FullName
    foreach ($key in 'GH_DEBUG','GH_TOKEN','GITHUB_TOKEN','GH_ENTERPRISE_TOKEN','GITHUB_ENTERPRISE_TOKEN') {
        [Environment]::SetEnvironmentVariable($key, 'should-be-removed')
    }
    $project = @{repository='example/release'; workflow='release.yml'}
    $sha = 'a' * 40
    $item = @{Project=$project; Repository=$project.repository; RunId=742; Attempt=2; Number=18; Ref='v1.2.3'; Sha=$sha}
    $calls = [Collections.Generic.List[string]]::new()
    function Invoke-RestMethod($Method,$Uri,$Headers,$Authentication,$Token,$MaximumRedirection,$ConnectionTimeoutSeconds,$OperationTimeoutSeconds,
        $ErrorAction,$Verbose,$Debug) {
        Assert ($Method -ceq 'Get' -and $MaximumRedirection -eq 0 -and $Authentication -ceq 'Bearer' -and
            $Token -is [Security.SecureString] -and (ConvertFrom-SecureString $Token -AsPlainText) -ceq 'offline-fixture-value' -and
            $ConnectionTimeoutSeconds -gt 0 -and $OperationTimeoutSeconds -gt 0 -and $Headers['Cache-Control'] -ceq 'no-cache') 'Invalid source read options.'
        $base = 'https://api.github.com/repos/example/release'
        Assert ($Uri.StartsWith($base, [StringComparison]::Ordinal)) 'Controller read outside the approved source.'
        $path = $Uri.Substring($base.Length)
        $calls.Add($path)
        if ($code) { throw [Microsoft.PowerShell.Commands.HttpResponseException]::new('sensitive fixture body', [Net.Http.HttpResponseMessage]::new($code)) }
        switch -CaseSensitive ($path) {
            '' { return @{full_name=$project.repository; private=$false; visibility = $(if ($scenario -ceq 'internal') { 'internal' } else { 'public' })} }
            '/actions/runs/742' {
                $repository = @{full_name=$project.repository; private=$scenario -ceq 'private-run'}
                return @{id=742;run_attempt=$(if ($scenario -ceq 'replaced') {3} else {2}); status=$(if ($scenario -ceq 'ended') {'completed'} else {'in_progress'})
                    repository=$repository; head_repository=$repository; run_number=18; head_sha=$sha; path='.github/workflows/release.yml'
                    event=$(if ($item.Ref -ceq 'main') {'workflow_dispatch'} else {'push'}); head_branch=$item.Ref}
            }
            '/git/ref/tags/v1.2.3' { return @{ref='refs/tags/v1.2.3'; object=@{type='tag'; sha='b'*40}} }
            ("/git/tags/" + ('b'*40)) {
                $target = @{type='commit'; sha=$(if ($scenario -ceq 'moved') {'c'*40} else {$sha})}
                if ($scenario -ceq 'malformed') { $target.type = @('commit') }
                return @{object=$target}
            }
            "/compare/$sha...main?per_page=1" { return @{status=$(if ($scenario -ceq 'diverged') {'diverged'} else {'ahead'}); merge_base_commit=@{sha=$sha}} }
            default { throw "Unexpected fixture URL: $path" }
        }
    }
    $env:SOURCE_TEST_LOGIN = 'working'
    $result = Invoke-ControllerSourceCheck $item
    Assert ($result.status -ceq 'verified' -and $result.ref -ceq $item.Ref -and $result.number -eq $item.Number -and $calls.Count -eq 5) 'Annotated release verification failed.'
    $item.Ref = 'main'
    $calls.Clear()
    Assert ((Invoke-ControllerSourceCheck $item).status -ceq 'verified' -and $calls.Count -eq 3) 'A rehearsal made an unnecessary tag read.'
    $item.Ref = 'v1.2.3'
    foreach ($scenario in 'internal','private-run','replaced','ended','moved','diverged','malformed') {
        $failure = $null
        try { $null = Invoke-ControllerSourceCheck $item } catch { $failure = $_.Exception.Data['SignBouncerSourceDiagnostic'] }
        Assert (![string]::IsNullOrEmpty($failure)) "A changed or nonpublic source passed verification: $scenario"
    }
    $scenario = ''
    foreach ($code in 401,403,404,429,503) {
        if ($code -eq 401) {
            Assert ((Invoke-ControllerSourceCheck $item).status -ceq 'anonymous') 'Expired login did not permit the explicit anonymous check.'
            continue
        }
        $failure = $null
        try { $null = Invoke-ControllerSourceCheck $item } catch { $failure = $_.Exception.Data['SignBouncerSourceDiagnostic'] }
        Assert ($failure -ceq "GitHub declined the controller's public source check (HTTP $code).") "Unexpected fallback or unsafe response detail for HTTP $code."
    }
    $code = 0
    $calls.Clear()
    $env:SOURCE_TEST_LOGIN='missing'
    Assert ((Invoke-ControllerSourceCheck $item).status -ceq 'anonymous' -and !$calls.Count) 'Missing login made a controller API request.'
    $env:SOURCE_TEST_LOGIN='broken'
    $failure = $null
    try { $null = Invoke-ControllerSourceCheck $item } catch { $failure = $_.Exception.Message }
    Assert ($failure -like '*check gh auth status*' -and $failure -notlike '*sensitive*' -and !$calls.Count) 'Unexpected fallback or raw CLI diagnostic on process failure.'

    # Only a recognized login outage keeps an already-dispatched round alive under anonymous rechecks.
    $PSNativeCommandUseErrorActionPreference = $true
    foreach ($case in '401','exit4','403','429','other','absent') {
        $env:SOURCE_TEST_LOGIN = $case
        if ($case -ceq 'absent') { $env:PATH = Join-Path $fixture.FullName 'no-cli' }
        $errorDetail = $null
        try { $null = Invoke-QueueGitHub 'repos/example/release/actions/runs/742' } catch { $errorDetail = $_.Exception }
        Assert ($null -ne $errorDetail) "Missing controller polling error for $case."
        Assert (($errorDetail.Data['SignBouncerLoginUnavailable'] -eq $true) -eq ($case -cin '401','exit4','absent')) "Incorrect controller login-outage classification: $case"
    }
    Write-Host 'Authenticated source verification, isolated CLI login, and fallback checks passed.'
} finally {
    foreach ($key in $previous.Keys) { [Environment]::SetEnvironmentVariable($key, $previous[$key]) }
    if ($fixture.Parent.FullName -ne [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetTempPath()) -or
        !$fixture.Name.StartsWith('source-check-')) { throw 'Unexpected test directory.' }
    Remove-Item -LiteralPath $fixture.FullName -Recurse -Force
}
# The mock CLI deliberately returns nonzero. Report the test result to the calling shell.
exit 0
