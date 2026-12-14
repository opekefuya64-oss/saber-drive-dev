# Windows x64 构建与验证

[使用说明](windows-guide.md) · [版本与源码](build.md) · [原始测量 CSV](windows-measurements.csv) · [回到首页](../README.md)

本次交付为 **Saber Drive Dev 1.38.0+16**。可执行文件名为 `SaberDriveDev.exe`，Windows 文件版本为 `1.38.0.16`。安装程序按用户安装，使用独立的 AppId、窗口互斥量和笔记目录。不会注册原版的文件关联。

## 先看测试结论

| 运行环境 | 通过 | 跳过 | 失败 | 说明 |
| --- | ---: | ---: | ---: | --- |
| 原版 Saber，固定 Linux 环境 | 320 | 0 | 6 | 保留最初的 PDF golden 基线 |
| 当前开发版，Linux / WSL 复测 | 615 | 0 | 6 | 同 6 个文件，逐项差异比例与原版相同 |
| 桌面开发前的 `17057670`，Windows 第二次对照 | 524 | 14 | 53 | 47 项图像差异，另有 6 项文件系统等异常 |
| 当前开发版，Windows 完整套件 | 558 | 14 | 47 | 失败项均已在 Windows 对照中出现 |
| Windows 保存与恢复等定向回归 | 67 | 0 | 0 | 覆盖目录监听、关闭等待、文件组、后端隔离、阅读器、导出与 Drive 样本读取 |

表中 Windows 与 Linux 运行条件不同。Windows 对照使用同一个桌面依赖处理步骤和相同的 Flutter 环境。按测试文件、测试名和同名顺序比对最终结果，计数不包含重试日志。Windows 失败包含 16 项 SBN 明暗外观、11 项截图、6 项浏览页、5 项字体和 9 项其他界面比对。两轮日志中有明确差异百分比的 38 张图片数值相同。未将这些 Windows 结果计入 Linux 的 6 项 PDF 基线。

早期复跑出现过公开网络请求异常、文件句柄未及时释放、负载下超时和目录监听中断。最后一次完整运行未再出现这些额外失败。对目录切换问题增加了[独立回归用例](../test/windows/windows_close_test.dart)，没有修改图片基准或比较阈值。`dart analyze lib test` 通过。

<details>
<summary>展开 Linux 的 6 项原版 PDF 差异</summary>

| 输入 | 最初原版 | 本次复测 |
| --- | ---: | ---: |
| `v18_pencil.sbn2` | 1.52% | 1.52% |
| `v19_pens.sbn2` | 1.97% | 1.97% |
| `v19_quill_languages.sbn2` | 1.95% | 1.95% |
| `v19_separate_assets.sbn2` | 1.07% | 1.07% |
| `v6_stress_test_179.sbn` | 1.74% | 1.74% |
| `v9_quill.sbn` | 2.09% | 2.09% |

不同字体、渲染器和启动顺序下的调查保留在 [PDF 验证记录](drive-phase-3-pdf.md) 中。

</details>

## 大型课件

[测试代码](../test/windows/windows_pdf_note_test.dart) 在 Windows Flutter 测试进程中生成带图形、裁剪和旋转的 PDF，创建可编辑副本，增加笔迹，导出完整 SBA 和阅读版 PDF，再恢复并检查内容。每档运行三次，以下各列分别取中位数。[九组原始数据](windows-measurements.csv) 保留了文件字节数、进程写入计数、耗时和进程峰值内存。

| 课件规模 | 建立副本 | 增加一笔并提交 | 增笔写入量 | 笔记库净增加 | SBA 归档 | 导出 PDF | 从 SBA 恢复 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 约 20 MiB · 100 页 | 836 ms | 56 ms | 33,723 B | 16,910 B | 611 ms | 435 ms | 903 ms |
| 约 100 MiB · 200 页 | 3,649 ms | 49 ms | 66,326 B | 33,211 B | 2,892 ms | 1,833 ms | 3,704 ms |
| 约 200 MiB · 300 页 | 7,152 ms | 50 ms | 98,926 B | 49,511 B | 5,682 ms | 3,876 ms | 7,326 ms |

- 初次创建时，底稿正本和不可变对象各存一份。三档初次写入计数约为 42.1、209.5 和 419.2 MB。以后仅增笔可复用附件。200 MiB 档的完整 SBA 仍有 209,457,352 字节。Windows 没有上传这些文件。
- 写入量取自 `GetProcessIoCounters` 的进程逻辑计数，可能包含非文件 I/O。它不能说明 SSD 的物理写入量。进程峰值 RSS 包含 Flutter 测试框架和此前操作，三档中位数约为 480、511 和 606 MiB。
- 这些耗时描述一次存储操作，不能用于推算笔尖延迟、掉帧率、OPPO 平板性能或真实网络流量。暂存峰值、存储设备写放大和长时间手写仍需独立测量。

## 在 Windows 上构建

