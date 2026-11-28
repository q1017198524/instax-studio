$ErrorActionPreference = 'Stop'
$ProjectRoot = Split-Path -Parent $PSScriptRoot
$StageRoot = Join-Path $env:SystemDrive 'dev\InstaxStudio2817WinBuild'
$Runtime = Join-Path $StageRoot 'runtime_project'
$StageDist = Join-Path $StageRoot 'dist'
$Version = '2.8.18'
$Repository = $env:INSTAX_GITHUB_REPOSITORY

function Invoke-Checked([string]$File, [string[]]$Arguments) {
  & $File @Arguments
  if ($LASTEXITCODE -ne 0) { throw "$File failed with exit code $LASTEXITCODE" }
}

if (-not (Get-Command flutter -ErrorAction SilentlyContinue)) {
  throw 'Flutter SDK was not found. Install Flutter and add flutter\bin to PATH.'
}
& (Join-Path $PSScriptRoot 'download_fonts.ps1')
if ($LASTEXITCODE -ne 0) { throw 'Handwriting font download failed.' }
if (Test-Path $StageRoot) { Remove-Item $StageRoot -Recurse -Force }
New-Item -ItemType Directory -Force -Path $StageRoot, $StageDist | Out-Null

# Build in an ASCII-only temporary path so Unicode/Chinese source-folder names do not
# leak into Flutter, Gradle, or Inno Setup command lines.
Invoke-Checked 'flutter' @('create','--platforms=windows','--org','com.instax.studio','--project-name','instax_studio',$Runtime)
if (Test-Path (Join-Path $Runtime 'test')) { Remove-Item (Join-Path $Runtime 'test') -Recurse -Force }
Copy-Item (Join-Path $ProjectRoot 'pubspec.yaml') (Join-Path $Runtime 'pubspec.yaml') -Force
Copy-Item (Join-Path $ProjectRoot 'lib/main.dart') (Join-Path $Runtime 'lib/main.dart') -Force
Copy-Item (Join-Path $ProjectRoot 'assets_app_icon.png') (Join-Path $Runtime 'assets_app_icon.png') -Force
Copy-Item (Join-Path $ProjectRoot 'flutter_launcher_icons_windows.yaml') (Join-Path $Runtime 'flutter_launcher_icons_windows.yaml') -Force
New-Item -ItemType Directory -Force -Path (Join-Path $Runtime 'assets') | Out-Null
Copy-Item (Join-Path $ProjectRoot 'assets/*') (Join-Path $Runtime 'assets') -Recurse -Force
$MainCpp = Join-Path $Runtime 'windows\runner\main.cpp'
if (Test-Path $MainCpp) {
  $MainCppText = Get-Content $MainCpp -Raw
  $MainCppText = $MainCppText -replace 'L"instax_studio"', 'L"Instax Studio"'
  Set-Content -Path $MainCpp -Value $MainCppText -Encoding UTF8
}

Push-Location $Runtime
try {
  Invoke-Checked 'flutter' @('pub','get')
  Invoke-Checked 'dart' @('run','flutter_launcher_icons','-f','flutter_launcher_icons_windows.yaml')
  Invoke-Checked 'flutter' @('analyze','--no-fatal-infos','--no-fatal-warnings')
  $BuildArgs = @('build','windows','--release')
  if ($Repository) { $BuildArgs += "--dart-define=INSTAX_GITHUB_REPOSITORY=$Repository" }
  Invoke-Checked 'flutter' $BuildArgs
} finally { Pop-Location }

$ReleaseDir = Join-Path $Runtime 'build\windows\x64\runner\Release'
$Exe = Join-Path $ReleaseDir 'instax_studio.exe'
if (-not (Test-Path $Exe)) { throw "Windows executable was not generated: $Exe" }
$PortableName = "InstaxStudio_Windows_Portable_$Version.zip"
Compress-Archive -Path (Join-Path $ReleaseDir '*') -DestinationPath (Join-Path $StageDist $PortableName) -Force

$Iscc = Join-Path ${env:ProgramFiles(x86)} 'Inno Setup 6\ISCC.exe'
if (-not (Test-Path $Iscc)) {
  throw 'Inno Setup 6 was not found. Install Inno Setup 6, then run this script again to create the Setup EXE.'
}
$Packaging = Join-Path $StageRoot 'packaging'
New-Item -ItemType Directory -Force -Path $Packaging | Out-Null
Copy-Item (Join-Path $ProjectRoot 'packaging\windows\installer.iss') (Join-Path $Packaging 'installer.iss') -Force
Invoke-Checked $Iscc @("/DAppVersion=$Version", "/DSourceDir=$ReleaseDir", "/DOutputDir=$StageDist", (Join-Path $Packaging 'installer.iss'))

$Output = Join-Path $ProjectRoot 'dist\windows'
if (Test-Path $Output) { Remove-Item $Output -Recurse -Force }
New-Item -ItemType Directory -Force -Path $Output | Out-Null
Copy-Item (Join-Path $StageDist "InstaxStudio_Setup_$Version.exe") $Output -Force
Copy-Item (Join-Path $StageDist $PortableName) $Output -Force
Write-Host "Windows delivery files created in: $Output" -ForegroundColor Green
