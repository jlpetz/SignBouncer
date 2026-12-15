#requires -Version 7.6
param([string]$SignerRoot = "$PSScriptRoot/../template/signer")
$ErrorActionPreference = 'Stop'
. (Join-Path $SignerRoot 'SigningTools.ps1')

# Only the Windows session, file and registration probes are replaced. No card is opened.
function Test-RdpSigningSession { $rdp }
function Get-Item {
    param([string]$LiteralPath, [string]$Path, $ErrorAction)
    if ($LiteralPath -and $LiteralPath -eq $nativeDll) {
        if ($nativePresent) { [IO.FileInfo]::new($nativeDll) }
    } elseif ($Path -and $Path -like '*\DriverStore\FileRepository\ykmd.inf_*\ykmd.inf') {
        if ($stagedPresent) { [IO.FileInfo]::new($stagedInf) }
    } else { throw "Unexpected file probe: $LiteralPath $Path" }
}
function Get-ChildItem {
    param([string]$LiteralPath, $ErrorAction)
    if (!$rdp -or $LiteralPath -ne 'HKLM:\SOFTWARE\Microsoft\Cryptography\Calais\SmartCards') { throw 'Unexpected registration probe.' }
    foreach ($provider in $providers) {
        $card = [pscustomobject]@{ Provider = $provider }
        $card | Add-Member -MemberType ScriptMethod -Name GetValue -Value {
            param([string]$Name)
            if ($Name -cne '80000001') { throw 'Expected the smart-card module value.' }
            $this.Provider
        } -PassThru
    }
}
function Assert-DriverFailure([string]$ExpectedReason, [switch]$ExistingPackage) {
    try { Assert-RdpYubicoMinidriver } catch {
        $message = $_.Exception.Message
        foreach ($part in $ExpectedReason, 'on the remote host', 'winget install Yubico.YubiKeySmartCardMinidriver --custom "INSTALL_LEGACY_NODE=1"',
                '#use-a-yubikey-over-remote-desktop') {
            if (!$message.Contains($part)) { throw "Missing '$part' in '$message'." }
        }
        $uninstall = $message.IndexOf('winget uninstall Yubico.YubiKeySmartCardMinidriver')
        if (($uninstall -ge 0) -ne [bool]$ExistingPackage -or $uninstall -gt $message.IndexOf('winget install ')) {
            throw "Wrong reinstall instructions for '$ExpectedReason'."
        }
        return
    }
    throw "Expected a driver failure mentioning '$ExpectedReason'."
}

$nativeDll = Join-Path ([Environment]::SystemDirectory) 'ykmd.dll'
$stagedInf = Join-Path ([Environment]::SystemDirectory) 'DriverStore\FileRepository\ykmd.inf_fixture\ykmd.inf'
$nativePresent = $false
$stagedPresent = $true
$providers = @('msclmd.dll')
$rdp = $false
if ((Find-YubicoMinidriver) -ne $stagedInf) { throw 'The console no longer recognizes a staged driver.' }
Assert-RdpYubicoMinidriver
$rdp = $true
Assert-DriverFailure 'staged' -ExistingPackage
$stagedPresent = $false
Assert-DriverFailure 'missing'
$nativePresent = $true
Assert-DriverFailure 'no smart-card registration' -ExistingPackage
$providers = @('C:\unrelated\ykmd.dll')
Assert-DriverFailure 'no smart-card registration' -ExistingPackage
foreach ($registered in 'YKMD.DLL', $nativeDll) {
    $providers = @('msclmd.dll', $registered)
    Assert-RdpYubicoMinidriver
}
Write-Host 'Remote Desktop minidriver registration and physical-console checks passed.'