使用[构建指南](build.md)准备新的桌面检出目录和固定 Flutter 子模块。常规开发机需要 Visual Studio 2022 的“使用 C++ 的桌面开发”、Windows SDK、CMake、Ninja、NuGet、Git Bash、Python 3、Rust MSVC 和 Inno Setup 6。

本机实际走的是隔离的 MSVC 工具链，使用编译器 19.44.35230、Windows SDK 10.0.26100.6584、CMake 4.3.1、Ninja 1.13.2、NuGet 6.14、Rust 1.97.1、Inno Setup 6.7.4。为让工具找到未注册的编译器，本机只在独立构建工具副本中做了路径适配。下面是面向已安装 VS 2022 的标准构建步骤。GitHub 托管 runner 路径尚未执行。

先在桌面专用副本中运行 Git Bash。上游脚本会修改 `pubspec.yaml` 和 `lib/data/file_manager/file_manager.dart`，仅移除桌面不需要的移动端权限依赖。

```bash
bash patches/pre/remove_permission_handler.sh
```

回到同一目录的 PowerShell，确认使用仓库子模块的 Flutter。

```powershell
$env:CMAKE_POLICY_VERSION_MINIMUM = '3.10'
$env:RUSTUP_TOOLCHAIN = '1.97.1-x86_64-pc-windows-msvc'
rustup toolchain install $env:RUSTUP_TOOLCHAIN --profile minimal
flutter pub get
flutter build windows --release --no-pub --build-name=1.38.0 --build-number=16 --dart-define=UPDATE_CHECK=false --dart-define=FLUTTER_BUILD_NAME=1.38.0 --dart-define=FLUTTER_BUILD_NUMBER=16
dart analyze lib test
flutter test --no-pub test/windows
flutter test --no-pub --concurrency=1 --dart-define=WINDOWS_PDF_METRICS=true test/windows/windows_pdf_note_test.dart
```

## 打包与安装验证

使用 [package_drive_windows.py](../scripts/package_drive_windows.py) 和[开发版 Inno 脚本](../installers/drive_dev_windows.iss)。仅使用完整 Release 目录、VS 2022 随附的 x64 VC143 可再发行运行库和匹配的 PDFium 8125 许可包。脚本校验 PE 架构、程序身份、运行库签名、PDFium 和 SQLite 摘要、原生资产清单及 ZIP 内容。若上游更换文件，请先审查新版，不要直接跳过校验。

下面的 PowerShell 示例使用新暂存目录，并要求 `dist` 中没有同名输出。版本固定的模板也可在 GitHub 源码的 `.github/templates/workflows/windows.yml` 中查看。

```powershell
$ErrorActionPreference = 'Stop'
$vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
$iscc = Join-Path ${env:ProgramFiles(x86)} 'Inno Setup 6\ISCC.exe'
$vs = & $vswhere -version '[17.0,18.0)' -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
if (!$vs -or !(Test-Path -LiteralPath $iscc)) { throw 'VS 2022 or Inno Setup missing' }
$crt = (Get-Item "$vs\VC\Redist\MSVC\*\x64\Microsoft.VC143.CRT" | Sort-Object FullName -Descending | Select-Object -First 1).FullName
$temp = New-Item -ItemType Directory -Path (Join-Path $env:TEMP ([guid]::NewGuid().ToString()))
$zh = Join-Path $temp.FullName 'ChineseSimplified.isl'
$tgz = Join-Path $temp.FullName 'pdfium-win-x64.tgz'
Invoke-WebRequest 'https://raw.githubusercontent.com/jrsoftware/issrc/refs/heads/main/Files/Languages/ChineseSimplified.isl' -OutFile $zh
if ((Get-FileHash $zh).Hash -ne 'E0B0B350E2245F3C5E65586DFE43D574F6E7F06F2261149ABA284954B3FC9A8D') { throw 'Review changed messages' }
Invoke-WebRequest 'https://github.com/bblanchon/pdfium-binaries/releases/download/chromium/8125/pdfium-win-x64.tgz' -OutFile $tgz
python scripts/package_drive_windows.py --release build/windows/x64/runner/Release --crt "$crt" --iscc "$iscc" --chinese "$zh" --pdfium "$tgz" --out dist
```

本地验证覆盖独立目录试装、同版本覆盖安装、拒绝无关文件目录、启动应用和内置讲义阅读。实际运行中用 `F3` 和放大镜找到匹配内容。重复打包的 ZIP 内 99 个文件与试装包逐字节相同。压缩包与安装程序本身包含时间信息，使用[首次试装包的校验值](https://github.com/opekefuya64-oss/saber-drive-dev/releases/download/v1.38.0-drive-preview.1/Saber-Windows-SHA256.txt)核对下载件。

## 仍待实测

Windows OAuth 浏览器回调、真实账号文件可见性、刷新授权的长期行为和跨设备恢复尚未通过真实联调。关于桌面 OAuth 选择、只读限制和本地密钥保存，见[使用说明](windows-guide.md)。请继续保留备份，自动卸载保持关闭。
