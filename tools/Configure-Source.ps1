#Requires -Version 7.6
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9-]+/[A-Za-z0-9_.-]+$')][string]$SourceRepository,
    [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9-]+/[A-Za-z0-9_.-]+$')][string]$CoordinatorRepository,
    [ValidatePattern('^[A-Za-z0-9_.-]+$')][string]$ClientId,
    [string]$CertificatePath,
    [ValidatePattern('\A[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9][A-Za-z0-9_.-]*\z')][string]$CertificateRepository,
    [ValidatePattern('^[A-Za-z0-9-]+$')][string]$Reviewer,
    [string]$AppKeyPath,
    [switch]$VerifyOnly,
    [switch]$KeyOnly
)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/SetupGitHub.ps1"
$cli = Get-SetupGitHubCli
$source = Get-Resource "repos/$SourceRepository"
if ($source.full_name -cne $SourceRepository -or $source.private -ne $false) { throw 'Choose the exact owner/name of a public source repository.' }
if (!$source.permissions.admin) { throw "GitHub CLI needs an administrator login for $SourceRepository. Run gh auth status." }
# A different source owner may lack read access to the private coordinator. A visible public repository is never a signer.
# When the login cannot see the coordinator, the App's JWT verifies its installation there before the PEM is saved.
$visibleCoordinator = Get-Resource "repos/$CoordinatorRepository" -AllowMissing
if ($visibleCoordinator -and ($visibleCoordinator.private -ne $true -or $visibleCoordinator.full_name -cne $CoordinatorRepository)) {
    throw 'Select the canonical owner/name of the private coordinator.'
}
$path = "repos/$SourceRepository/environments/signing"
if ($KeyOnly) {
    if (!$AppKeyPath) { throw 'Select a GitHub App PEM to check the source key.' }
    # A first-time read-only check can inspect the App entered on the form.
    # Saving a key always binds it to the client ID stored in the source environment.
    if (!$VerifyOnly -or !$ClientId) {
        $saved = (Get-Resource "$path/variables/SIGNING_APP_CLIENT_ID" -AllowMissing).value
        if (!$saved -or ($ClientId -and $saved -cne $ClientId)) { throw 'Configure the signing environment and its GitHub App client ID before adding the PEM.' }
        $ClientId = $saved
    }
} elseif (!$ClientId -or (!$CertificatePath -and !$CertificateRepository) -or ($CertificatePath -and $CertificateRepository)) {
    throw 'Enter the GitHub App client ID and choose one source for the certificate (published queue repository or public certificate file).'
}
if ($Reviewer -or !$KeyOnly) {
    if (!$Reviewer) { $Reviewer = (Get-Resource 'user').login }
    $reviewerId = (Get-Resource "users/$Reviewer").id
}
if (!$KeyOnly -and $CertificateRepository) {
    . "$PSScriptRoot/../template/source/SigningEnvironment.ps1"
    $publication = Get-PublishedSigningCertificate $CertificateRepository
    $publicLeaf = ConvertFrom-ReleaseCertificate $publication.CertificateBase64 $publication.Sha256
    try { Write-Host "Public queue $($publication.QueueId) · certificate SHA-256 $($publicLeaf.GetCertHashString('SHA256'))" } finally { $publicLeaf.Dispose() }
    if ($visibleCoordinator) {
        $pinnedFile = Get-Resource "repos/$CoordinatorRepository/contents/signing-policy.json?ref=refs%2Fheads%2Fmain"
        if ($pinnedFile.type -cne 'file' -or $pinnedFile.path -cne 'signing-policy.json' -or $pinnedFile.encoding -cne 'base64') {
            throw 'Could not verify the selected private queue policy.'
        }
        $policy = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($pinnedFile.content)).TrimStart([char]0xFEFF) | ConvertFrom-Json
        if ($policy.certificateRepository -ine $CertificateRepository -or $policy.certificateQueueId -cne $publication.QueueId -or
            $policy.certificateSha256 -ine $publication.Sha256) { throw 'The public certificate repository does not match the selected private queue policy.' }
    }
} elseif (!$KeyOnly) {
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
}
$keyText = $null
try {
    if ($AppKeyPath) {
        $pemFile = Get-Item -LiteralPath $AppKeyPath
        if ($pemFile.Extension -ine '.pem' -or $pemFile.Length -gt 65536) { throw 'Select the downloaded GitHub App PEM file.' }
        $keyText = [IO.File]::ReadAllText($pemFile.FullName)
        Test-DispatchKey $keyText $ClientId $CoordinatorRepository
        if ($KeyOnly -and $VerifyOnly) { return }
    }
    $environment = Get-Resource $path -AllowMissing
    if (!$environment -or (!$environment.protection_rules -and !$environment.deployment_branch_policy)) {
        if ($VerifyOnly -or $KeyOnly) { throw 'Create the signing environment by running setup without -VerifyOnly.' }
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
    $reviewers = @($approval.reviewers | Where-Object { $_.reviewer.id })
    if (!$environment.deployment_branch_policy.custom_branch_policies -or !$reviewers.Count -or
        ($reviewerId -and !($reviewers | Where-Object { $_.type -ceq 'User' -and $_.reviewer.id -eq $reviewerId }))) {
        throw "In $SourceRepository → Settings → Environments → signing, enable selected branches/tags and configure the intended required reviewer."
    }
    $refs = @(Get-SetupBranchRules $path)
    $expected = @(@{type='branch';name='main'}, @{type='tag';name='v*.*.*'})
    foreach ($ref in $refs) {
        if (!(($ref.type -ceq 'branch' -and $ref.name -ceq 'main') -or ($ref.type -ceq 'tag' -and $ref.name -ceq 'v*.*.*'))) {
            throw "The signing environment also permits $($ref.type) $($ref.name). Review its deployment rules before storing credentials."
        }
    }
    foreach ($rule in $expected) {
        if (!($refs | Where-Object { $_.name -ceq $rule.name -and $_.type -ceq $rule.type })) {
            if ($VerifyOnly -or $KeyOnly) { throw "The signing environment is missing the $($rule.type) $($rule.name) rule." }
            $null = Invoke-GitHub @('api','--method','POST',"$path/deployment-branch-policies",'--input','-') ($rule | ConvertTo-Json -Compress)
        }
    }
    $repoArgs = @('--repo',$SourceRepository)
    $envArgs = $repoArgs + @('--env','signing')
    if (!$VerifyOnly -and !$KeyOnly) {
        if ($CertificateRepository) {
            $null = Invoke-GitHub (@('variable','set','SIGNING_CERTIFICATE_REPOSITORY','--body',$CertificateRepository) + $repoArgs)
        } else {
            if ((Get-Resource "repos/$SourceRepository/actions/variables/SIGNING_CERTIFICATE_REPOSITORY" -AllowMissing).value) {
                throw 'This project takes its certificate from the queue. Use its public certificate repository when configuring the project.'
            }
            $null = Invoke-GitHub (@('secret','set','SIGNING_CERTIFICATE_BASE64') + $repoArgs) $certificateData
        }
        $null = Invoke-GitHub (@('secret','set','SIGNING_REPOSITORY') + $envArgs) $CoordinatorRepository
        $null = Invoke-GitHub (@('variable','set','SIGNING_APP_CLIENT_ID','--body',$ClientId) + $envArgs)
    }
    $savedRepo = (Get-Resource "repos/$SourceRepository/actions/variables/SIGNING_CERTIFICATE_REPOSITORY" -AllowMissing).value
    if ($CertificateRepository -and $savedRepo -cne $CertificateRepository) { throw 'GitHub did not confirm the selected queue certificate repository.' }
    if (!$savedRepo -and !(Get-Resource "repos/$SourceRepository/actions/secrets/SIGNING_CERTIFICATE_BASE64" -AllowMissing)) {
        throw 'Missing the public signing certificate or queue certificate repository.'
    }
    foreach ($setting in "$path/secrets/SIGNING_REPOSITORY","$path/variables/SIGNING_APP_CLIENT_ID") {
        if (!(Get-Resource $setting -AllowMissing)) { throw "Missing source setting $setting. Run configuration first." }
    }
    if (!$VerifyOnly -and $keyText) { $null = Invoke-GitHub (@('secret','set','SIGNING_APP_PRIVATE_KEY') + $envArgs) $keyText }
    if (!(Get-Resource "$path/secrets/SIGNING_APP_PRIVATE_KEY" -AllowMissing)) {
        $message = 'The environment and public certificate are configured. Run this command with -AppKeyPath on the computer holding the App PEM to enable release signing.'
        if ($VerifyOnly -or $KeyOnly -or $keyText) { throw $message }
        Write-Warning $message
    } else {
        Write-Host "GitHub confirmed the signing gate, settings and App secret for $SourceRepository. A rehearsal exercises the stored credentials."
    }
} finally { $keyText = $null }
