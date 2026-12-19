#requires -Version 7.6
# Read a project's fixed GitHub API endpoints only after selecting it from the trusted private policy.
. "$PSScriptRoot/SigningProjects.ps1"
. "$PSScriptRoot/LiveSourceRun.ps1"
$sourceProject = Get-SigningProjects | Where-Object repository -CEQ $env:SOURCE_REPOSITORY
if (!$sourceProject) { throw 'The requested source repository is not in signing-projects.json.' }
$sourceRepository = $sourceProject.repository
$sourceApi = "https://api.github.com/repos/$sourceRepository"
$signingFormat = $env:SIGNING_FORMAT
if ($signingFormat -cne 'digest-v1') { throw 'Only the digest-v1 signing protocol is supported.' }

function Get-SourceData([string]$Resource, [switch]$ReportTokenExpiry, [switch]$Anonymous) {
    $headers = @{ Accept = 'application/vnd.github+json'; 'X-GitHub-Api-Version' = '2026-03-10'; 'Cache-Control' = 'no-cache' }
    $options = @{}
    if (!$Anonymous -and $Resource.StartsWith('actions/') -and $env:SIGNING_SOURCE_READ_TOKEN) {
        $headers.Authorization = "Bearer $env:SIGNING_SOURCE_READ_TOKEN"
        if ($ReportTokenExpiry) { $options.ResponseHeadersVariable = 'responseHeaders' }
    }
    try {
        Invoke-RestMethod -Uri "$sourceApi/$Resource" -Headers $headers -MaximumRedirection 0 -ConnectionTimeoutSeconds 15 -OperationTimeoutSeconds 30 @options
    } catch [Microsoft.PowerShell.Commands.HttpResponseException] {
        if ($headers.ContainsKey('Authorization') -and $_.Exception.Response.StatusCode -eq 401) {
            throw ('GitHub rejected SIGNING_SOURCE_READ_TOKEN (HTTP 401 Bad credentials). ' +
                'Ask the token owner to renew it at https://github.com/settings/personal-access-tokens and update its configured secret on the private coordinator.')
        }
        throw
    }
    if ($options.ContainsKey('ResponseHeadersVariable')) {
        . "$PSScriptRoot/SourceTokenExpiry.ps1"
        $status = Get-SourceTokenExpiryStatus -Headers $responseHeaders
        $guide = "https://github.com/$env:GITHUB_REPOSITORY/blob/main/README.md#renew-the-source-reader"
        if ($env:GITHUB_STEP_SUMMARY) { "$($status.Message) [Renewal steps]($guide)" >> $env:GITHUB_STEP_SUMMARY }
        if ($status.Warn -or $status.State -eq 'Unknown') { Write-Host "::warning title=signing-access::$($status.Message) $guide" }
    }
}

function Assert-RequestTime([long]$Deadline) {
    if ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() -ge $Deadline) {
        throw 'This signing request expired. Re-run the public bridge job for a fresh request.'
    }
}

function Get-BatchNames([string]$Batch) {
    if ($Batch -cnotin $sourceProject.batches.Keys) { throw "The requested batch is not approved for $sourceRepository." }
    $sourceProject.batches[$Batch]
}

function Get-HardwareInputNames([string]$Batch) {
    foreach ($name in (Get-BatchNames $Batch)) {
        "$name.dig"
    }
}

function Read-CoordinatorPolicyToken {
    $token = $env:COORDINATOR_POLICY_TOKEN
    [Environment]::SetEnvironmentVariable('COORDINATOR_POLICY_TOKEN', $null)
    if ([string]::IsNullOrWhiteSpace($token)) { throw 'The signing job is missing its private coordinator policy reader.' }
    return ConvertTo-SecureString $token -AsPlainText -Force
}

