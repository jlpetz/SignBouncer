#requires -Version 7.6
# Call with response headers from a successful GitHub API request authenticated with SIGNING_SOURCE_READ_TOKEN.
function Get-SourceTokenExpiryStatus([Collections.IDictionary]$Headers, [DateTimeOffset]$Now = [DateTimeOffset]::UtcNow) {
    $header = 'GitHub-Authentication-Token-Expiration'
    $status = [pscustomobject]@{
        State = 'Unknown'; ExpiresUtc = $null; Remaining = $null; RemainingDays = $null; Warn = $false
        Message = "SIGNING_SOURCE_READ_TOKEN expiry is unknown. GitHub did not return $header."
    }
    if ($null -eq $Headers) { return $status }
    $keys = @($Headers.Keys | Where-Object { $_ -ieq $header })
    if ($keys.Count -eq 0) { return $status }

    $values = @($Headers[$keys[0]])
    # Use explicit zones, including the literal UTC suffix GitHub sends. ParseExact rejects a bare date or a machine-local time.
    $formats = [string[]]@("yyyy-MM-dd HH:mm:ss.FFFFFFF 'UTC'", "yyyy-MM-dd'T'HH:mm:ss.FFFFFFF'Z'",
        "yyyy-MM-dd'T'HH:mm:ss.FFFFFFFzzz", 'yyyy-MM-dd HH:mm:ss.FFFFFFFzzz', 'yyyy-MM-dd HH:mm:ss.FFFFFFF zzz')
    $styles = [Globalization.DateTimeStyles]'AssumeUniversal, AdjustToUniversal'
    $expiry = [DateTimeOffset]::MinValue
    if ($keys.Count -ne 1 -or $values.Count -ne 1 -or $values[0] -isnot [string] -or
        -not [DateTimeOffset]::TryParseExact($values[0].Trim().ToUpperInvariant(), $formats, [CultureInfo]::InvariantCulture, $styles, [ref]$expiry)) {
        $status.Message = "SIGNING_SOURCE_READ_TOKEN expiry is unknown. GitHub returned an invalid or ambiguous $header."
        return $status
    }
    $status.ExpiresUtc = $expiry
    $timestamp = $expiry.ToString("yyyy-MM-dd HH:mm:ss.FFFFFFF 'UTC'", [CultureInfo]::InvariantCulture)
    $remaining = $expiry - $Now
    $status.Warn = $remaining -lt [TimeSpan]::FromDays(30)
    if ($remaining -le [TimeSpan]::Zero) {
        $status.State = 'Expired'
        $status.Remaining = [TimeSpan]::Zero
        $status.RemainingDays = 0
        $status.Message = "SIGNING_SOURCE_READ_TOKEN expired at $timestamp."
    } else {
        $status.State = $status.Warn ? 'Expiring' : 'Valid'
        $status.Remaining = $remaining
        $status.RemainingDays = $remaining.TotalDays
        $duration = $remaining.TotalSeconds -lt 1 ? 'less than 1 second' : "$($remaining.Days) days and $($remaining.ToString('hh\:mm\:ss'))"
        $status.Message = "SIGNING_SOURCE_READ_TOKEN expires at $timestamp ($duration remaining)."
    }
    return $status
}
