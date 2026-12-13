function Install-Inno([string]$WorkDir) {
    # Use the same compiler in the preparation and packaging jobs.
    $uri = 'https://github.com/jrsoftware/issrc/releases/download/is-7_1_0/innosetup-7.1.0-x64.exe'
    $setup = Join-Path $WorkDir 'innosetup-7.1.0-x64.exe'
    Invoke-WebRequest -Uri $uri -OutFile $setup
    if ((Get-FileHash -LiteralPath $setup -Algorithm SHA256).Hash -ne '0362a383ed217d4c4239b5933866dd96d3eb2102737da92f80f6057a4b40df2f') {
        throw 'The downloaded Inno Setup installer differs from the pinned 7.1.0 x64 release.'
    }
    $inno = Join-Path $WorkDir 'InnoSetup7'
    $argsInno = @('/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', '/SP-', '/CURRENTUSER', '/PORTABLE=1', "/DIR=""$inno""")
    $process = Start-Process -FilePath $setup -ArgumentList $argsInno -WindowStyle Hidden -Wait -PassThru
    if ($process.ExitCode -ne 0) { throw "Inno Setup installation failed with exit code $($process.ExitCode)." }
    (Get-Item -LiteralPath (Join-Path $inno 'ISCC.exe')).FullName
}
function Get-Template([string]$Directory) {
    $templates = @(Get-ChildItem -LiteralPath $Directory -File -Force)
    if ($templates.Count -ne 1 -or $templates[0].Name -cnotmatch '^uninst-7\.1\.0-[0-9a-fA-F]{10}\.e64$') {
        throw "Expected exactly one 7.1.0 x64 Inno uninstaller template in $Directory."
    }
    $templates[0]
}

function Invoke-Inno([string]$Compiler, [string]$Templates, [string]$Output, [switch]$Prepare) {
    $arguments = @('--no-ide-signtools', "/DAppVersion=$Version", "/DStage=$stage", "/DUninstallerTemplates=$Templates",
        "/O$Output", (Join-Path $root 'packaging/SignBouncer.iss'))
    $messages = & $Compiler @arguments 2>&1
    $code = $LASTEXITCODE
    $log = $messages -join [Environment]::NewLine
    Write-Host $log
    if ($Prepare) {
        if ($code -ne 2 -or $log -notmatch 'Signed uninstaller mode is enabled\. Using an external code-signing tool, please attach your digital signature') {
            throw "The first Inno pass did not request the external uninstaller signature (exit $code)."
        }
        $template = Get-Template $Templates
        if (-not $log.Contains($template.FullName, [StringComparison]::OrdinalIgnoreCase) -or
            $log -notmatch 'and compile again' -or (Test-Path -LiteralPath (Join-Path $Output $installerName))) {
            throw 'Unexpected result from the Inno external-signature preparation pass.'
        }
    } elseif ($code -ne 0) {
        throw "Inno Setup compilation failed with exit code $code."
    }
}
