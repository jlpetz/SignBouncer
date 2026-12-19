#requires -Version 7.6
function Get-SigningHost([string]$Path = (Join-Path $PSScriptRoot 'signing-host.json')) {
    $config = Get-Content -Raw -LiteralPath $Path | ConvertFrom-Json -AsHashtable
    if ($config.coordinator -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9][A-Za-z0-9_.-]*\z' -or
        $config.runnerLabel -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9_-]{0,63}\z') { throw 'Invalid coordinator or runnerLabel in signing-host.json.' }
    $storage = $config.storageDirectory
    if ($storage -isnot [string] -or $storage -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9 _.-]{0,100}(?<![. ])\z' -or
        $storage -match '\A(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(\.|$)') {
        throw 'storageDirectory must be a local folder name below LocalAppData.'
    }
    [pscustomobject]@{ Coordinator = $config.coordinator; RunnerLabel = $config.runnerLabel
        Root = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) $storage }
}

function Assert-PrivateWorkerCoordinator([string]$Repository) {
    if ($Repository -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9][A-Za-z0-9_.-]*\z') { throw 'Invalid private coordinator name.' }
    $url = "https://api.github.com/repos/$Repository"
    $options = @{ Uri=$url; Method='GET'; MaximumRedirection=0; ConnectionTimeoutSeconds=10; OperationTimeoutSeconds=20
        ErrorAction='Stop'; Verbose=$false; Debug=$false }
    $credential = Get-ControllerSourceCredential
    if ($credential) {
        $status = 200
        try {
            $repo = Invoke-RestMethod @options -Authentication Bearer -Token $credential
        } catch [Microsoft.PowerShell.Commands.HttpResponseException] {
            $status = [int]$_.Exception.Response.StatusCode
            if ($status -ne 401) { throw "Could not verify the private coordinator with the GitHub CLI account (HTTP $status). Check its access and GitHub rate limits." }
        } catch {
            throw 'Could not verify the private coordinator with the GitHub CLI account. Check the connection and try again.'
        } finally { $credential.Dispose() }
        if ($status -ne 401) {
            if ($repo.full_name -isnot [string] -or ![string]::Equals($repo.full_name,$Repository,[StringComparison]::OrdinalIgnoreCase) -or
                $repo.visibility -isnot [string] -or $repo.visibility -cne 'private' -or $repo.private -isnot [bool] -or !$repo.private) {
                throw 'The configured coordinator must be the canonical owner/name of a private GitHub repository.'
            }
            return
        }
    }

    # A signing account can register with an owner-supplied runner token without storing a CLI login.
    Write-Warning 'No usable GitHub CLI login. Checking coordinator visibility anonymously with the shared IP rate limit.'
    $visibility = Invoke-WebRequest @options -SkipHttpErrorCheck
    if ($visibility.StatusCode -ne 404) { throw "Expected a private signing repository (anonymous API status $($visibility.StatusCode)). Check its visibility and GitHub rate limits." }
}
