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
