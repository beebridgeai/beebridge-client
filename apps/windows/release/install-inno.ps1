[CmdletBinding()]
param([Parameter(Mandatory)] [string] $Destination)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (-not $IsWindows) { throw 'Inno Setup requires Windows.' }
if (Test-Path -LiteralPath $Destination) { throw "Inno Setup destination already exists at $Destination." }

$setup = Join-Path ([IO.Path]::GetTempPath()) ('BeeBridge-Inno-' + [guid]::NewGuid().ToString('N') + '.exe')
$url = 'https://github.com/jrsoftware/issrc/releases/download/is-7_1_1/innosetup-7.1.1-x64.exe'
$sha256 = '8a5a6711c3766a6e5fb74f280ba0e3551e719ce94538d901fdbd1f8f9920b3f0'
try {
    Invoke-WebRequest -Uri $url -OutFile $setup
    if ((Get-FileHash -LiteralPath $setup -Algorithm SHA256).Hash -ne $sha256) {
        throw 'The Inno Setup download did not match the pinned SHA-256.'
    }
    $arguments = @('/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', '/SP-', '/CURRENTUSER', '/PORTABLE=1', ('/DIR="{0}"' -f $Destination))
    $process = Start-Process -FilePath $setup -ArgumentList $arguments -Wait -PassThru
    $compiler = Join-Path $Destination 'ISCC.exe'
    if ($process.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $compiler -PathType Leaf)) {
        throw "Inno Setup installation failed with exit code $($process.ExitCode)."
    }
    Write-Output $compiler
} finally {
    Remove-Item -LiteralPath $setup -Force -ErrorAction SilentlyContinue
}
