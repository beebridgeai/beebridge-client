[CmdletBinding()]
param(
    [Parameter(Mandatory)] [ValidateSet('x64', 'arm64')] [string] $Architecture,
    [ValidateSet('preview', 'release')] [string] $Channel = 'preview',
    [ValidatePattern('^[0-9]{1,5}\.[0-9]{1,5}\.[0-9]{1,5}(\.[0-9]{1,5})?\z')] [string] $Version = '0.1.14.36',
    [Parameter(Mandatory)] [string] $InnoCompiler,
    [string] $SignTool,
    [string] $PublisherSha256,
    [string] $SigningThumbprint,
    [uri] $TimestampUrl
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Invoke-Checked([string] $Program, [string[]] $Arguments) {
    & $Program @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$Program exited with code $LASTEXITCODE." }
}

function Assert-PeMachine([string] $Path, [int] $Expected) {
    $reader = [IO.BinaryReader]::new([IO.File]::OpenRead($Path))
    try {
        if ($reader.ReadUInt16() -ne 0x5a4d) { throw "Invalid DOS header in $Path." }
        $reader.BaseStream.Position = 0x3c
        $reader.BaseStream.Position = $reader.ReadUInt32()
        if ($reader.ReadUInt32() -ne 0x4550 -or $reader.ReadUInt16() -ne $Expected) {
            throw "Unexpected PE architecture in $Path."
        }
    } finally {
        $reader.Dispose()
    }
}

function Get-Sha256([string] $Path) {
    (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
}

if (-not $IsWindows) { throw 'BeeBridge distribution must be built on Windows.' }
$native = [Runtime.InteropServices.RuntimeInformation]
if ($native::OSArchitecture.ToString() -ine $Architecture -or $native::ProcessArchitecture.ToString() -ine $Architecture) {
    throw "Use native Windows and PowerShell $Architecture for this build."
}
if ($Version.Split('.') | Where-Object { [int] $_ -gt 65535 }) { throw 'Each version component must be at most 65535.' }
if ($Channel -eq 'release') {
    if ($PublisherSha256 -notmatch '^[0-9A-Fa-f]{64}\z' -or $SigningThumbprint -notmatch '^[0-9A-Fa-f]{40}\z' -or
        -not $TimestampUrl -or -not $TimestampUrl.IsAbsoluteUri -or $TimestampUrl.Scheme -ne 'https' -or
        $TimestampUrl.AbsoluteUri -match '["$]' -or -not $SignTool) {
        throw 'Release requires a SHA-256 publisher pin, a certificate thumbprint, SignTool, and an HTTPS RFC 3161 endpoint.'
    }
    $SignTool = (Resolve-Path -LiteralPath $SignTool).Path
    $signer = Join-Path $PSScriptRoot 'sign.ps1'
    $powershell = Join-Path $PSHOME 'pwsh.exe'
    if ($SignTool -match '["$]' -or $signer -match '["$]' -or $powershell -match '["$]') {
        throw 'Use signing tool and workspace paths without dollar signs or double quotes.'
    }
    $signing = @{
        SignTool = $SignTool
        SigningThumbprint = $SigningThumbprint
        PublisherSha256 = $PublisherSha256
        TimestampUrl = $TimestampUrl
    }
}
$InnoCompiler = (Resolve-Path -LiteralPath $InnoCompiler).Path
$compilerVersion = & $InnoCompiler --version
if ($LASTEXITCODE -ne 0 -or ($compilerVersion -join "`n") -notmatch '\b7\.1\.1(?:\.0)?\b(?!\.\d)') {
    throw 'Use the pinned Inno Setup 7.1.1 compiler.'
}

$windowsRoot = Split-Path -Parent $PSScriptRoot
$rid = "win-$Architecture"
$machine = @{ x64 = 0x8664; arm64 = 0xaa64 }[$Architecture]
Assert-PeMachine (Get-Command dotnet -CommandType Application | Select-Object -First 1).Source $machine
$artifacts = Join-Path $windowsRoot 'artifacts'
$destination = Join-Path $artifacts "$Channel-$Version-$Architecture"
if (Test-Path -LiteralPath $destination) { throw "Output already exists at $destination." }
$null = New-Item -ItemType Directory -Path $artifacts -Force
$stage = Join-Path $artifacts ('.building-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $stage

function Publish-Payload([string] $Payload, [string[]] $Options) {
    $helperDir = Join-Path $Payload 'Helper'
    $helper = Join-Path $helperDir 'BeeBridgeCredential.exe'
    Invoke-Checked dotnet (@('publish', 'src/BeeBridge.Credential/BeeBridge.Credential.csproj', '--output', $helperDir) + $Options) | Out-Host
    Assert-PeMachine $helper $machine
    $helperFiles = @(Get-ChildItem -LiteralPath $helperDir -Force | Where-Object Extension -ne '.pdb')
    if ($helperFiles.Count -ne 1 -or $helperFiles[0].FullName -ne $helper) { throw 'Expected one self-contained credential helper executable.' }
    if ($Channel -eq 'release') { & $signer @signing -Path $helper | Out-Host }
    $helperHash = Get-Sha256 $helper

    $appDir = Join-Path $Payload 'App'
    $app = Join-Path $appDir 'BeeBridge.exe'
    $appDll = Join-Path $appDir 'BeeBridge.dll'
    $appArgs = @("-p:BeeBridgeHelperSHA256=$helperHash")
    if ($Channel -eq 'release') { $appArgs += "-p:BeeBridgePublisher=$PublisherSha256" }
    Invoke-Checked dotnet (@('publish', 'src/BeeBridge.App/BeeBridge.App.csproj', '--output', $appDir) + $Options + $appArgs) | Out-Host
    foreach ($file in @($app, "$appDir/coreclr.dll", "$appDir/Microsoft.ui.xaml.dll")) { Assert-PeMachine $file $machine }
    foreach ($file in @($appDll, "$appDir/BeeBridge.runtimeconfig.json", "$appDir/BeeBridge.pri", "$appDir/Assets/BeeBridge.ico")) {
        if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { throw "Missing required app file $file." }
    }
    if ($Channel -eq 'release') {
        & $signer @signing -Path $app | Out-Host
        & $signer @signing -Path $appDll | Out-Host
    }

    return [ordered]@{
        appSha256 = Get-Sha256 $app
        appAssemblySha256 = Get-Sha256 $appDll
        helperSha256 = $helperHash
    }
}

Push-Location $windowsRoot
try {
    $versionArgs = @("-p:Version=$Version", "-p:BeeBridgeChannel=$Channel")
    $publishArgs = @('--configuration', 'Release', '--runtime', $rid, '--self-contained', 'true', '--no-restore') + $versionArgs
    Invoke-Checked dotnet @('restore', 'BeeBridge.slnx', '--locked-mode')

    $standard = Publish-Payload $stage $publishArgs
    $compat = $null
    if ($Architecture -eq 'x64') {
        # Keep the two apphost caches separate. Incremental publish can reuse an earlier CET setting.
        $compatPath = Join-Path $stage 'Win10'
        $compatBuild = "-p:ArtifactsPath=$stage/obj-win10"
        Invoke-Checked dotnet @('restore', 'BeeBridge.slnx', '--locked-mode', $compatBuild)
        $compat = Publish-Payload $compatPath ($publishArgs + @($compatBuild, '-p:CETCompat=false'))
        if ($compat.appSha256 -eq $standard.appSha256 -or $compat.helperSha256 -eq $standard.helperSha256) {
            throw 'Windows 10 requires distinct app and helper hosts.'
        }
    }

    $output = Join-Path $stage 'Output'
    $null = New-Item -ItemType Directory -Path $output
    $setupName = "BeeBridge-$Channel-$Version-$Architecture-Setup"
    $setup = Join-Path $output "$setupName.exe"
    $innoArgs = @(
        '--quiet-progress', '--no-ide-signtools', "/DArchitecture=$Architecture", "/DChannel=$Channel", "/DAppVersion=$Version",
        "/DPayloadDirectory=$stage", "/DOutputDirectory=$output", "/DSetupName=$setupName", "/DHelperHash=$($standard.helperSha256)",
        "/DAppExeHash=$($standard.appSha256)", "/DAppDllHash=$($standard.appAssemblySha256)"
    )
    if ($compat) {
        $innoArgs += @("/DCompatHelperHash=$($compat.helperSha256)", "/DCompatAppExeHash=$($compat.appSha256)",
            "/DCompatAppDllHash=$($compat.appAssemblySha256)")
    }
    if ($Channel -eq 'release') {
        # Inno signs Setup and its temporary uninstaller with this same checked entry point.
        $signCommand = '$q{0}$q -NoProfile -NonInteractive -File $q{1}$q -SignTool $q{2}$q -SigningThumbprint {3} -PublisherSha256 {4} -TimestampUrl $q{5}$q -Path $f'
        $innoArgs += '--signtool=beebridge=' + ($signCommand -f $powershell, $signer, $SignTool, $SigningThumbprint, $PublisherSha256, $TimestampUrl.AbsoluteUri)
    }
    Invoke-Checked $InnoCompiler ($innoArgs + (Join-Path $PSScriptRoot 'BeeBridge.iss'))
    Assert-PeMachine $setup 0x8664
    if ($Channel -eq 'release') { & $signer @signing -Path $setup -VerifyOnly }

    $commit = & git rev-parse HEAD
    if ($LASTEXITCODE -ne 0) { throw 'Could not resolve the source commit.' }
    $pendingSourceChanges = & git status --porcelain=v1 --untracked-files=normal -- .
    if ($LASTEXITCODE -ne 0) { throw 'Could not check the Windows source worktree.' }
    $sdk = & dotnet --version
    if ($LASTEXITCODE -ne 0) { throw 'Could not resolve the selected SDK.' }
    $ready = Join-Path $stage 'Verified'
    $null = New-Item -ItemType Directory -Path $ready
    Move-Item -LiteralPath $setup -Destination $ready
    $setupSha256 = (Get-Sha256 (Join-Path $ready "$setupName.exe")).ToLowerInvariant()
    "$setupSha256  $setupName.exe" | Set-Content -LiteralPath (Join-Path $ready 'SHA256SUMS') -Encoding ascii
    $metadata = [ordered]@{
        commit = $commit
        windowsSourcesModified = [bool] $pendingSourceChanges
        version = $Version
        channel = $Channel
        architecture = $Architecture
        setupArchitecture = 'x64'
        dotnetSdk = $sdk
        windowsAppSdk = '2.7.2'
        innoSetup = '7.1.1'
    } + $standard
    if ($compat) { $metadata['windows10Compat'] = $compat }
    $metadata | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $ready 'build-info.json') -Encoding utf8
    [IO.Directory]::Move($ready, $destination)
    Write-Output $destination
    if ($env:BEEBRIDGE_OSS_PYTHON) {
        $uploader = Join-Path $windowsRoot '../../scripts/backup_installers.py'
        Invoke-Checked $env:BEEBRIDGE_OSS_PYTHON @('-I', $uploader, $destination) | Out-Host
    }
} finally {
    Pop-Location
    Remove-Item -LiteralPath $stage -Recurse -Force
}
