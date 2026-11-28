param(
  [Parameter(Mandatory = $true)]
  [ValidatePattern('^\d+\.\d+\.\d+$')]
  [string]$Version
)
$ErrorActionPreference = 'Stop'
$ProjectRoot = Split-Path -Parent $PSScriptRoot
$Pubspec = Join-Path $ProjectRoot 'pubspec.yaml'
$Workflow = Join-Path $ProjectRoot '.github\workflows\build-installers.yml'
$MainFile = Join-Path $ProjectRoot 'lib\main.dart'
$AndroidBuild = Join-Path $ProjectRoot 'scripts\build_android.ps1'
$WindowsBuild = Join-Path $ProjectRoot 'scripts\build_windows.ps1'

if (-not (Get-Command git -ErrorAction SilentlyContinue)) { throw '未找到 Git，请先安装 Git。' }
$RepoRoot = (& git -C $ProjectRoot rev-parse --show-toplevel 2>$null)
if (-not $RepoRoot) { throw '当前工程还没有 Git 仓库。请先上传到 GitHub 并克隆到本地。' }
$Status = & git -C $RepoRoot status --porcelain
if ($LASTEXITCODE -ne 0) { throw '无法读取 Git 状态。' }
if ($Status) { throw '工作区存在未提交改动。请先提交或备份后再发布，避免脚本覆盖其他工作。' }

$PubText = Get-Content $Pubspec -Raw -Encoding UTF8
$WorkflowText = Get-Content $Workflow -Raw -Encoding UTF8
$MainText = Get-Content $MainFile -Raw -Encoding UTF8
$AndroidBuildText = Get-Content $AndroidBuild -Raw -Encoding UTF8
$WindowsBuildText = Get-Content $WindowsBuild -Raw -Encoding UTF8
$Build = 0
if ($PubText -match '(?m)^version:\s*\d+\.\d+\.\d+\+(\d+)\s*$') { $Build = [int]$Matches[1] + 1 } else { throw '无法解析 pubspec.yaml 中的版本和 build number。' }
$PubText = [regex]::Replace($PubText, '(?m)^version:\s*\d+\.\d+\.\d+\+\d+\s*$', "version: $Version+$Build", 1)
$WorkflowText = [regex]::Replace($WorkflowText, '(?m)^  APP_VERSION:\s*\d+\.\d+\.\d+\s*$', "  APP_VERSION: $Version", 1)
$MainText = [regex]::Replace($MainText, "const String _fallbackAppVersion = '[^']+';", "const String _fallbackAppVersion = '$Version';", 1)
$AndroidBuildText = [regex]::Replace($AndroidBuildText, '(?m)^\$Version = ''[^'']+''', "`$Version = '$Version'", 1)
$WindowsBuildText = [regex]::Replace($WindowsBuildText, '(?m)^\$Version = ''[^'']+''', "`$Version = '$Version'", 1)
Set-Content -Path $Pubspec -Value $PubText -Encoding UTF8
Set-Content -Path $Workflow -Value $WorkflowText -Encoding UTF8
Set-Content -Path $MainFile -Value $MainText -Encoding UTF8
Set-Content -Path $AndroidBuild -Value $AndroidBuildText -Encoding UTF8
Set-Content -Path $WindowsBuild -Value $WindowsBuildText -Encoding UTF8

$Tag = "v$Version"
& git -C $RepoRoot add -- $Pubspec $Workflow $MainFile $AndroidBuild $WindowsBuild
& git -C $RepoRoot commit -m "Release Instax Studio $Version"
if ($LASTEXITCODE -ne 0) { throw '提交版本号失败。' }
& git -C $RepoRoot tag -a $Tag -m "Instax Studio $Version"
if ($LASTEXITCODE -ne 0) { throw "创建标签 $Tag 失败。" }
$Branch = (& git -C $RepoRoot branch --show-current).Trim()
if (-not $Branch) { throw '当前处于 detached HEAD，无法推送版本分支。' }
& git -C $RepoRoot push origin $Branch
if ($LASTEXITCODE -ne 0) { throw '推送分支失败。' }
& git -C $RepoRoot push origin $Tag
if ($LASTEXITCODE -ne 0) { throw '推送版本标签失败。' }
Write-Host "已推送 $Tag。GitHub Actions 将自动构建 APK、Windows 安装包并创建 Release。" -ForegroundColor Green
