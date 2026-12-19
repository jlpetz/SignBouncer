#Requires -Version 7.6
# Secret values use stdin. Keep GitHub CLI diagnostics and debug traces out of setup output.
function Get-SetupGitHubCli {
    $cli = (Get-Command gh.exe -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    $signed = Get-AuthenticodeSignature -LiteralPath $cli
    if ($signed.Status -ne 'Valid' -or $signed.SignerCertificate.Subject -notmatch 'O="GitHub, Inc\."') {
        throw 'Install the Windows GitHub CLI from https://cli.github.com/ and reopen PowerShell.'
    }
    return $cli
}

function Invoke-GitHub([string[]]$Arguments, [string]$InputText, [switch]$AllowMissing) {
    $info = [Diagnostics.ProcessStartInfo]::new($cli)
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardInput = $info.RedirectStandardOutput = $info.RedirectStandardError = $true
    $info.StandardInputEncoding = [Text.UTF8Encoding]::new($false)
    $info.Environment['GH_HOST'] = 'github.com'
    $info.Environment['GH_PROMPT_DISABLED'] = '1'
    foreach ($key in 'GH_DEBUG','GH_TOKEN','GITHUB_TOKEN','GH_ENTERPRISE_TOKEN','GITHUB_ENTERPRISE_TOKEN') { $null = $info.Environment.Remove($key) }
    foreach ($argValue in $Arguments) { $info.ArgumentList.Add($argValue) }
    $process = [Diagnostics.Process]::Start($info)
    try {
        $output = $process.StandardOutput.ReadToEndAsync()
        $diagnostic = $process.StandardError.ReadToEndAsync()
        if ($InputText) { $process.StandardInput.Write($InputText) }
        $process.StandardInput.Close()
        $process.WaitForExit()
        $details = $diagnostic.GetAwaiter().GetResult()
        if ($process.ExitCode) {
            if ($AllowMissing -and $details -match 'HTTP 404') { return }
            if ($Arguments[0] -ceq 'api' -and $Arguments[1] -ceq 'graphql' -and $InputText -cmatch '\bcreateCommitOnBranch\s*\(' -and
                $details -imatch 'changes must be made through a pull request|pull request (?:reviews? )?(?:is |are )?required|required status check .{0,160}(?:is expected|has not|must pass)|required approving review') {
                $failure = [InvalidOperationException]::new('GitHub requires a pull request or passing checks for this worker update.')
                $failure.Data['WorkerReviewRequired'] = $true
                throw $failure
            }
            $reason = if ($details -match 'HTTP \d{3}') { $Matches[0] } else { "exit $($process.ExitCode)" }
            if ($details -match 'HTTP (409|422)') { throw "GitHub declined this update ($reason). Refresh and review the current policy, permissions and branch rules before retrying." }
            throw "GitHub CLI $($Arguments[0]) failed ($reason). Check gh auth status and your repository permissions."
        }
        $output.GetAwaiter().GetResult().Trim()
    } finally { $process.Dispose() }
}
function Get-Resource([string]$Path, [switch]$AllowMissing) {
    $json = Invoke-GitHub @('api', $Path) -AllowMissing:$AllowMissing
    if ($json) { $json | ConvertFrom-Json }
}
function Test-DispatchInstallation($Installation) {
    $permissions = $Installation.permissions
    if ($Installation.suspended_at -or $permissions.actions -ne 'write' -or $permissions.contents -notin 'read','write') {
        throw 'The App installation must be active and have Actions write and Contents read on the coordinator.'
    }
    $extra = foreach ($grant in $permissions.PSObject.Properties) {
        if ($grant.Name -eq 'actions' -or $grant.Value -eq 'none' -or
            ($grant.Name -in 'contents','metadata' -and $grant.Value -eq 'read')) { continue }
        "$($grant.Name) $($grant.Value)"
    }
    if ($extra) {
        Write-Warning "The dispatch App grants more access than signing needs: $($extra -join ', '). Anyone holding this PEM can request those permissions. Set the App to Actions write and Contents read, then review its installation on the coordinator."
    } else {
        Write-Host 'Verified dispatch permissions: Actions write and Contents read.'
    }
    if ($Installation.repository_selection -eq 'all') {
        Write-Warning 'This App is installed on all repositories for its owner. Limit this installation to the intended private coordinator.'
    }
}

function Test-DispatchKey([string]$Pem, [string]$ClientId, [string]$CoordinatorRepository) {
    function ConvertTo-UrlBase64([byte[]]$Bytes) {
        [Convert]::ToBase64String($Bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
    }
    $rsa = [Security.Cryptography.RSA]::Create()
    $handler = [Net.Http.HttpClientHandler]::new()
    $handler.AllowAutoRedirect = $false
    $http = [Net.Http.HttpClient]::new($handler)
    try {
        try { $rsa.ImportFromPem($Pem) } catch { throw 'Choose an unencrypted RSA private key PEM from your GitHub App settings.' }
        $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        $claims = @{ iat = $now - 60; exp = $now + 300; iss = $ClientId } | ConvertTo-Json -Compress
        $header = ConvertTo-UrlBase64 ([Text.Encoding]::UTF8.GetBytes('{"alg":"RS256","typ":"JWT"}'))
        $body = "$header.$(ConvertTo-UrlBase64 ([Text.Encoding]::UTF8.GetBytes($claims)))"
        $proof = $rsa.SignData([Text.Encoding]::ASCII.GetBytes($body), 'SHA256', [Security.Cryptography.RSASignaturePadding]::Pkcs1)
        $http.DefaultRequestHeaders.Authorization = [Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', "$body.$(ConvertTo-UrlBase64 $proof)")
        $http.DefaultRequestHeaders.UserAgent.ParseAdd('SignBouncer-Setup/1')
        $http.Timeout = [TimeSpan]::FromSeconds(25)
        $response = $http.GetAsync("https://api.github.com/repos/$CoordinatorRepository/installation").GetAwaiter().GetResult()
        try {
            if (!$response.IsSuccessStatusCode) { throw "GitHub did not confirm the App key, client ID and coordinator installation (HTTP $([int]$response.StatusCode))." }
            $installation = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult() | ConvertFrom-Json
            Test-DispatchInstallation $installation
        } finally { $response.Dispose() }
    } finally { $http.Dispose(); $rsa.Dispose() }
}

function Get-SetupBranchRules([string]$Path) {
    for ($page = 1; ; $page++) {
        $response = Get-Resource "$Path/deployment-branch-policies?per_page=100&page=$page"
        $list = @($response.branch_policies | Where-Object { $_ })
        $list
        if ($list.Count -lt 100) { break }
    }
}
