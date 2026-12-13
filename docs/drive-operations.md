# Saber Drive Dev 使用与维护

## 先选一个安全的入口

安装 **Saber Drive Dev 1.38.0（138015）**。打开设置，确认 Google Drive test 下方显示 `Saber Drive Dev v1.38.0 (138015)`。138012 及更早版本此处会显示上游构建号 138000，以 Android 实际安装信息为准。不要卸载原版或清除已有数据。

138006 在 Android 15 模拟器中写完立即按 Home 时曾发生渲染线程崩溃，138007 修复这一问题。138008 修正了后台没有窗口时的授权流程。138009 优化了高亮笔迹的绘制，保留原来的笔迹和文件格式。参见[传输期间的书写与滚动对照](drive-foreground.md)。138010 只合并尚未开始发布的过期任务，增加专用测试文件的断点检查。138011 在重试时只清理能核实归属的任务半成品。旧临时目录和本地正本均不动。暂存成品如被替换或缺少摘要，发布将暂停。见[打包中断与完整性保护](drive-preparation.md)。138012 增加了[源包能否恢复的检查](drive-source-check.md)。若待同步版本引用了不存在的 PDF 页面，先保留本地和云端文件，修正后再保存。138013 修正了开发版设置页的版本标识。138014 修正了在课件中插入稿纸后导出页面过宽的问题。138015 修正了在编辑器中恢复和导入混合方向页面时的错位。旧文件若已保存错误的画框，将优先沿用旧框以保护笔迹位置。只用同一开发证书的新包覆盖升级旧开发版。

| 你想做的事 | 打开的位置 | 本版实际行为 |
|---|---|---|
| 在平板写笔记 | Saber Drive Dev 的主页 | 使用本地可靠保存。不会把正式笔记交给 Drive |
| 无账号验证保存和 PDF | 设置 → Google Drive test → 运行本机自检 | 用程序生成的一页数学讲义验证归档、恢复、文字及笔迹。无需网络 |
| 检查平板兼容性 | 同一页 → 检查设备和 Drive 网络 | 只查询本机状态和 Google 公开接口，无文件请求 |
| 验证真实账号 | 同一页 → Google login → Authorize Drive | 只授予 `drive.file`。本版仅能处理独立样本 |
| 看看哪里占空间 | 同一页 → 查看本机笔记占用 | 统计文件长度。不会释放或迁移原件 |
| 验证换机恢复 | 样本同步与恢复 → 重建列表与恢复样本 | 独立读取库先显示缓存。点“从 Drive 重建列表”才访问云端 |

本包名为 `com.adilhanney.saber.drivedev`，启动器显示 **Saber Drive Dev**。应用私有目录与原版分开。安装时如果系统要求卸载原版、清空数据或提示签名不匹配，请停止安装并核对文件。不要把两款应用的自定义笔记路径指向同一目录。同一个库不能同时交给 Nextcloud 与 Google Drive。

### 不登录先检查

1. 打开开发版，进入设置中的 **Google Drive test**。点 **运行本机自检**。整个流程只在临时区工作。
2. 打开 **查看导出的 PDF**。核对英文可选文字、矩阵手写解答、黄色标记、线条位置。合上预览后点 **打开可编辑副本**，只会把测试数据放进开发版的 `Drive Demo` 文件夹。
3. 在样本上画一笔，立即按返回。再打开笔记核对末笔。遇到保存错误时先保留编辑器和本地文件，检查剩余空间。
4. **查看本机笔记占用** 列出正文、附件、预览、版本对象、索引、暂存和其他文件。共享对象按实际文件计一次，正文与可独立读取的附件投影另计。它不计算文件系统块分配、其他应用或独立测试库，扫描过程中发生的保存可能使数字略有变化。

### 导入中文可编辑样本

交付包的 `samples` 目录有两份可编辑源包和三份 PDF，均为程序生成的讲义。

1. 只把 `zh-repeated.sba` 复制到平板的下载目录。开发版保持未登录、独立的本地笔记目录。若已导入过同名样本，请给测试副本改名，避免覆盖。
2. 在 **Saber Drive Dev** 首页点 **＋ → Import note**，选下载目录中的源包。此项会在开发版创建一份本地样本。确认“正交投影”页的黄线盖住“沿垂线投到水平轴上”。写一条下划线，马上返回，重新打开核对。
3. 第 2、3 页分别只有红笔和黄色高亮。第 5 页是横线稿纸。第 7 页仍应没有新下划线。页列表还会显示一张末尾空白页，共 8 页。可另试原顺序的 `zh-ordered.sba`。见[编辑器与旧笔迹实测](drive-editor-pdf.md)。
4. 这些文件仅供本地测试。首次打开个人旧笔记前，另行保留原版和独立备份。不要用云端测试界面选择个人文件。

