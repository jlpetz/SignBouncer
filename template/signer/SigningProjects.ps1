#requires -Version 7.6
function Get-SigningProjects([string]$Path = (Join-Path $PSScriptRoot 'signing-projects.json')) {
    ConvertFrom-SigningProjectPolicy -Json (Get-Content -LiteralPath $Path -Raw)
}

function ConvertFrom-SigningProjectPolicy([string]$Json) {
    try { $projects = ConvertFrom-Json -InputObject $Json -AsHashtable -DateKind String -NoEnumerate -ErrorAction Stop }
    catch { throw 'Invalid JSON in signing-projects.json.' }
    if ($projects -isnot [array]) { throw 'Expected a JSON array in signing-projects.json. An empty array authorizes no projects.' }
    $repositories = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($project in $projects) {
        if ($project.repository -isnot [string] -or $project.repository -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9][A-Za-z0-9_.-]*\z' -or
            !$repositories.Add($project.repository)) { throw 'Invalid or duplicate signing project repository.' }
        if ($null -ne $project.sourceTokenSecret -and ($project.sourceTokenSecret -isnot [string] -or
            $project.sourceTokenSecret -cnotmatch '\ASIGNING_SOURCE_READ_TOKEN(?:_[A-Z0-9_]+)?\z')) {
            throw 'sourceTokenSecret must be SIGNING_SOURCE_READ_TOKEN, optionally followed by an underscore and uppercase letters, digits or underscores.'
        }
        if ($project.displayName -isnot [string] -or [string]::IsNullOrWhiteSpace($project.displayName) -or $project.displayName -match '[\p{C}]' -or
            $project.environment -isnot [string] -or $project.environment -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9._-]*\z' -or
            $project.workflow -isnot [string] -or $project.workflow -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9_.-]*\.ya?ml\z') {
            throw "Invalid display name, environment or workflow for $($project.repository)."
        }
        if ($project.batches -isnot [Collections.IDictionary] -or !$project.batches.Count) { throw 'Expected signing batches for each project.' }
        foreach ($batch in $project.batches.Keys) {
            $files = $project.batches[$batch]
            if ($batch -cnotin 'app','setup' -or $files -isnot [array] -or !$files.Count) { throw 'Invalid signing batch or empty file list.' }
            $names = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
            foreach ($file in $files) {
                if ($file -isnot [string] -or $file -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9_.-]*\.[Ee][Xx][Ee]\z' -or
                    $file -match '\A(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])\.' -or !$names.Add($file)) {
                    throw "Expected unique, flat Windows executable names for $($project.repository) batch $batch."
                }
            }
        }
    }
    $projects
}
