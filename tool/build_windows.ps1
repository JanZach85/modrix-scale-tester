$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent $PSScriptRoot
Set-Location $repoRoot

flutter build windows --release @args

$releaseDir = Join-Path $repoRoot "build\windows\x64\runner\Release"
$distDir = Join-Path $repoRoot "build\dist\modrix_scale_tester_windows"
New-Item -ItemType Directory -Force -Path $distDir | Out-Null
Copy-Item -Path (Join-Path $releaseDir "*") -Destination $distDir -Recurse -Force

Write-Host "Scale tester build staged in $distDir"
Write-Host "Copy the whole directory to the cash register and run modrix_scale_tester.exe"
