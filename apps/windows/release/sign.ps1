[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $Path,
    [Parameter(Mandatory)] [string] $SignTool,
    [Parameter(Mandatory)] [ValidatePattern('^[0-9A-Fa-f]{64}\z')] [string] $PublisherSha256,
    [ValidatePattern('^[0-9A-Fa-f]{40}\z')] [string] $SigningThumbprint,
    [uri] $TimestampUrl,
    [switch] $VerifyOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (-not $IsWindows) { throw 'Authenticode signing and verification require Windows.' }

if (-not $VerifyOnly) {
    if (-not $SigningThumbprint -or -not $TimestampUrl -or -not $TimestampUrl.IsAbsoluteUri -or $TimestampUrl.Scheme -ne 'https') {
        throw 'Signing requires a certificate thumbprint and an HTTPS RFC 3161 endpoint.'
    }
    & $SignTool sign /sha1 $SigningThumbprint /fd SHA256 /tr $TimestampUrl.AbsoluteUri /td SHA256 $Path
    if ($LASTEXITCODE -ne 0) { throw "SignTool sign failed ($LASTEXITCODE)." }
}
& $SignTool verify /pa /all /tw $Path
if ($LASTEXITCODE -ne 0) { throw "SignTool verify failed ($LASTEXITCODE)." }

$signature = Get-AuthenticodeSignature -LiteralPath $Path
if ($signature.Status -ne 'Valid' -or $signature.SignatureType -ne 'Authenticode' -or
    -not $signature.SignerCertificate -or -not $signature.TimeStamperCertificate -or
    $signature.SignerCertificate.GetCertHashString([Security.Cryptography.HashAlgorithmName]::SHA256) -ne $PublisherSha256) {
    throw "Expected Authenticode publisher and trusted timestamp were not found in $Path."
}
