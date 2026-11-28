$ErrorActionPreference = 'Stop'
$ProjectRoot = Split-Path -Parent $PSScriptRoot
$FontRoot = Join-Path $ProjectRoot 'assets\fonts'
$LicenseRoot = Join-Path $FontRoot 'licenses'
New-Item -ItemType Directory -Force -Path $FontRoot, $LicenseRoot | Out-Null

function Get-FontFile([string]$Url, [string]$Path, [long]$MinimumBytes) {
  if (!(Test-Path $Path) -or (Get-Item $Path).Length -lt $MinimumBytes) {
    Invoke-WebRequest -Uri $Url -OutFile $Path -UseBasicParsing
  }
  if (!(Test-Path $Path) -or (Get-Item $Path).Length -lt $MinimumBytes) {
    throw "Font download appears incomplete: $Path"
  }
}

# Qingsong: keep all three installed; Qingsong 3 is still used by date numerals.
$QingsongBase = 'https://raw.githubusercontent.com/jasonhandwriting/JasonHandwriting/master'
Get-FontFile "$QingsongBase/JasonHandwriting1.ttf" (Join-Path $FontRoot 'JasonHandwriting1.ttf') 1000000
Get-FontFile "$QingsongBase/JasonHandwriting2.ttf" (Join-Path $FontRoot 'JasonHandwriting2.ttf') 1000000
Get-FontFile "$QingsongBase/JasonHandwriting3.ttf" (Join-Path $FontRoot 'JasonHandwriting3.ttf') 1000000

# LikeJianJianTi / 栗壳坚坚体. Use the published font archive mirror; keep its
# creator and current licensing-system details beside the bundled app assets.
$LikeUrl = 'https://wangchujiang.com/free-font/fonts/%E6%A0%97%E5%A3%B3%E5%AD%97%E5%BA%93/%E6%A0%97%E5%A3%B3%E5%9D%9A%E5%9D%9A%E4%BD%93.ttf'
Get-FontFile $LikeUrl (Join-Path $FontRoot '栗壳坚坚体.ttf') 1000000

# Acy Regular is OFL-1.1. Download its package, extract only the Regular face,
# and include the full license in the application (not as a standalone font sale).
# Acy Regular 已随仓库提交；仅当缺失时才去下载第三方压缩包。
$AcyTarget = Join-Path $FontRoot 'Acy-Regular.otf'
if (!(Test-Path $AcyTarget) -or (Get-Item $AcyTarget).Length -lt 100000) {
  $AcyZip = Join-Path $env:TEMP 'Acy-Font-1.6.zip'
  Get-FontFile 'https://font.doany.cn/fonts/Acy-Font/Acy-Font.zip' $AcyZip 100000
  $AcyTemp = Join-Path $env:TEMP 'InstaxStudio-Acy-Font'
  if (Test-Path $AcyTemp) { Remove-Item $AcyTemp -Recurse -Force }
  Expand-Archive -Path $AcyZip -DestinationPath $AcyTemp -Force
  $AcySource = Get-ChildItem -Path $AcyTemp -Filter 'Acy-Regular.otf' -Recurse | Select-Object -First 1
  if ($null -eq $AcySource -or $AcySource.Length -lt 100000) {
    throw 'Acy font archive did not contain a valid Acy-Regular.otf.'
  }
  Copy-Item $AcySource.FullName $AcyTarget -Force
}
Get-FontFile 'https://raw.githubusercontent.com/lxfly2000/Acy-Font/master/LICENSE.TXT' (Join-Path $LicenseRoot 'Acy-LICENSE.TXT') 3000

Write-Host 'Handwriting fonts ready: Qingsong 1/2/3, 栗壳坚坚体, Acy Regular.' -ForegroundColor Green
