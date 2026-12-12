#requires -Version 7.6
# A SignTool /dg template carries the proposed signature as an unsigned placeholder. Derive the digest from the approved
# Authenticode data type and signed attributes before offering it to the hardware key.
function Read-RequestOid([System.Formats.Asn1.AsnReader]$Reader, [string]$Expected) {
    if ($Reader.ReadObjectIdentifier() -cne $Expected) { throw "Expected object identifier $Expected in the Authenticode request." }
}

function Read-RequestAlgorithm([System.Formats.Asn1.AsnReader]$Reader, [string]$Expected) {
    $algorithm = $Reader.ReadSequence()
    Read-RequestOid $algorithm $Expected
    if ($algorithm.HasData) { $algorithm.ReadNull() }
    $algorithm.ThrowIfNotEmpty()
}

function Get-AuthenticodeRequestDigest {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Template,
        [Parameter(Mandatory)][ValidatePattern('\A[0-9a-fA-F]{64}\z')][string]$CertificateSha256
    )
    $ErrorActionPreference = 'Stop'
    $file = Get-Item -LiteralPath $Template -ErrorAction Stop
    if ($file -isnot [IO.FileInfo] -or $file.Length -le 0 -or $file.Length -gt 262144 -or
        ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Invalid Authenticode template file or size.' }
    $context0 = [System.Formats.Asn1.Asn1Tag]::new('ContextSpecific', 0, $true)
    $context2 = [System.Formats.Asn1.Asn1Tag]::new('ContextSpecific', 2, $true)
    $unicodeName = [System.Formats.Asn1.Asn1Tag]::new('ContextSpecific', 0)
    $sha256 = '2.16.840.1.101.3.4.2.1'
    $rsa = '1.2.840.113549.1.1.1'
    $spcIndirectData = '1.3.6.1.4.1.311.2.1.4'
    $der = [System.Formats.Asn1.AsnReader]::new([IO.File]::ReadAllBytes($file.FullName), 'DER')
    $outer = $der.ReadSequence()
    $der.ThrowIfNotEmpty()
    Read-RequestOid $outer '1.2.840.113549.1.7.2' # PKCS #7 SignedData
    $wrapped = $outer.ReadSequence($context0)
    $outer.ThrowIfNotEmpty()
    $signed = $wrapped.ReadSequence()
    $wrapped.ThrowIfNotEmpty()
    if ($signed.ReadInteger() -ne 1) { throw 'Unexpected Authenticode SignedData version.' }
    $algorithms = $signed.ReadSetOf()
    Read-RequestAlgorithm $algorithms $sha256
    $algorithms.ThrowIfNotEmpty()

    $encap = $signed.ReadSequence()
    Read-RequestOid $encap $spcIndirectData
    $explicit = $encap.ReadSequence($context0)
    $encap.ThrowIfNotEmpty()
    # Authenticode uses PKCS #7 content octets, excluding the SEQUENCE tag and length.
    $contentHash = [Security.Cryptography.SHA256]::HashData($explicit.PeekContentBytes().ToArray())
    $content = $explicit.ReadSequence()
    $explicit.ThrowIfNotEmpty()
    $data = $content.ReadSequence()
    Read-RequestOid $data '1.3.6.1.4.1.311.2.1.15' # SpcPeImageData
    $image = $data.ReadSequence()
    $data.ThrowIfNotEmpty()
    $unusedBits = 0
    $flags = $image.ReadBitString([ref]$unusedBits)
    $link = $image.ReadSequence($context0)
    $image.ThrowIfNotEmpty()
    $name = $link.ReadSequence($context2)
    $link.ThrowIfNotEmpty()
    $imageName = $name.ReadCharacterString([System.Formats.Asn1.UniversalTagNumber]::BMPString, $unicodeName)
    $name.ThrowIfNotEmpty()
    if ($unusedBits -or $flags.Length -or $imageName.Length) { throw 'Expected a standard PE template with no page hashes or file link.' }
    $fileDigest = $content.ReadSequence()
    $content.ThrowIfNotEmpty()
    Read-RequestAlgorithm $fileDigest $sha256
    if ($fileDigest.ReadOctetString().Length -ne 32) { throw 'Invalid PE SHA-256 digest.' }
    $fileDigest.ThrowIfNotEmpty()

    $certificates = $signed.ReadSetOf($context0)
    $issuer = $null
    $serial = $null
    while ($certificates.HasData) {
        $certificate = [Security.Cryptography.X509Certificates.X509CertificateLoader]::LoadCertificate($certificates.ReadEncodedValue().ToArray())
        try {
            if ($certificate.GetCertHashString('SHA256') -ine $CertificateSha256) { continue }
            if ($issuer) { throw 'Duplicate pinned certificate in Authenticode template.' }
            $eku = $certificate.Extensions['2.5.29.37']
            if ($certificate.PublicKey.Oid.Value -cne $rsa -or '1.3.6.1.5.5.7.3.3' -notin $eku.EnhancedKeyUsages.Value) {
                throw 'The pinned certificate must carry an RSA code-signing key.'
            }
            $issuer = [Convert]::ToHexString($certificate.IssuerName.RawData)
            $serial = [Numerics.BigInteger]::new($certificate.GetSerialNumber(), $true)
        } finally { $certificate.Dispose() }
    }
    if (!$issuer) { throw 'The pinned signing certificate is missing from the Authenticode template.' }
    $signers = $signed.ReadSetOf()
    $signed.ThrowIfNotEmpty()
    $signer = $signers.ReadSequence()
    $signers.ThrowIfNotEmpty()
    if ($signer.ReadInteger() -ne 1) { throw 'Expected an issuer-and-serial Authenticode signer.' }
    $identifier = $signer.ReadSequence()
    if ([Convert]::ToHexString($identifier.ReadEncodedValue().ToArray()) -cne $issuer -or $identifier.ReadInteger() -ne $serial) {
        throw 'The Authenticode signer does not identify the pinned certificate.'
    }
    $identifier.ThrowIfNotEmpty()
    Read-RequestAlgorithm $signer $sha256

    $attributeBytes = $signer.PeekEncodedValue().ToArray()
    $attributes = $signer.ReadSetOf($context0)
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    while ($attributes.HasData) {
        $attribute = $attributes.ReadSequence()
        $oid = $attribute.ReadObjectIdentifier()
        if (!$seen.Add($oid)) { throw 'Duplicate Authenticode signed attribute.' }
        $values = $attribute.ReadSetOf()
        $attribute.ThrowIfNotEmpty()
        switch -Exact ($oid) {
            '1.2.840.113549.1.9.3' { Read-RequestOid $values $spcIndirectData }
            '1.2.840.113549.1.9.4' {
                if ([Convert]::ToHexString($values.ReadOctetString()) -cne [Convert]::ToHexString($contentHash)) {
                    throw 'Signed messageDigest does not match the PE indirect data.'
                }
            }
            '1.3.6.1.4.1.311.2.1.12' { $values.ReadSequence().ThrowIfNotEmpty() } # Empty SpcSpOpusInfo
            '1.3.6.1.4.1.311.2.1.11' {
                $statement = $values.ReadSequence()
                Read-RequestOid $statement '1.3.6.1.4.1.311.2.1.21' # SignTool's individual code-signing purpose
                $statement.ThrowIfNotEmpty()
            }
            default { throw "Unexpected Authenticode signed attribute $oid." }
        }
        $values.ThrowIfNotEmpty()
    }
    if ($seen.Count -ne 4) { throw 'The Authenticode template is missing required signed attributes.' }
    # RFC 5652 section 5.4 signs the DER SET OF encoding (0x31), replacing its implicit context tag (0xa0).
    $attributeBytes[0] = 0x31
    $digest = [Security.Cryptography.SHA256]::HashData($attributeBytes)
    Read-RequestAlgorithm $signer $rsa
    $placeholder = $signer.ReadOctetString()
    $signer.ThrowIfNotEmpty()
    if ([Convert]::ToHexString($placeholder) -cne [Convert]::ToHexString($digest)) {
        throw 'The Authenticode digest placeholder differs from the independently calculated digest.'
    }
    [Convert]::ToBase64String($digest)
}
