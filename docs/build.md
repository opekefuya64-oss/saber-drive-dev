# 构建与复核 Saber Drive Dev

[返回首页](../README.md) · [Windows 打包与测量](windows-build.md) · [Android 使用与设备检查](drive-operations.md)

只想用软件时，直接下载[预览版](https://github.com/opekefuya64-oss/saber-drive-dev/releases/tag/v1.38.0-drive-preview.1)。GitHub 自动生成的 Source code 压缩包只包含源码，Flutter 子模块需要另行获取。

## 选对版本

| 对象 | 版本与来源 |
| --- | --- |
| 原版 Saber | [`4f965d627ece57d2dcf9c7488a6bd5b7eae30ce0`](https://github.com/saber-notes/saber/tree/4f965d627ece57d2dcf9c7488a6bd5b7eae30ce0) |
| Flutter 子模块 | [`7ba05ddf9b7af365a5d690bd7c42718d74a17a75`](https://github.com/flutter/flutter/tree/7ba05ddf9b7af365a5d690bd7c42718d74a17a75)，Flutter 3.50.2，Dart 3.14.2 |
| Windows 1.38.0+16 | [`v1.38.0-drive-preview.1`](https://github.com/opekefuya64-oss/saber-drive-dev/tree/v1.38.0-drive-preview.1)，包含桌面改动 |
| Android 1.38.0 (138015) | [`drive-dev-android-138015`](https://github.com/opekefuya64-oss/saber-drive-dev/tree/drive-dev-android-138015)，来自桌面改动前的本地提交 `17057670d5eb` |

仓库保留开发提交先后顺序。首个提交导入固定版本的 Saber，后续各提交的 `Source-Commit` 记录原始提交号。阶段报告中的短提交号可用 `git log --all --grep="Source-Commit: 17057670"` 这类命令查找。上游示例签名库和参数文件已从发布历史排除。工作流、Dependabot 与 Pull 配置保存在 `.github/templates/`，推送和打标签不会直接启动这些任务。请先检查任务、权限和输出目标，再决定是否在自己的仓库启用。

## 取源码

下面的示例使用 PowerShell 和 Git for Windows。请在新的构建目录操作。访问私有仓库需要 GitHub 账号已有读取权限。

```powershell
git clone https://github.com/opekefuya64-oss/saber-drive-dev.git
Set-Location saber-drive-dev
git switch --detach v1.38.0-drive-preview.1
git submodule update --init submodules/flutter
$env:Path = "$(Resolve-Path submodules/flutter/bin);$env:Path"
git -C submodules/flutter rev-parse HEAD
flutter --version
flutter doctor -v
```

要重建 APK，请在执行 `git submodule update` 前把 `git switch` 中的标签换成 `drive-dev-android-138015`。Windows 构建准备会改写桌面副本中的两个文件，故两端应各用一个干净检出目录。不同平台首次准备依赖需要网络。保留仓库中的 `pubspec.lock`。

## Android

已用完整 JDK 21、Android SDK Platform 37、Build Tools 36.0.0、NDK 28.2.13676358、CMake 3.22.1、Gradle 9.5.0 和 Rust 工具链构建。让 Flutter 能找到本机 SDK、JDK 与 Cargo。编译目标与最低安装版本分别见 [Gradle 配置](../android/app/build.gradle.kts)。

1. 开发版的 debug 与 release 都使用独立签名。已有开发安装要继续用原开发证书。首次在自己的环境构建时，可在仓库外生成自己的密钥。下面命令会交互式询问密码。请单独备份签名材料。
2. 在未跟踪的 `android/key.properties` 配置 `storeFile`、`storePassword`、`keyAlias` 和 `keyPassword`。Windows 路径使用斜杠，`storeFile` 指向仓库外的绝对路径。默认别名为 `saber-drive-dev`，也可由本机构建环境注入 `SABER_DRIVE_KEYSTORE` 与 `SABER_DRIVE_STORE_PASSWORD`，此时默认同一个密码。
3. 首次生成签名才运行第一段。使用已有证书时直接进行构建。使用自己新生成的证书无法覆盖本项目发布的开发包，不要为此清空设备上的笔记。

```powershell
keytool -genkeypair -keystore "$HOME/saber-drive-dev.p12" -storetype PKCS12 -alias saber-drive-dev -keyalg RSA -keysize 3072 -validity 10000
```

```powershell
flutter pub get --enforce-lockfile
flutter build apk --release --build-number=138015
Get-FileHash -Algorithm SHA256 build/app/outputs/flutter-apk/app-release.apk
```

此命令支持离线笔记功能。发布包在构建时另行注入公开的 Web OAuth 客户端 ID。自行构建也可在设置页输入自己的 ID。使用新的签名时，Google 项目需要匹配新证书的 SHA-1。参照[授权配置](drive-phase-1.md)和[实机步骤](drive-operations.md)，测试只使用生成的示例，不把 OAuth JSON、签名材料或令牌放入仓库。编译路径、时间戳、签名和客户端配置都可能影响最终二进制摘要。

## 验证

在未应用 Windows 专用补丁的干净副本上可执行以下测试。Windows 打包及单独测试请看[桌面构建记录](windows-build.md)。

```powershell
flutter pub get --enforce-lockfile
dart analyze lib test
flutter test --no-pub test/editor_save_generation_repro_test.dart test/note_storage test/drive test/drive_pdf
flutter test --no-pub --concurrency=2 --reporter=expanded
```

部分上游测试依赖外部网络、字体和本机 PDF 渲染环境。测试模拟的 Drive 响应不能替代真实 OAuth 或平板验证。全量测试请将失败项、平台和像素差异与[同环境的对照记录](windows-build.md)比较。不要通过重写 golden 图片让用例变绿。

## 核对下载

打开[预览页面](https://github.com/opekefuya64-oss/saber-drive-dev/releases/tag/v1.38.0-drive-preview.1)，把 `SHA256SUMS.txt` 和所需文件下载到同一个目录。在该目录运行下例，将文件名换成要核对的那一项。

```powershell
$file = 'Saber-Drive-Dev-Windows-Setup.exe'
$expected = Get-Content -LiteralPath SHA256SUMS.txt | Where-Object { $_.EndsWith("  $file") }
if (@($expected).Count -ne 1) { throw 'Expected exactly one matching SHA-256 line' }
$actual = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash
if ($actual -ne $expected.Substring(0, 64)) { throw 'SHA-256 mismatch' }
Write-Output "SHA-256 OK  $file"
```

校验值用于检查下载件是否与发布清单一致，不提供独立的发布者身份证明。Windows 安装包未做 Authenticode 签名。
