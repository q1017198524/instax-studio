$ErrorActionPreference = 'Stop'
$ProjectRoot = Split-Path -Parent $PSScriptRoot
$StageRoot = Join-Path $env:SystemDrive 'dev\InstaxStudio2817AndroidBuild'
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
Invoke-Checked 'flutter' @('create','--platforms=android','--org','com.instax.studio','--project-name','instax_studio',$Runtime)
if (Test-Path (Join-Path $Runtime 'test')) { Remove-Item (Join-Path $Runtime 'test') -Recurse -Force }
Copy-Item (Join-Path $ProjectRoot 'pubspec.yaml') (Join-Path $Runtime 'pubspec.yaml') -Force
Copy-Item (Join-Path $ProjectRoot 'lib/main.dart') (Join-Path $Runtime 'lib/main.dart') -Force
Copy-Item (Join-Path $ProjectRoot 'assets_app_icon.png') (Join-Path $Runtime 'assets_app_icon.png') -Force
Copy-Item (Join-Path $ProjectRoot 'flutter_launcher_icons_android.yaml') (Join-Path $Runtime 'flutter_launcher_icons_android.yaml') -Force
New-Item -ItemType Directory -Force -Path (Join-Path $Runtime 'assets') | Out-Null
Copy-Item (Join-Path $ProjectRoot 'assets/*') (Join-Path $Runtime 'assets') -Recurse -Force

# Make the app label match its launcher icon and startup screen.
$Manifest = Join-Path $Runtime 'android\app\src\main\AndroidManifest.xml'
$ManifestText = Get-Content $Manifest -Raw
$ManifestText = $ManifestText -replace 'android:label="[^"]*"', 'android:label="Instax Studio"'
if ($ManifestText -notmatch 'android.permission.INTERNET') {
  $ManifestText = $ManifestText -replace '(<application\b)', ('  <uses-permission android:name="android.permission.INTERNET" />' + [Environment]::NewLine + '$1')
}
if ($ManifestText -notmatch 'WRITE_EXTERNAL_STORAGE') {
  $ManifestText = $ManifestText -replace '(<application\b)', ('  <uses-permission android:name="android.permission.WRITE_EXTERNAL_STORAGE" android:maxSdkVersion="28" />' + [Environment]::NewLine + '$1')
}
Set-Content -Path $Manifest -Value $ManifestText -Encoding UTF8

$KotlinPath = Join-Path $Runtime 'android\app\src\main\kotlin\com\instax\studio\instax_studio\MainActivity.kt'
New-Item -ItemType Directory -Force -Path (Split-Path -Parent $KotlinPath) | Out-Null
Copy-Item (Join-Path $ProjectRoot 'platform\android\MainActivity.kt') $KotlinPath -Force

# Use AndroidX ExifInterface rather than the limited platform reflection reader.
$GradleKts = Join-Path $Runtime 'android\app\build.gradle.kts'
$GradleGroovy = Join-Path $Runtime 'android\app\build.gradle'
if (Test-Path $GradleKts) {
  $GradleText = Get-Content $GradleKts -Raw
  if ($GradleText -notmatch 'androidx\.exifinterface:exifinterface') {
    $GradleText = [regex]::Replace($GradleText, 'dependencies\s*\{', ('dependencies {' + [Environment]::NewLine + '    implementation("androidx.exifinterface:exifinterface:1.4.2")'), 1)
  }
  Set-Content -Path $GradleKts -Value $GradleText -Encoding UTF8
} elseif (Test-Path $GradleGroovy) {
  $GradleText = Get-Content $GradleGroovy -Raw
  if ($GradleText -notmatch 'androidx\.exifinterface:exifinterface') {
    $GradleText = [regex]::Replace($GradleText, 'dependencies\s*\{', ('dependencies {' + [Environment]::NewLine + '    implementation "androidx.exifinterface:exifinterface:1.4.2"'), 1)
  }
  Set-Content -Path $GradleGroovy -Value $GradleText -Encoding UTF8
} else { throw 'Android app Gradle file was not found.' }

Push-Location $Runtime
try {
  Invoke-Checked 'flutter' @('pub','get')
  Invoke-Checked 'dart' @('run','flutter_launcher_icons','-f','flutter_launcher_icons_android.yaml')
  Invoke-Checked 'flutter' @('analyze','--no-fatal-infos','--no-fatal-warnings')
  $BuildArgs = @('build','apk','--release')
  if ($Repository) { $BuildArgs += "--dart-define=INSTAX_GITHUB_REPOSITORY=$Repository" }
  Invoke-Checked 'flutter' $BuildArgs
} finally { Pop-Location }

$Apk = Join-Path $Runtime 'build\app\outputs\flutter-apk\app-release.apk'
if (-not (Test-Path $Apk)) { throw "Android APK was not generated: $Apk" }
$Output = Join-Path $ProjectRoot 'dist\android'
if (Test-Path $Output) { Remove-Item $Output -Recurse -Force }
New-Item -ItemType Directory -Force -Path $Output | Out-Null
Copy-Item $Apk (Join-Path $Output "InstaxStudio_Android_$Version.apk") -Force
Write-Host "Android APK created in: $Output" -ForegroundColor Green