### 中文阅读版预览

用阅读器打开 `zh-ordered.pdf`，搜索“平行四边形法则”，复制这几个字，检查黄色高亮和四个书签。再打开 `zh-repeated.pdf`，第 2 页应只有红笔，第 3 页应只有高亮。将阅读器调到 100% 后，第 5 页的稿纸应与第 6 页课件左右对齐，尺寸均为 440 × 300 点。重排版未保留书签，部分阅读器在高亮页出现轻微色值差异。见[中文课件核验记录](drive-chinese-pdf.md)。Drive 测试仍只使用应用内生成的独立样本。

### Google 项目与授权

开发包构建时已传入 Web 客户端的公开标识。优先使用已配置的项目和已预填的标识。无需把密码、验证码、OAuth 令牌、Client secret 或签名私钥交给其他人。若更换构建机，按下面的配置核对原有项目，避免重复注册同一 Android 签名组合。

1. 在 [Google Auth Platform](https://console.cloud.google.com/auth/clients) 选中原项目，核对应用受众、Android 客户端及 Web 客户端。确需全新项目时再用 [Personal 配置入口](https://console.cloud.google.com/auth/overview/personal)。Personal 只有创建者能授权，不能与 External 或 Internal 相互切换。它没有外部测试用户的七天令牌规则，仍可能因撤销授权等事件需要重新登录。[Google 的 Personal 说明](https://support.google.com/cloud/answer/15544987?hl=en)
2. 在同一项目启用 [Google Drive API](https://console.cloud.google.com/apis/library/drive.googleapis.com)，核对应用仅请求 [drive.file 文件范围](https://developers.google.com/workspace/drive/api/guides/api-specific-auth)。若提示读取全部云盘，不接受该请求。
3. 核对 Android 包名与开发签名 SHA-1。若提示组合已使用，优先复用或找回原客户端，不能靠删除不明项目解决。

   - 包名为 `com.adilhanney.saber.drivedev`
   - SHA-1 为 `E5:1F:A2:80:BE:FB:E0:4A:41:A7:49:CA:4F:63:4E:5A:A3:BD:CC:0F`
4. 同一项目的 **Web application** Client ID 填入开发版的 **Web OAuth client ID**。Android 使用它作为 `serverClientId`，不把私钥放在 APK 里。[Android 插件配置](https://pub.dev/packages/google_sign_in_android)
5. 在平板点 **Google login**，在系统账号选择器中选择项目创建者账号，再点 **Authorize Drive**。更换项目时先 **Sign out**，保存新的公开标识后完全退出并重开应用。一次服务进程内只初始化一个客户端。

### 升级时的登录与隐私

旧包若已登录过 Google，从 138007 或更早版本升级到 138008 及以上时可能需要重新点击 **Google login** 和 **Authorize Drive**。旧包仅保留的账号摘要不足以恢复无窗口授权。授权失效、系统密钥丢失或身份不符时，任务保留在本地，回到前台核验同一账号。如果账号已记录但授权待核验，先检查网络，再点 **Authorize Drive**。

从 138008 起，首次确认后，应用在独立的系统安全存储中记住登录账号 ID 和邮箱，以及所属客户端、Drive 权限主体 ID 和会话标识。不会持久化 Google 访问令牌。授权范围仍为 `drive.file`，每次使用新令牌前都会验证账号是否正确。退出登录会清除开发版的本地账号绑定。详见[无窗口任务验证](drive-android-worker.md)。普通笔记仍只在本机提交。

### OPPO 真机验收顺序

每一步都只用 `Saber Drive Dev Tests` 中的生成样本，不去修改原版文件或其他云端内容。记录系统版本、网络类型、操作顺序、版本号、错误类别与摘要。公开截图时遮住个人邮箱、文件 ID 和 OAuth 标识。不要截取登录页、令牌或会话链接。

| 场景 | 操作 | 合格条件 |
|---|---|---|
| 环境 | 点“检查设备和 Drive 网络”，核对系统账号选择器 | Play 服务包可见且已启用。公开接口可达，并能另行完成真实登录 |
| 首次授权 | 用同一项目创建者登录，授权后正常退出再启动 | 只申请 `drive.file`。重开后能无提示获取授权，记录 24 小时和超过 7 天后的状态 |
| 目录与文件 | 连点两次 **Create test folders**，再做两次 **Upload sample**、两次 **Update sample**、一次 **Download and verify** | 目录无重复，同一文件 ID 不变，更新版本递增，下载摘要正确 |
| 续传断点 | 成功上传一次后，点 **分块更新样本并暂停**。正常退出，重新启动后点 **续传并下载校验** | 正数偏移说明本次续接了服务端数据。下载长度及摘要一致、ID 不变。偏移 0 或只核对旧回执单独记录 |
| 双输出 | 点两次 **生成或更新样本**，让防抖结束或点 **立即同步** | 目标目录各有一个受管源包和 PDF。两种输出可以分开重试。用手机和电脑打开 PDF，检查搜索与放大 |
| 断网 | 开飞行模式生成样本，同步期间断网并恢复。记录断点与最终回执 | 离线能保存。无手动触发即可重试。恢复同一会话时从服务端已确认偏移继续，最终 ID 和摘要一致 |
| 后台 | 生成后切换应用、锁屏，分别测试普通退出和系统回收 | 记录每次实际完成时间、联网及电池策略。失败时重开应用能从日志继续。系统强制停止单独记录 |
| 外部更改 | 仅改名、挪动或回收测试文件，下次尝试更新 | 显示冲突，保留两端，不静默新建替代物或覆盖外部变化 |
| 双客户端竞态 | 点 **测试双会话提交（新建独立样本）** | 查看两个会话交错后的版本、修订、摘要与响应。始终维持单写入端 |
| 新安装恢复 | 在另一台空白测试设备或全新隔离测试安装中登录同一账号 | 不复制旧索引即可重建列表。点击后按需恢复、断网重开、正文附件和笔迹均可读。严禁通过清除正在使用的应用来模拟 |

设备检查只查询 [Play 服务包的可见状态](https://developer.android.com/training/package-visibility/declaring)、[应用后台限制](https://developer.android.com/reference/android/app/ActivityManager#isBackgroundRestricted())、[省电状态](https://developer.android.com/reference/android/os/PowerManager#isIgnoringBatteryOptimizations(java.lang.String)) 以及 [Drive v3 公开服务描述](https://developers.google.com/workspace/drive/api/reference/rest/v3)。它无法证明 Play 服务完整可用、账号有授权或 ColorOS 会准时执行任务。检查不会修改电池权限、网络、系统签名或安全设置。

### 断点续传如何复测

先点 **Upload sample**，再点 **分块更新样本并暂停**。这两个按钮只使用测试目录中固定的 2,097,189 字节合成文件，不能选取私人文件。上传更新的首块得到确认后暂停，通常可见已收 1,048,576 字节。可退出应用、断网再联网，或在同一账号下重开。不要在暂停期间再次点常规上传按钮，常规按钮也会尝试处理未完成的操作。

重新进入 **Google Drive test**，点 **续传并下载校验**。应用根据服务端当前报告的偏移继续，并重新下载、比对文件长度和摘要。服务端返回的偏移可能比暂停时更小。最终日志不会显示会话链接或令牌。记录相同文件 ID、偏移量、修订和摘要即可。登录、退出会清空屏幕上的旧账号测试日志。

- 偏移大于 0 且验证通过，可以确认该次操作使用了断点。
- 从 0 开始，说明重新传输了完整文件。不能记为续传通过。
- 如果只显示已核对上次提交，说明之前已完成传输，这次不再发送媒体。
- 出现冲突或摘要错误时，保留本地和远端样本。最后一块可能已经发送而会话失效时，客户端会停下，不替它开启另一场覆盖。

这个按钮验证手动暂停的同一次请求序列。双输出任务的自动补传要另外测，使用 **生成或更新样本**，恢复网络后不点 **立即同步**，观察两种版本是否在后台调度或回到前台后自动追上本地版本。不要把手动续传、断线重试和跨版本增量混在一起。

### 如何解读双会话提交检查

除了常规的 `Saber Drive Dev Tests/Saber_Notes`，双会话检查单独使用 `Saber Drive Dev Tests/Commit checks`。每次点击只创建一份全新的几十字节文件，使用两个独立 HTTP 客户端和上传会话。两个会话看见同一版本，有强 ETag 时都在 PATCH 创建会话时发送 `If-Match`。先完成 A，再次核对来源、操作标识和摘要，再尝试较晚完成 B。两个 PUT 的行为与实际上传一致。按钮不接受任意文件 ID。测试文件留在原处，不删除、不重用、不在失败后自动补写。

- 两次提交都被接受且正文成为 B，说明本次旧会话能够覆盖较早完成的 A。
- 有强 ETag 且旧会话返回 HTTP 412，重新读取仍为 A，只能说明本次观测到拒绝。没有强 ETag、提示会话失效或得到其他异常时结论仍不确定。
- 发现第三方内容或修订跳变时停止。任何单次观察都无法证明分布式原子性，不能用它解除单设备编辑边界。

## 保存与后台切换

编辑器不依赖缩略图来确认正文。当前台窗口消失时，后台保存仍然写入本地正文和附件。如果图形上下文已不可用，待编辑器返回前台后再补缩略图。操作系统若在返回前结束进程，本次缩略图可能仍显示旧内容。以实际打开并核验的笔记为准。

源包生成和普通矢量笔迹叠加可由后台任务处理。图片、富文本或纹理铅笔等需要 Flutter 渲染的图层会显示“需要前台渲染”。已生成的完整文件可继续断点上传。还没有完整阅读版时，保留任务及其版本，回到前台再处理，不用缺图的 PDF 替代。

在真实平板上分别测两种退出方式。先写一笔，立即按返回并重开。再写一笔，立即按 Home，等待几秒后返回。检查末笔、缩略图和两个版本的状态。强行停止、系统回收、从最近任务划掉和锁屏是不同场景，不能互相代替。

## 故障与迁移

- **提示修改未保存**。保留当前页面和本机文件。检查存储空间和是否切换过库，排除问题后点保存重试。不要清除数据、卸载、强退或在其他设备继续编辑。
- **提示本机已保存但索引或队列异常**。文件组已经落盘。普通的数据库事务中断可在重新启动和回到前台时补登记。数据库版本过新或损坏需要保全目录再排查。这个提示也能在本次运行的“查看本机笔记占用”中看到。

- **认证异常**。回到设置重新登录并授权同一账号。不要把别的账号指向同一库。Personal 不能用第二个真实账号验收跨账号操作。
- **空间不足**。确认本机及 Drive 的剩余容量。大文件首次导入可能同时存在底稿投影和不可变对象，上传及恢复另有暂存。暂停后任务仍在，避免清除应用数据。
- **远端冲突**。暂停主设备的样本同步，保留本地副本，在 Drive 里另行保存当前远端版本和修订信息。先比较源包、PDF 及最后确认的摘要。未提供强制覆盖按钮或自动合并。只有核对并备份双方、选定唯一主设备后才考虑恢复写入。云端改名可能产生空目录，不会自动删旧目录。
- **本地冲突**。不要删除 `.saber-local-versions`、数字附件或 SQLite 的 WAL。关闭应用前确认是否仍有未保存编辑。保全整个目录后再处理。检测到未知文件内容时保留日志并隔离冲突。其他笔记仍可恢复。数据库丢失时可以从已发布的 head 补建本地条目。数据库损坏或版本过新时不自动清空，以免遗失未确认的上传会话。
- **手动删除**。仅处理明确发起的操作。完成后同名新笔记使用新身份。隐藏版本对象可继续保留，手动删除不能视为安全擦除或立即回收所有空间。确认前不自动清除笔记正本或历史对象。
- **换机**。先在原主设备核对源包和 PDF 均已确认，保留独立备份，再停写。在新设备只读重建、下载并核验后才能切换主设备。当前开发包只支持合成样本云端验证，不能用它替代个人数据备份。

## 从源码构建

固定上游 `4f965d627ece57d2dcf9c7488a6bd5b7eae30ce0`。Flutter 子模块提交 `7ba05ddf9b7af365a5d690bd7c42718d74a17a75` 对应 Flutter 3.50.2 和 Dart 3.14.2。其余环境采用 JDK 21、Gradle 9.5.0、Android compileSdk 37、Build Tools 36.0.0、NDK 28.2.13676358、CMake 3.22.1、Rust 1.97.1。Android 目标包括 armv7、aarch64、x86_64。优先使用本机已配套的开发目录和隔离环境。源码 ZIP 不含 Flutter SDK、第三方二进制缓存、签名库或密码。

为保持直接升级能力，继续使用同一开发证书。构建进程从安全的环境注入 `SABER_DRIVE_KEYSTORE` 和 `SABER_DRIVE_STORE_PASSWORD`，默认别名 `saber-drive-dev`。另支持未纳入版本控制的 `android/key.properties`。未设置签名时不要用随机新证书冒充可升级发行包。已有本机的签名材料留在原位置，不能推送到仓库。

```sh
flutter --version
flutter pub get --enforce-lockfile
dart analyze lib test scripts
flutter build apk --release --build-number=138015
```

设置页允许本机填写 Web Client ID。需要预填时，构建命令可再加 `--dart-define=SABER_DRIVE_WEB_CLIENT_ID=<公开的Web客户端ID>`。构建开发包不传正式库开关。输出为 `build/app/outputs/flutter-apk/app-release.apk`。验证证书后，在目标明确且已授权的单台测试设备上用系统安装器升级，无需卸载。

```sh
apksigner verify --verbose --print-certs app-release.apk
adb -s <测试设备序列号> install -r app-release.apk
```

Android 校验组件 `packages/saber_file_digest` 随源码提供，没有引入第三方原生库或新权限。使用系统 MessageDigest，在单独的后台任务队列中顺序读取 256 KiB 数据块。支持的设备可在离线自检中看到“Android 大文件校验通过”。没有对应插件的引擎沿用 Dart 流式校验。有校验错误会中止，无法用空结果标记成功。

在 Windows 只构建 APK 时，如果其他桌面平台的生成步骤要求符号链接，可在当前构建终端临时设置 `$env:FLUTTER_WINDOWS='false'`、`$env:FLUTTER_LINUX='false'` 和 `$env:FLUTTER_MACOS='false'`。无需改变系统开发者模式。源码 ZIP 展开了仓库内的 12 个符号链接，不带上游的示例签名文件。精确 Git 历史可在本机分支查看，另提供以固定上游为前提的增量 Git bundle。

## 继续验证

固定 Linux 字体、Ghostscript 与运行顺序见 [PDF 验证](drive-phase-3-pdf.md)。下面的脚本使用测试临时区，最后三项大文件验证需要足够空闲空间。正式库测试单独运行，只在未提供 OAuth 标识的 Flutter 测试进程启用模拟写入，不能把测试开关带到实际 APK。

```sh
flutter test --no-pub --concurrency=2 --reporter=expanded
flutter test --no-pub test/drive test/drive_pdf test/note_storage test/editor_save_generation_repro_test.dart
flutter test --no-pub --dart-define=SABER_DRIVE_ACCEPTED=true scripts/phase6_offline_writer_probe.dart
flutter test --no-pub test/android_file_digest_test.dart
dart run scripts/phase4_process_probe.dart
flutter test --no-pub scripts/phase3_course_probe.dart
flutter test --no-pub scripts/phase4_restore_probe.dart
flutter test --no-pub scripts/phase6_draft_probe.dart
```

第三方依赖和版权声明沿用上游。使用已锁定的 `google_sign_in_platform_interface` 3.1.0 直接调用指定账号的无交互授权接口，依赖版本未改变。测试时用模拟服务替代账号与网络。工作任务的独立演练另有专用包名，不能作为开发版日常安装包。

## 从交付包追溯源码

完整包解压到独立空目录后打开 `Saber-Drive-Dev.html`。保留同级文件及 `docs` 子目录。`Saber-SHA256.txt` 按相对路径列出每个文件的 SHA-256。可以从解压目录运行 `sha256sum -c Saber-SHA256.txt`，或在 PowerShell 中运行以下只读检查。

```powershell
Get-Content -LiteralPath .\Saber-SHA256.txt | ForEach-Object {
    $expected, $relative = $_ -split '  ', 2
    if ((Get-FileHash -Algorithm SHA256 -LiteralPath $relative).Hash -ne $expected) {
        throw "校验不符 $relative"
    }
}
```

`Saber-Drive-Dev-Source.zip` 可独立阅读。需要逐个追溯提交时，先使用一份含固定上游提交的独立克隆，再按下列顺序核对和导入增量包。新建的引用只在本机，不推送也不覆盖当前分支。示例假定交付文件就在克隆目录的上一级。

```sh
git cat-file -t 4f965d627ece57d2dcf9c7488a6bd5b7eae30ce0
git bundle verify ../Saber-Drive-Dev.bundle
git bundle list-heads ../Saber-Drive-Dev.bundle
git fetch ../Saber-Drive-Dev.bundle refs/heads/saber-drive-dev:refs/heads/saber-drive-reviewed
```
