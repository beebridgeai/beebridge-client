[CmdletBinding()]
param([Parameter(Mandatory)] [string] $OutputDirectory)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$architecture = [Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture.ToString().ToLowerInvariant()
$png = [IO.Path]::GetFullPath($OutputDirectory)
$null = New-Item -ItemType Directory -Path $png -Force
$qa = Join-Path ([IO.Path]::GetTempPath()) "BeeBridge-UsageCapture-$([guid]::NewGuid())"
$project = 'src/BeeBridge.App/BeeBridge.App.csproj'
$build = @('-p:UsageCapture=true', "-p:ArtifactsPath=$qa\build")
if ($architecture -eq 'x64') { $build += '-p:CETCompat=false' }

Push-Location (Join-Path $PSScriptRoot '../..')
try {
    dotnet restore $project --locked-mode @build
    if ($LASTEXITCODE -ne 0) { throw '截图宿主依赖还原失败' }
    dotnet publish $project -c Release -r "win-$architecture" --no-restore @build -o "$qa\app"
    if ($LASTEXITCODE -ne 0) { throw '截图宿主构建失败' }
    $run = Start-Process -FilePath "$qa\app\BeeBridge.exe" -ArgumentList ('"{0}"' -f $png) `
        -WorkingDirectory "$qa\app" -PassThru -Wait -RedirectStandardError "$png\capture.log"
    if ($run.ExitCode -ne 0) {
        Get-Content "$png\capture.log"
        throw "截图宿主退出码 $($run.ExitCode)"
    }
    Get-ChildItem -LiteralPath $png -Filter '*.png'
} finally {
    Pop-Location
    if (Test-Path -LiteralPath $qa) { Remove-Item -LiteralPath $qa -Recurse -Force }
}
