#requires -Version 7.6
# SignTool stores the SHA-256 digest and the raw key signature as Base64 text.
function Read-SignToolBytes([string]$Path, [int]$ExpectedLength) {
    $file = Get-Item -LiteralPath $Path -Force
    if ($file -isnot [IO.FileInfo] -or $file.LinkType -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
        $file.Length -ne (4 * [Math]::Ceiling($ExpectedLength / 3.0))) { throw "Invalid SignTool file: $Path" }
    $encoded = [IO.File]::ReadAllText($file.FullName, [Text.Encoding]::ASCII)
    $bytes = [Convert]::FromBase64String($encoded)
    if ($bytes.Length -ne $ExpectedLength -or [Convert]::ToBase64String($bytes) -cne $encoded) {
        throw "Invalid Base64 in $($file.Name)."
    }
    return ,$bytes
}

function Assert-DigestSignature([string]$DigestPath, [Security.Cryptography.X509Certificates.X509Certificate2]$Certificate) {
    $key = [Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPublicKey($Certificate)
    if (!$key) { throw 'The digest signing policy requires an RSA code-signing certificate.' }
    try {
        $digest = Read-SignToolBytes $DigestPath 32
        $signature = Read-SignToolBytes "$DigestPath.signed" ([int]($key.KeySize / 8))
        if (!$key.VerifyHash($digest, $signature, [Security.Cryptography.HashAlgorithmName]::SHA256, [Security.Cryptography.RSASignaturePadding]::Pkcs1)) {
            throw "Signature does not match the approved digest for $([IO.Path]::GetFileName($DigestPath))."
        }
    } finally { $key.Dispose() }
}
