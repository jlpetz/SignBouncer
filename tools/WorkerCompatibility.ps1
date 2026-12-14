#requires -Version 7.6
# A missing declaration is supported for coordinators created before 0.2.1.
function Get-WorkerMarkerAtCommit([string]$Checkout, [string]$Commit) {
    if ($Commit -cnotmatch '\A[0-9a-f]{40}\z') { throw 'Invalid coordinator commit.' }
    $name = 'signbouncer-worker.json'
    $tree = & git --no-replace-objects -C $Checkout ls-tree $Commit 2>$null
    if ($LASTEXITCODE) { throw 'Could not inspect the committed worker compatibility declaration.' }
    $entries = @($tree | Where-Object { $_ -and $_.Split("`t")[-1] -ieq $name })
    if (!$entries.Count) { return }
    if ($entries.Count -ne 1 -or $entries[0] -cnotmatch '\A100644 blob ([0-9a-f]{40})\tsignbouncer-worker\.json\z') { throw 'The worker compatibility declaration must be an ordinary tracked file with its original filename.' }
    $blob = $Matches[1]
    $size = & git --no-replace-objects -C $Checkout cat-file -s $blob 2>$null
    if ($LASTEXITCODE -or [long]$size -lt 2 -or [long]$size -gt 4096) { throw 'Invalid worker compatibility declaration size.' }
    $bytes = & git --no-replace-objects -C $Checkout cat-file blob $blob 2>$null
    if ($LASTEXITCODE) { throw 'Could not read the committed worker compatibility declaration.' }
    Read-WorkerMarker ($bytes -join "`n")
}

function Read-WorkerMarker([string]$Content) {
    try { $marker = ConvertFrom-Json -InputObject $Content -AsHashtable -DateKind String -ErrorAction Stop } catch { throw 'Malformed worker compatibility declaration.' }
    if ($marker -isnot [Collections.IDictionary]) { throw 'Malformed worker compatibility declaration.' }
    return $marker
}

function Get-WorkerCompatibility($Marker, [string]$AppVersion) {
    $stable = '\A(?:0|[1-9][0-9]{0,8})\.(?:0|[1-9][0-9]{0,8})\.(?:0|[1-9][0-9]{0,8})\z'
    $result = @{ Compatible=$false; Reason='Invalid worker compatibility declaration. Review the coordinator file signbouncer-worker.json.'; RequiredAppVersion=$null }
    if ($AppVersion -cnotmatch $stable) { $result.Reason = 'Cannot determine the installed SignBouncer version.'; return $result }
    if ($null -ne $Marker) {
        if (($Marker.schema -isnot [long] -and $Marker.schema -isnot [int]) -or
            ($Marker.workerProtocol -isnot [long] -and $Marker.workerProtocol -isnot [int]) -or
            $Marker.minimumAppVersion -isnot [string] -or $Marker.minimumAppVersion -cnotmatch $stable -or
            $Marker.templateVersion -isnot [string] -or $Marker.templateVersion -cnotmatch $stable) { return $result }
        $required = [version]$Marker.minimumAppVersion
        if ([version]$Marker.templateVersion -gt $required) { $required = [version]$Marker.templateVersion }
        if ($required -gt [version]$AppVersion) {
            $result.RequiredAppVersion = $required.ToString()
            $result.Reason = "These worker files require SignBouncer v$required or later. This app is v$AppVersion."
            return $result
        }
        if ($Marker.schema -ne 1 -or $Marker.workerProtocol -ne 1) {
            $result.Reason = 'This app does not support the declared worker protocol. Check for a compatible SignBouncer release.'
            return $result
        }
    }
    $result.Compatible = $true
    $result.Reason = ''
    return $result
}
