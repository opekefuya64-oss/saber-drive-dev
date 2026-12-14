<p align="center">
  <img src="assets/icon/icon.png" width="76" alt="Saber">
</p>

<h1 align="center">Saber Drive Dev</h1>

<p align="center">
  在平板上写，在电脑上读。导出一份能搜到原文的 PDF，另存一份还能接着写的笔记。
</p>

<p align="center">
  <a href="https://github.com/opekefuya64-oss/saber-drive-dev/releases/tag/v1.38.0-drive-preview.1"><strong>下载预览版</strong></a> ·
  <a href="docs/windows-guide.md">Windows 使用指南</a> ·
  <a href="docs/drive-operations.md">Android 使用指南</a> ·
  <a href="docs/build.md">从源码构建</a> ·
  <a href="README.en.md">English</a>
</p>

这是基于 [Saber](https://github.com/saber-notes/saber) 的个人开发版。你可以离线打开一份课件，从读到的那一页开始批注。原 PDF 留在原处，笔迹保存在开发版的独立笔记库中。

> [!IMPORTANT]
> **当前跨设备使用请手动传递 PDF 或 SBA。** Google Drive 只对程序生成的样本开放测试。正式笔记不会自动上传到 Drive，也不会自动从本机卸载。日常阅读、书写和本地备份无需 Google 账号。

## 下载与安装

| 选择 | 适合谁 | 第一次使用 |
| --- | --- | --- |
| [Windows 安装版 · EXE](https://github.com/opekefuya64-oss/saber-drive-dev/releases/download/v1.38.0-drive-preview.1/Saber-Drive-Dev-Windows-Setup.exe) | Windows 10 / 11 x64，日常使用 | 只为当前用户安装，在开始菜单打开 **Saber Drive Dev** |
| [Windows 免安装版 · ZIP](https://github.com/opekefuya64-oss/saber-drive-dev/releases/download/v1.38.0-drive-preview.1/Saber-Drive-Dev-Windows-x64.zip) | 想先试用，或不想安装 | 完整解压，双击 `SaberDriveDev.exe`，保留同目录的 DLL 和 `data` |
| [Android 开发版 · APK](https://github.com/opekefuya64-oss/saber-drive-dev/releases/download/v1.38.0-drive-preview.1/Saber-Drive-Dev-138015.apk) | Android 8.0 及以上，平板手写 | 认准应用名 **Saber Drive Dev**，使用独立默认目录 |
| [中文示例 · ZIP](https://github.com/opekefuya64-oss/saber-drive-dev/releases/download/v1.38.0-drive-preview.1/Saber-Drive-Dev-Samples.zip) | 想先看效果，或验证恢复 | 解压后有一份原稿、两份阅读版 PDF 和两份可编辑 SBA |

Windows `1.38.0+16` 和 Android `1.38.0 (138015)` 均为预览版。Windows 包未做 Authenticode 签名，APK 使用独立开发证书。下载后可对照 [SHA-256 清单](https://github.com/opekefuya64-oss/saber-drive-dev/releases/download/v1.38.0-drive-preview.1/SHA256SUMS.txt) 核验。请保留系统安全设置。若安装时要求卸载原版、删除数据或更换签名，请停止安装。

## 看一页真实的导出结果

| 原始课件 | Saber 批注后导出的 PDF |
| :---: | :---: |
| ![向量加法原始页，中文标题与平行四边形矢量图](docs/media/zh-original.png) | ![同一页上增加红色笔迹与黄色高亮，原图与文字位置保持不变](docs/media/zh-ordered.png) |

上图取自示例中的同一页。打开 `zh-ordered.pdf`，搜索并复制 **平行四边形法则**，再放大箭头和虚线看边缘。示例的中文文字层和矢量图保留下来，红笔和高亮叠在上面。扫描件没有文字层时无法直接搜索，本版不做 OCR。

[查看中文、裁剪、旋转及书签的验证结果](docs/drive-chinese-pdf.md) · [查看混排页面与旧笔迹的兼容性](docs/drive-editor-pdf.md)

## 第一次使用

### 在电脑上给课件做批注

1. 点 **打开 PDF**。阅读时用 `F3` 搜索原文，点底部页码跳页。只阅读不会把整份课件导入笔记库。
2. 到想写的那页，点右上角 **新建批注副本**。写完按 `Ctrl+S`，之后从 **最近笔记** 继续。再次新建会生成另一份副本。
3. 按 `Ctrl+Shift+S` 打开导出菜单，将文件存到笔记库之外。给同学看选 **PDF**，以后还要接着写选 **SBA**。重要笔记建议两份都留。

### 从平板带到电脑

1. 平板上先用 **设置 → Google Drive test → 运行本机自检** 生成练习页。点 **打开可编辑副本**，画一笔，返回后再打开，确认最后一笔还在。
2. 在平板导出完整 `.sba`，把文件复制到电脑。也可以直接用中文示例中的 `zh-repeated.sba` 试做恢复。
3. 电脑打开 **阅读与恢复 → 从 .sba 恢复副本**，核对底稿、页序和笔迹。恢复出来的副本独立保存，两台设备上的改动不会自动合并。

## 哪些文件值得留

| 文件 | 用途 | 容易忽略的细节 |
| --- | --- | --- |
| `.pdf` | 跨平台阅读、搜索、打印 | 保留能阅读的页面，不能代替完整可编辑备份 |
| `.sba` | 换机、归档、继续编辑 | 包含笔记正文和必要附件，建议留一份在独立位置 |
| `.sbn2` 与同名附件 | Saber 日常本地存储 | 单独复制正文可能丢失底稿。请在应用内重命名、移动和导出 |

Windows 笔记默认保存在 `%LOCALAPPDATA%\SaberDriveDev\Notes`。安装版与免安装版共用这个位置，拷走程序目录不会带走笔记。Android 的包名为 `com.adilhanney.saber.drivedev`。两端均应让开发版和原版使用不同的笔记目录。

首次创建大型课件的批注副本，需要给正本、不可变版本和临时操作留出空间。后续只增添笔迹时会复用未变化的底稿。在本机 300 页、约 200 MiB 的合成课件测试中，增加一笔的进程写入量中位数约 97 KiB。重新导出的 SBA 仍是一份完整文件。[查看三档课件的测量方法和原始数据](docs/windows-build.md)

## 同步与恢复的边界

- **本地保存**　编辑器按序列化时的编辑代次确认保存。写盘时新增的笔迹会继续保存。正文与附件由持久日志、摘要和不可变版本共同保护，重启时检查未完成的操作。
- **Android 样本测试**　可在 `Saber Drive Dev Tests` 下验证 Source 与 PDF 分别发布、断点续传和按需恢复。使用 `drive.file` 范围。同一笔记库只能选择一个云后端。
- **Windows 样本测试**　客户端只发出读取 Drive 文件的请求。`drive.file` 本身允许写入。Windows 导入后的本地副本不会回传。
- **仍待实测**　真实 Google 登录与长期续期、Drive 最终提交时的并发条件、OPPO 平板后台恢复和真实换机均未验收。设计上只有一台主设备写入。远端修订异常或提交结果不明时暂停覆盖，保留双方数据。

## 开发与验证

| 想了解 | 从这里开始 |
| --- | --- |
| 构建、版本、签名与自测 | [构建指南](docs/build.md) · [Windows 打包、性能与测试对照](docs/windows-build.md) |
| 本地保存、SQLite、崩溃恢复 | [保存协议与队列](docs/drive-phase-2.md) · [保存竞态回归测试](test/editor_save_generation_repro_test.dart) |
| PDFium 叠加笔迹 | [导出实现](lib/data/drive_pdf/) · [保真验证](docs/drive-phase-3-pdf.md) |
| Google Drive 与后台任务 | [配置与真机步骤](docs/drive-operations.md) · [断网与续传](docs/drive-reconnect.md) · [恢复流程](docs/drive-phase-4-restore.md) |
| 已测范围和限制 | [Android 集成报告](docs/drive-phase-6.md) · [Windows 测试记录](docs/windows-build.md) |

Linux 全量复测通过 615 项，另有 6 项与原版一致的 PDF 图像对比失败。Windows 全量测试通过 558 项、跳过 14 项，47 项图像对比失败也出现在同环境的开发基线中。两组结果分别记录，未更换参考图或放宽阈值。

## 来源与许可

感谢 [Saber 团队和贡献者](https://github.com/saber-notes/saber/graphs/contributors)。本项目基于 [Saber `4f965d627ece`](https://github.com/saber-notes/saber/tree/4f965d627ece57d2dcf9c7488a6bd5b7eae30ce0) 独立开发，沿用 [GNU GPL v3](LICENSE.md)。本仓库的预览包由个人维护。需要官方版本请到 [Saber 官方发布页](https://github.com/saber-notes/saber/releases)。
