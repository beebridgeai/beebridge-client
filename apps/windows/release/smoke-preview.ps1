[CmdletBinding()]
param([Parameter(Mandatory)] [string] $ArtifactDirectory)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (-not $IsWindows) { throw 'Installation smoke testing requires Windows.' }
$ArtifactDirectory = (Resolve-Path -LiteralPath $ArtifactDirectory).Path

$metadata = Get-Content -LiteralPath (Join-Path $ArtifactDirectory 'build-info.json') -Raw | ConvertFrom-Json
$arch = [Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString().ToLowerInvariant()
if ($metadata.channel -cne 'preview' -or $metadata.architecture -cne $arch -or $metadata.setupArchitecture -cne 'x64') {
    throw 'Use the preview artifact for this Windows architecture.'
}
$localData = [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)
$installed = Join-Path $localData 'Programs/BeeBridge-Preview'
$state = Join-Path $localData 'BeeBridge/Windows/preview'
if ((Test-Path -LiteralPath $installed) -or (Test-Path -LiteralPath $state) -or (Test-Path -LiteralPath (Join-Path $localData 'Programs/BeeBridge'))) {
    throw 'Use a clean disposable Windows user for this smoke test.'
}

$setup = Join-Path $ArtifactDirectory "BeeBridge-preview-$($metadata.version)-$arch-Setup.exe"
$sum = Get-Content -LiteralPath (Join-Path $ArtifactDirectory 'SHA256SUMS') -Raw
$sha = (Get-FileHash -LiteralPath $setup -Algorithm SHA256).Hash.ToLowerInvariant()
if ($sum.Trim() -cne "$sha  $([IO.Path]::GetFileName($setup))") { throw 'Setup SHA-256 mismatch.' }
$argsSilent = @('/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART')
$installLog = Join-Path $ArtifactDirectory 'install-smoke.log'
$process = Start-Process -FilePath $setup -ArgumentList ($argsSilent + @('/SP-', ('/LOG="{0}"' -f $installLog))) -PassThru -Wait
if ($process.ExitCode -ne 0) { throw "Setup failed with exit code $($process.ExitCode)." }

$app = Join-Path $installed 'BeeBridge.exe'
$appAssembly = Join-Path $installed 'BeeBridge.dll'
$helper = Join-Path $installed 'Helpers/BeeBridgeCredential.exe'
if (-not (Test-Path -LiteralPath (Join-Path $installed 'Assets/BeeBridge.ico') -PathType Leaf)) {
    throw 'The installed App icon is missing.'
}
$appHash = (Get-FileHash -LiteralPath $app -Algorithm SHA256).Hash
$appAssemblyHash = (Get-FileHash -LiteralPath $appAssembly -Algorithm SHA256).Hash
$helperHash = (Get-FileHash -LiteralPath $helper -Algorithm SHA256).Hash
$allowedBuilds = @($metadata)
if ($arch -ceq 'x64' -and [Environment]::OSVersion.Version.Build -lt 22000 -and
    $metadata.PSObject.Properties['windows10Compat'] -and $null -ne $metadata.windows10Compat) {
    $allowedBuilds += $metadata.windows10Compat
}
$matchingBuild = $allowedBuilds | Where-Object {
    $appHash -eq $_.appSha256 -and $appAssemblyHash -eq $_.appAssemblySha256 -and $helperHash -eq $_.helperSha256
} | Select-Object -First 1
if (-not $matchingBuild) { throw 'Installed binaries do not match the verified build outputs.' }

$helperProcess = Start-Process -FilePath $helper -NoNewWindow -PassThru -Wait
if ($helperProcess.ExitCode -ne 64) {
    throw ('Credential helper exited with code {0} (0x{0:X8}) without arguments. Expected 64.' -f $helperProcess.ExitCode)
}
$uninstaller = @(Get-ChildItem -LiteralPath $installed -Filter 'unins*.exe' -File)
if ($uninstaller.Count -ne 1) { throw 'Expected one uninstaller.' }

& (Join-Path $PSScriptRoot '../tests/acceptance/probe-desktop.ps1') -AllowNoDesktop

# Simulate an App already running without opening the desktop UI.
$created = $false
$activeApp = [Threading.Mutex]::new($false, 'Local\BeeBridge.App.preview', [ref] $created)
try {
    if (-not $created) { throw 'The preview App is already running.' }
    # A malformed installer request must exit before normal single-instance forwarding.
    $request = Start-Process -FilePath $app -ArgumentList '--install-msix' -PassThru -Wait
    if ($request.ExitCode -ne 64) { throw 'The MSIX installation entry point did not reject an incomplete request.' }
    $failedLog = Join-Path $ArtifactDirectory 'uninstall-guard-smoke.log'
    $failed = Start-Process -FilePath $uninstaller[0].FullName -ArgumentList ($argsSilent + ('/LOG="{0}"' -f $failedLog)) -PassThru -Wait
    if ($failed.ExitCode -eq 0 -or -not (Test-Path -LiteralPath $helper -PathType Leaf) -or
        -not (Select-String -LiteralPath $failedLog -SimpleMatch 'BeeBridge uninstall preparation did not succeed.' -Quiet)) {
        throw 'Uninstall did not honor the App refusal and preserve the helper.'
    }
} finally {
    $activeApp.Dispose()
}

$uninstallLog = Join-Path $ArtifactDirectory 'uninstall-smoke.log'
$removed = Start-Process -FilePath $uninstaller[0].FullName -ArgumentList ($argsSilent + ('/LOG="{0}"' -f $uninstallLog)) -PassThru -Wait
if ($removed.ExitCode -ne 0 -or (Test-Path -LiteralPath $app) -or (Test-Path -LiteralPath $helper)) {
    throw "Uninstall failed (exit $($removed.ExitCode)) or left binaries in place."
}
