#Requires -Version 7.6
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9-]+/[A-Za-z0-9_.-]+$')][string]$SourceRepository,
    [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9-]+/[A-Za-z0-9_.-]+$')][string]$CoordinatorRepository,
    [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9_.-]+$')][string]$ClientId,
    [Parameter(Mandatory)][string]$CertificatePath,
    [ValidatePattern('^[A-Za-z0-9-]+$')][string]$Reviewer,
    [string]$AppKeyPath,
    [switch]$VerifyOnly
)
$ErrorActionPreference = 'Stop'
# Secret values use stdin. Keep GitHub CLI diagnostics and debug traces out of setup output.
$cli = (Get-Command gh.exe -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
$signed = Get-AuthenticodeSignature -LiteralPath $cli
if ($signed.Status -ne 'Valid' -or $signed.SignerCertificate.Subject -notmatch 'O="GitHub, Inc\."') {
    throw 'Install the Windows GitHub CLI from https://cli.github.com/ and reopen PowerShell.'
}
function Invoke-GitHub([string[]]$Arguments, [string]$InputText, [switch]$AllowMissing) {
    $info = [Diagnostics.ProcessStartInfo]::new($cli)
    $info.UseShellExecute = $false
    $info.RedirectStandardInput = $info.RedirectStandardOutput = $info.RedirectStandardError = $true
    $info.StandardInputEncoding = [Text.UTF8Encoding]::new($false)
    $info.Environment['GH_HOST'] = 'github.com'
    $info.Environment['GH_PROMPT_DISABLED'] = '1'
    $null = $info.Environment.Remove('GH_DEBUG')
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
            $reason = if ($details -match 'HTTP \d{3}') { $Matches[0] } else { "exit $($process.ExitCode)" }
            throw "GitHub CLI $($Arguments[0]) failed ($reason). Check gh auth status and your repository permissions."
        }
        $output.GetAwaiter().GetResult().Trim()
    } finally { $process.Dispose() }
}
function Get-Resource([string]$Path, [switch]$AllowMissing) {
    $json = Invoke-GitHub @('api', $Path) -AllowMissing:$AllowMissing
    if ($json) { $json | ConvertFrom-Json }
}
function Test-DispatchKey([string]$Pem) {
    function ConvertTo-UrlBase64([byte[]]$Bytes) {
        [Convert]::ToBase64String($Bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
    }
    $rsa = [Security.Cryptography.RSA]::Create()
    $handler = [Net.Http.HttpClientHandler]::new()
    $handler.AllowAutoRedirect = $false
    $http = [Net.Http.HttpClient]::new($handler)
    try {
        $rsa.ImportFromPem($Pem)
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
            if ($installation.suspended_at -or $installation.permissions.actions -ne 'write' -or $installation.permissions.contents -notin 'read','write') {
                throw 'The App installation must be active and have Actions write and Contents read on the coordinator.'
            }
        } finally { $response.Dispose() }
    } finally { $http.Dispose(); $rsa.Dispose() }
}
$source = Get-Resource "repos/$SourceRepository"
if (!$source.permissions.admin) { throw "GitHub CLI needs an administrator login for $SourceRepository. Run gh auth status." }
if (!$Reviewer) { $Reviewer = (Get-Resource 'user').login }
$reviewerId = (Get-Resource "users/$Reviewer").id
$cert = [Security.Cryptography.X509Certificates.X509CertificateLoader]::LoadCertificateFromFile((Resolve-Path -LiteralPath $CertificatePath).Path)
try {
    $eku = $cert.Extensions | Where-Object { $_.Oid.Value -eq '2.5.29.37' }
    $publicKey = [Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPublicKey($cert)
    try {
        if (!$publicKey -or $publicKey.KeySize -lt 2048 -or '1.3.6.1.5.5.7.3.3' -notin @($eku.EnhancedKeyUsages.Value)) {
            throw 'Choose the public certificate for the RSA code-signing key on the hardware token.'
        }
    } finally { if ($publicKey) { $publicKey.Dispose() } }
    $certificateData = [Convert]::ToBase64String($cert.RawData)
    Write-Host "Public code-signing certificate SHA-256 $($cert.GetCertHashString([Security.Cryptography.HashAlgorithmName]::SHA256))"
} finally { $cert.Dispose() }

$keyText = $null
try {
    if ($AppKeyPath) {
        $pemFile = Get-Item -LiteralPath $AppKeyPath
        if ($pemFile.Extension -ine '.pem' -or $pemFile.Length -gt 65536) { throw 'Select the downloaded GitHub App PEM file.' }
        $keyText = [IO.File]::ReadAllText($pemFile.FullName)
        Test-DispatchKey $keyText
    }
    $path = "repos/$SourceRepository/environments/signing"
    $environment = Get-Resource $path -AllowMissing
    if (!$environment -or (!$environment.protection_rules -and !$environment.deployment_branch_policy)) {
        if ($VerifyOnly) { throw 'Create the signing environment by running setup without -VerifyOnly.' }
        $configuration = @{
            reviewers = @(@{ type = 'User'; id = $reviewerId })
            prevent_self_review = $false
            can_admins_bypass = $false
            deployment_branch_policy = @{ protected_branches = $false; custom_branch_policies = $true }
        } | ConvertTo-Json -Depth 5
        $null = Invoke-GitHub @('api','--method','PUT',$path,'--input','-') $configuration
        $environment = Get-Resource $path
    }
    $approval = $environment.protection_rules | Where-Object type -eq 'required_reviewers'
    if (!$environment.deployment_branch_policy.custom_branch_policies -or $reviewerId -notin @($approval.reviewers.reviewer.id) -or $approval.prevent_self_review) {
        throw "In $SourceRepository → Settings → Environments → signing, enable selected branches/tags and add $Reviewer as a required reviewer. Permit their own releases if they start them."
    }
    $refs = @( (Get-Resource "$path/deployment-branch-policies").branch_policies )
    $expected = @(@{type='branch';name='main'}, @{type='tag';name='v*.*.*'})
    foreach ($ref in $refs) {
        if (!(($ref.type -ceq 'branch' -and $ref.name -ceq 'main') -or ($ref.type -ceq 'tag' -and $ref.name -ceq 'v*.*.*'))) {
            throw "The signing environment also permits $($ref.type) $($ref.name). Review its deployment rules before storing credentials."
        }
    }
    foreach ($rule in $expected) {
        if (!($refs | Where-Object { $_.name -ceq $rule.name -and $_.type -ceq $rule.type })) {
            if ($VerifyOnly) { throw "The signing environment is missing the $($rule.type) $($rule.name) rule." }
            $null = Invoke-GitHub @('api','--method','POST',"$path/deployment-branch-policies",'--input','-') ($rule | ConvertTo-Json -Compress)
        }
    }
    $repoArgs = @('--repo',$SourceRepository)
    $envArgs = $repoArgs + @('--env','signing')
    if (!$VerifyOnly) {
        $null = Invoke-GitHub (@('secret','set','SIGNING_CERTIFICATE_BASE64') + $repoArgs) $certificateData
        $null = Invoke-GitHub (@('secret','set','SIGNING_REPOSITORY') + $envArgs) $CoordinatorRepository
        $null = Invoke-GitHub (@('variable','set','SIGNING_APP_CLIENT_ID','--body',$ClientId) + $envArgs)
        if ($keyText) { $null = Invoke-GitHub (@('secret','set','SIGNING_APP_PRIVATE_KEY') + $envArgs) $keyText }
    }
    foreach ($setting in "repos/$SourceRepository/actions/secrets/SIGNING_CERTIFICATE_BASE64","$path/secrets/SIGNING_REPOSITORY","$path/variables/SIGNING_APP_CLIENT_ID") {
        if (!(Get-Resource $setting -AllowMissing)) { throw "Missing source setting $setting. Run configuration first." }
    }
    if (!(Get-Resource "$path/secrets/SIGNING_APP_PRIVATE_KEY" -AllowMissing)) {
        $message = 'The environment and public certificate are configured. Run this command with -AppKeyPath on the computer holding the App PEM to enable release signing.'
        if ($VerifyOnly) { throw $message }
        Write-Warning $message
    } else {
        Write-Host "GitHub confirmed the signing gate, settings and App secret for $SourceRepository. A rehearsal exercises the stored credentials."
    }
} finally { $keyText = $null }
