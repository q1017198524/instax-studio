# Instax Studio 2.8.18 自动构建与发布

## 手动构建

- Android：`build_android.bat`
- Windows：`build_windows.bat`
- 首次构建需要下载授权允许的手写字体资源。

如果希望本地构建产物支持应用内自动检查 GitHub Releases，请在构建前设置：

```powershell
$env:INSTAX_GITHUB_REPOSITORY = 'owner/repository'
```

## 从应用内发布

1. 将完整工程上传到自己的 GitHub 仓库，并确保 GitHub Actions 已启用。
2. 首次正式发布前建立长期使用的 Android release keystore，并设置 Actions Secrets，见 `更新与发布_配置指南_2.8.18.md`。
3. 在已配置仓库地址的 Instax Studio 中打开右上角“应用信息”→“开发者发布”→“打开 GitHub 发布中心”。
4. 在 `Build Instax Studio installers and publish release` 工作流点击 `Run workflow`。
5. 输入三段式版本号（如 `2.8.18`）、更新说明，并保持 `publish_release` 开启。
6. 工作流会自动同步构建包版本，构建 Android APK、Windows Setup EXE 和 Windows 便携 ZIP，最后创建对应的 GitHub Release。

## 本地命令发布（备用）

在 Git 工作区干净且代码已经提交的前提下运行：

```powershell
.\scripts\publish_release.ps1 -Version 2.8.18
```

脚本同步更新源码版本、提交版本变更并推送 `v2.8.18` 标签，随后由同一条 Actions 流水线完成双平台构建和 Release 发布。

## 更新提醒边界

- 应用启动、从后台恢复前台时自动检查；前台持续运行期间每 2 小时检查一次；应用信息页支持手动检查。
- 发现高于本机版本的稳定 Release 后弹出应用内更新提醒；应用信息页读取最近 8 个稳定版本的发布说明。
- 目前不是应用完全退出后的系统推送。后台推送需要 FCM/平台推送服务、设备令牌和安全的服务端发送逻辑。
- Android 下载后由系统确认安装；Windows 由用户运行安装程序。客户端不保存 GitHub 发布 Token。
