#Requires -Version 7.6
# JsonDocument validates the complete committed file. Its raw property/value slices retain original
# escapes, comments, whitespace and arbitrary-precision numeric literals. Insert only at object starts.
function Add-WorkerSettingFields($Object, [int]$Start, [System.Collections.IDictionary]$Defaults, [string]$Text, $Insertions) {
    if ($Object.ValueKind -ne 'Object' -or $Text[$Start] -cne '{') { throw 'Expected a settings object.' }
    $existing = @($Object.EnumerateObject() | ForEach-Object Name)
    $fields = @(foreach ($key in $Defaults.Keys) {
        if ($key -cin $existing) { continue }
        if ($key -iin $existing) { throw 'A default setting has noncanonical casing.' }
        '"' + $key + '": ' + $Defaults[$key]
    })
    if (!$fields.Count) { return }
    $after = $Start + 1
    $line = [regex]::Match($Text.Substring($after), '\A[ \t]*(\r\n|\n|\r)([ \t]*)')
    $indent = if ($line.Success) { $line.Groups[1].Value + $line.Groups[2].Value }
        elseif ($after -lt $Text.Length -and $Text[$after] -eq ' ') { ' ' } else { '' }
    $insertion = $indent + ($fields -join (',' + $indent))
    if ($existing.Count) { $insertion += ',' }
    $Insertions.Add($after, $insertion)
}

function Get-WorkerSettingsChanges {
    param([Parameter(Mandatory)][string]$Checkout,
        [Parameter(Mandatory)][ValidatePattern('\A[a-f0-9]{40}\z')][string]$Head)
    $changes = @{}
    $tree = & git --no-replace-objects -C $Checkout ls-tree -l $Head 2>$null
    if ($LASTEXITCODE) { throw 'Cannot inspect the checked coordinator revision for private settings.' }
    # These defaults already apply in the released worker when omitted. Host identity and runnerLabel are required fields.
    $reminders = [ordered]@{afterMonths='12'; beforeExpiryDays='75'}
    foreach ($path in 'signing-policy.json','signing-projects.json') {
        $entry = $tree | Where-Object { $_.Split("`t")[-1] -ieq $path }
        if (!$entry) { continue }
        if (@($entry).Count -ne 1 -or $entry -cnotmatch ('\A100644 blob ([0-9a-f]{40})\s+([0-9]+)\t' + [regex]::Escape($path) + '\z') -or
            [long]$Matches[2] -gt 1MB) { throw "Expected one ordinary settings file named $path at the checked revision." }
        $text = Read-WorkerBlobText $Checkout $Matches[1] $Matches[2]
        if ($null -eq $text) { throw "Expected UTF-8 settings in $path." }
        $bom = [int]($text.Length -gt 0 -and $text[0] -eq [char]0xfeff)
        $options = [Text.Json.JsonDocumentOptions]@{AllowDuplicateProperties=$false; AllowTrailingCommas=$true; CommentHandling='Skip'; MaxDepth=1024}
        # From an element boundary, skip only valid separators/comments; a comment may contain text identical to a real property.
        $trivia = [regex]'\G(?:[ \t\r\n,]+|//[^\r\n]*(?:\r\n|\r|\n|\z)|/\*[\s\S]*?\*/)*'
        $doc = $null
        try {
            $doc = [Text.Json.JsonDocument]::Parse($text.Substring($bom), $options)
            $root = $doc.RootElement
            $start = $bom + $trivia.Match($text, $bom).Length
            $cursor = $start + 1
            $edits = [Collections.Generic.Dictionary[int,string]]::new()
            if ($path -ceq 'signing-projects.json') {
                if ($root.ValueKind -ne 'Array') { throw 'Expected a project array.' }
                foreach ($project in $root.EnumerateArray()) {
                    $cursor += $trivia.Match($text, $cursor).Length
                    Add-WorkerSettingFields $project $cursor @{sourceTokenSecret='"SIGNING_SOURCE_READ_TOKEN"'} $text $edits
                    $cursor += $project.GetRawText().Length
                }
            } else {
                if ($root.ValueKind -ne 'Object') { throw 'Expected a policy object.' }
                foreach ($property in $root.EnumerateObject()) {
                    $cursor += $trivia.Match($text, $cursor).Length + $property.ToString().Length
                    if ($property.Name -ieq 'renewalReminder') {
                        if ($property.Name -cne 'renewalReminder') { throw 'Noncanonical renewalReminder field name.' }
                        if ($property.Value.ValueKind -ne 'Null') {
                            Add-WorkerSettingFields $property.Value ($cursor - $property.Value.GetRawText().Length) $reminders $text $edits
                        }
                    }
                }
                Add-WorkerSettingFields $root $start @{renewalReminder='{"afterMonths": 12, "beforeExpiryDays": 75}'} $text $edits
            }
            if ($edits.Count) {
                $updated = [Text.StringBuilder]::new($text)
                foreach ($position in ($edits.Keys | Sort-Object -Descending)) { [void]$updated.Insert($position,$edits[$position]) }
                $changes[$path] = $updated.ToString()
            }
        } catch { throw "Could not add missing default settings to $path. Check the committed JSON and its field names." }
        finally { if ($doc) { $doc.Dispose() } }
    }
    return $changes
}