function Read-LiveSigningPolicy([ValidateSet('signing-projects.json','signing-policy.json')][string]$Name) {
    # The workflow checkout is pinned at dispatch. Only data from the private coordinator's current main can renew its authorization.
    $coordinator = $env:GITHUB_REPOSITORY
    if ($coordinator -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9][A-Za-z0-9_.-]*\z' -or !$coordinatorPolicyToken) {
        throw 'The signing job is missing its private coordinator identity or policy reader.'
    }
    $headers = @{ Accept = 'application/vnd.github+json'; 'X-GitHub-Api-Version' = '2026-03-10'; 'Cache-Control' = 'no-cache' }
    try {
        $url = "https://api.github.com/repos/$coordinator/contents/${Name}?ref=refs%2Fheads%2Fmain"
        $file = Invoke-RestMethod -Uri $url -Headers $headers -Authentication Bearer -Token $coordinatorPolicyToken -MaximumRedirection 0 `
            -ConnectionTimeoutSeconds 15 -OperationTimeoutSeconds 30 -ErrorAction Stop
        if ($file.type -cne 'file' -or $file.path -cne $Name -or $file.encoding -cne 'base64' -or
            $file.sha -cnotmatch '\A[0-9a-f]{40}\z' -or $file.size -lt 2 -or $file.size -gt 1MB) { throw 'Invalid policy file.' }
        $bytes = [Convert]::FromBase64String($file.content)
        if ($bytes.Length -ne $file.size) { throw 'Incomplete policy file.' }
        return [Text.UTF8Encoding]::new($false, $true).GetString($bytes).TrimStart([char]0xFEFF)
    } catch { throw "Could not verify $Name on private coordinator main. Signing has stopped." }
}

function Assert-LiveSigningCertificate([string]$ExpectedSha256) {
    $active = (Read-LiveSigningPolicy 'signing-policy.json' | ConvertFrom-Json -AsHashtable -ErrorAction Stop).certificateSha256
    if ($ExpectedSha256 -cnotmatch '\A[0-9A-Fa-f]{64}\z' -or $active -isnot [string] -or $active -ine $ExpectedSha256) {
        throw 'The active queue certificate differs from the certificate for this build. Prepare fresh signing inputs under the current queue certificate.'
    }
}

function Assert-LiveSigningProject([string]$Batch) {
    $current = ConvertFrom-SigningProjectPolicy -Json (Read-LiveSigningPolicy 'signing-projects.json') | Where-Object repository -CEQ $sourceRepository
    if (!$current) { throw 'This project is no longer authorized on private coordinator main.' }
    $names = @(Get-BatchNames $Batch)
    if ($current.workflow -cne $sourceProject.workflow -or $current.environment -cne $sourceProject.environment -or
        ($current.sourceTokenSecret ?? 'SIGNING_SOURCE_READ_TOKEN') -cne ($sourceProject.sourceTokenSecret ?? 'SIGNING_SOURCE_READ_TOKEN') -or
        $Batch -cnotin $current.batches.Keys -or $current.batches[$Batch].Count -ne $names.Count -or
        ($names | Where-Object { $_ -cnotin $current.batches[$Batch] })) {
        throw 'The project authorization changed for this signing batch. Start a new request under the current policy.'
    }
}

function Assert-OperatorSelection([switch]$WaitForBridge) {
    if ($env:SIGNBOUNCER_REVIEW_SESSION) {
        . "$PSScriptRoot/SigningAdmission.ps1"
        Assert-HardwareRoundAdmission -Wait:$WaitForBridge
        return
    }
    if ($env:SOURCE_RUN -cnotmatch '\A[1-9][0-9]{0,18}\z' -or $env:SIGNING_SELECTED_RUN -cne $env:SOURCE_RUN -or
        $env:SOURCE_ATTEMPT -cnotmatch '\A[1-9][0-9]{0,8}\z' -or $env:SIGNING_SELECTED_ATTEMPT -cne $env:SOURCE_ATTEMPT -or
        $env:SIGNING_SELECTED_REPOSITORY -cne $sourceRepository) {
        throw 'The signing console has not selected this repository, release run and attempt on this PC.'
    }
}

function Confirm-LiveRequest {
    Assert-OperatorSelection
    Assert-RequestTime $env:REQUEST_DEADLINE
    if ($env:SIGNBOUNCER_SOURCE_CHECK) {
        if ($env:SIGNBOUNCER_SOURCE_CHECK -cne '1' -or !$env:SIGNBOUNCER_REVIEW_SESSION) {
            throw 'The signing job has an invalid controller source-check session.'
        }
        . "$PSScriptRoot/SigningAdmission.ps1"
        $verdict = Request-ControllerSourceCheck
        if ($verdict -isnot [string]) { throw 'Invalid source-check reply from the signing controller.' }
        switch -CaseSensitive ($verdict) {
            'verified' { Assert-RequestTime $env:REQUEST_DEADLINE; return }
            'anonymous' { Write-Warning 'The signing controller has no usable GitHub CLI login. Rechecking this public source anonymously.' }
            default { throw 'The signing controller did not confirm this source check.' }
        }
    } else {
        Write-Warning 'This launcher uses standalone public source checks. Rechecking anonymously.'
    }
    $run = Get-ActiveSourceRun $env:SOURCE_RUN $env:SOURCE_ATTEMPT -ReadData { param($resource) Get-SourceData $resource -Anonymous }
    if ($run.head_sha -cne $env:SOURCE_SHA) { throw 'The public release commit changed.' }
    if ($run.head_branch -cne $env:SOURCE_REF -or [string]$run.run_number -cne $env:SOURCE_RUN_NUMBER) { throw 'The public release identity changed.' }
    if ($env:SIGNBOUNCER_SOURCE_CHECK) { Assert-HardwareRoundAdmission -CheckStop }
    else { Assert-OperatorSelection }
    Assert-RequestTime $env:REQUEST_DEADLINE
}
