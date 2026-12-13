# Android 无窗口同步验证

本页记录版本 **138008** 的调度与授权修复，**138011** 的租约过期与生成中断恢复实验，以及 **138012** 的发布前恢复检查。Android 系统测试使用了独立应用 `Saber Worker Probe`。正式交付的 `Saber Drive Dev` 不包含这个测试入口，未打开私人笔记写入开关。

## 为什么需要改登录路径

旧实现让前台启动和 WorkManager 都调用 `attemptLightweightAuthentication`。在项目实际锁定的 `google_sign_in_android` 7.2.20 中，轻量登录走 Credential Manager。Kotlin 的 `getCredential` 在没有 Activity 时返回 `NO_ACTIVITY`。即使设备曾授权，该路径也可能得不到账号。模拟无界面的 Android 引擎后，旧测试预期零次登录界面请求，实际记录了一次。Dart 层可能只返回空账号，界面未必报错。[轻量登录的 API 说明](https://pub.dev/documentation/google_sign_in/latest/google_sign_in/GoogleSignIn/attemptLightweightAuthentication.html)将其定义为尽量减少交互。

Google 的 [AuthorizationClient](https://developers.google.com/android/reference/com/google/android/gms/auth/api/identity/AuthorizationClient) 可以为已授予的权限返回令牌。缺少授权时可能要求用户操作。我们只在用户点击设置页的登录或授权按钮时执行交互。工作任务没有启动登录或确认窗口的分支。

## 账号与权限边界

1. 首次授权时核对登录的 Google 账号和 Drive 返回的用户信息。只请求 `drive.file`。只用 [about.get](https://developers.google.com/workspace/drive/api/reference/rest/v3/about/get) 的 `user(emailAddress,permissionId)` 字段核对身份。该接口接受 `drive.file`。没有增加全盘读取权限。
2. 在应用私有的独立安全存储命名空间保存已验证的 Web 客户端标识、账号 ID、邮箱、Drive 权限主体 ID 和随机会话标识。它们用于找回相同账号，不能单独访问文件。访问令牌只保留在内存，不保存密码、刷新令牌、客户端密钥或新签名材料。没有改动 Nextcloud 的存储或加密策略。
3. 冷启动时先匹配活动账号摘要、客户端标识和加密记录。缺少记录、旧包只有账号摘要、记录损坏或客户项目不同，都不自动选取设备上的其他账号。请在开发版设置中重新明确登录并授权。不会删除笔记或历史队列。
4. 只向 Android 请求该用户已经获得的授权。向锁定的登录平台接口同时传入账号 ID 和邮箱，[禁止弹窗](https://pub.dev/documentation/google_sign_in_platform_interface/latest/google_sign_in_platform_interface/AuthorizationRequestDetails/promptIfUnauthorized.html)。该版本 Android 插件使用 [setAccount](https://developers.google.com/android/reference/com/google/android/gms/auth/api/identity/AuthorizationRequest.Builder) 限定账号。授权回调迟到、令牌已被拒绝、注销或同一账号重新登录都需检查当前会话。
5. 每个新令牌用于文件请求前，核对邮箱及已绑定的 Drive 主体 ID。身份查询收到 401 时只清一次无效缓存并重试一次。身份不符、字段缺失或授权已撤销时停止处理，留待前台核验。[Drive 的用户字段说明](https://developers.google.com/workspace/drive/api/reference/rest/v3/User)指出部分场景会缺少邮箱。遇到这种情况应记录为兼容性问题，不能直接绕过验证。
6. 切换账号或退出时停止当前调度，使旧回调失效，移除本地绑定。再次发布需要匹配有效的活动账号与库。向系统退出登录与撤销 Google 授权是两件不同的操作。不撤销账号其他应用的权限。

## 分层证据

- 回归文件 `test/drive/drive_authorization_test.dart` 使用真实 Dart 登录接口和模拟的系统账号，修复前 7 项通过、1 项失败。修复后 16 项通过。覆盖并发初始化、延迟回调、显式选择优先、退出、换号、空记录、损坏、客户端变化、重复授权的旧会话、撤权、令牌刷新及错误 Drive 用户。另检查了 `about` 请求的字段和模拟安全存储适配器。
- 独立测试活动使用真实 Android 15 AOSP、Flutter 引擎、WorkManager、系统安全存储、SQLite、文件提交、PDFium 和实际 `DriveRuntime.runWorker`。同一测试进程中的 Google 账号、令牌、用户信息、网络可用性和 HTTP 响应均由测试代码模拟。整个实验中模拟器处于飞行模式。它不会读取真实账号、触发授权或向 Google 发送文件。
- 每次先生成一份独立样本，记下 2 项持久任务并预约 25 秒后启动。收到回调后，先模拟离线并检查要求重试，再传入其他账号并检查拒绝。两次检查均不得尝试取令牌或请求测试文件。最后模拟网络恢复，让实际发布逻辑读取安全存储、生成两种文件、核对远端结果并写回版本。回调结束前清除本次合成绑定，读回验证为空。
- 通过 Home 切到后台后，冷启动组只对测试进程执行 `am kill` 并验证旧 PID 消失。没有用强行停止，也没有用命令强制触发 JobScheduler。温启动组不执行进程命令。每次再检查 WorkManager 日志中的成功结果。

| 场景 | 登记到开始执行 | 前台 PID → 工作 PID | 源包 / PDF 字节 | 结果 |
|---|---:|---|---:|---|
| 退出测试进程，第 1 次 | 35.738 秒 | 1891 → 2054 | 9,681 / 30,471 | 两项确认，队列空 |
| 进程仍在 | 25.068 秒 | 2144 → 2144 | 9,681 / 30,471 | 两项确认，队列空 |
| 退出测试进程，第 2 次 | 44.014 秒 | 2298 → 2458 | 9,681 / 30,471 | 两项确认，队列空 |

计时采用同一模拟器日志中 `armed` 和 `dispatched` 两行的时间差，包含系统调度误差。三次账号提示计数均为 0。预约延迟不能当作执行时限。上表对应验证包 `android/worker-*.txt`，均为本次独立探针的结果，不计入 Flutter 全量数字。

## 如何复跑

仅在空白 Android 测试模拟器中运行，准备开发签名并保持离线。构建命令不带真实 Web 客户端、正式库开关或账号参数。示例针对 x86_64。打包输出与常规 APK 共用默认构建位置，先单独保管开发版，完成后重新构建该包。

```sh
flutter build apk --release --build-number=138008 --target scripts/phase6_android_worker_probe.dart --target-platform android-x64
aapt dump badging build/app/outputs/flutter-apk/app-release.apk
```

必须先看到包名 `com.adilhanney.saber.drivedev.workerprobe` 和 `Saber Worker Probe` 标签。探针在任何文件写入前也会检查独立应用目录。安装到专用模拟器后从桌面启动，观察 `SABER_PROBE armed` 日志并按 Home。复现冷启动组时，只结束该探针的后台进程。以下命令中的序列号须指向专用模拟器。

```sh
adb -s <测试模拟器> shell am kill --user current com.adilhanney.saber.drivedev.workerprobe
adb -s <测试模拟器> shell pidof com.adilhanney.saber.drivedev.workerprobe
adb -s <测试模拟器> logcat -v threadtime flutter:I WM-WorkerWrapper:I '*:S'
```

检查 `pending=0 source=1 pdf=1 commits=2 prompts=0` 和系统完成记录。探针使用不依赖实际网络状态的独立一次性任务。日常开发包还有网络、存储空间、账号及用户选项约束。不能由此推断真实断网恢复后系统的唤醒时间。仍需按[验收手册](drive-operations.md)实测 GMS、Google 账号、真实网络、重装、ColorOS 回收、锁屏、省电和系统限制。

## 138011 中断任务的两种调度结果

在 Android 15 AOSP 隔离模拟器上使用同一套工作代码，额外启用以下探针选项。保持飞行模式，独立测试应用从未登录真实账号。该脚本有自己的入口和包名。交付的安装包不包含测试入口。

```sh
flutter build apk --release --build-number=138011 --target scripts/phase6_android_worker_probe.dart --target-platform android-x64 --dart-define=SABER_PREPARATION_PROBE=true
```

1. 创建一份合成笔记和两条任务，领取源包任务，实际写入 SQLite 检查点与 1,048,576 字节的测试残片，验证活跃租约下不能重复领取。残片用程序模拟产生。真实生成到一半时中断进程的实验另见[Linux 对照](drive-preparation.md)。
2. 租约为 120 秒。按最短 130 秒预约一次后台任务，按 Home。冷启动组只对测试进程执行上述 `am kill`，确认旧进程消失。保留进程组不执行这个命令。不强制启动任务，不快进时钟。
3. 核对 Android 调度结果和进程号，分别检查模拟离线、不同账号和恢复联网。校验 `activeBlocked=true`、`scratchEmpty=true`、`groupVerified=true`、两项版本和回执、系统成功记录。两次均只向模拟服务发送 9,681 字节的源包和 30,471 字节的阅读版。未发起交互登录，文件组完整，暂存和队列都为空。

| 场景 | 进程号 | 登记到启动 | 超出预约时间 | 结果 |
|---|---|---:|---:|---|
| 结束后台进程后 | 1775 → 3088 | 232.185 秒 | 102.185 秒 | SUCCESS |
| 原进程留在后台 | 3201 → 3201 | 130.127 秒 | 0.127 秒 | SUCCESS |

冷启动组曾在最早执行时间过去 82.585 秒时显示 `Ready: true`，当时尚未开始执行。测试期间曾在前台运行另一个开发包。没有足够证据判断系统晚调度的具体原因。每种情形仅各测一次，不能据此估计可靠上限。两组仅使用独立探针的条件，真实网络约束和厂商限制会进一步影响结果。

原始记录保存在验证包 `android/worker-preparation-cold-1.txt`、`android/worker-preparation-warm-1.txt`、`android/worker-preparation-schedule.txt`。运行 `python verify-138011.py` 会按模拟器日志时间重新计算结果。

## 138012 在后台拒绝无法恢复的本地版本

在同一专用包上同时传入 `--dart-define=SABER_PREPARATION_PROBE=true` 和 `--dart-define=SABER_RESTORE_CHECK_PROBE=true`。设备开启飞行模式。账号、网络状态和服务端响应是测试替身。系统调度、Dart 后台引擎、Android 加密存储、SQLite、PDFium 和应用私有目录均实际运行。

1. 沿用 1 MiB 中断暂存及 120 秒租约。新任务延迟最少 130 秒。恢复后先发布 v1，校验文件组并清理对应残片。
2. 将一页 PDF 的页面引用修改为第二页。正文和附件完整提交为 v2，字节核验通过。运行发布任务后，两项均停在 `local_format`，模拟端未收到新的媒体请求，v1 的源包没有变化。
3. 另建空目录及 SQLite 库，重建列表，下载 v1、安装并核对文件组。生成正常的 v3，两个输出都保留原文件 ID。再使用另一份空库从 v3 恢复。最终累计 4 次媒体提交、0 项待处理任务、0 个交互授权窗口。包括 v2 在内的三个本地文件组都能通过字节核验。这不能替代真实账号的跨安装测试。

首次运行的汇总脚本报失败。Android 同时调度了以前安装保留的其他样本任务。旧测试逻辑要求每个任务都返回“离线待重试”，没有区分已经失效的样本账号。当前任务稍后完成，但这一轮不用于时间比较。原记录保留为 `android/worker-guard-interference.txt`。改进后的探针对不同账号仍调用实际工作函数，要求它正常结束，而且没有身份查询、授权提示或服务请求。当前账号的断网返回值和完整恢复断言均保留。没有清除应用或杀掉其他样本的任务。

| 复测场景 | 进程号 | 登记到调度 | 比最早时刻晚 | WorkManager 结果 |
|---|---|---:|---:|---|
| 按 Home 后仅结束这个测试包的后台进程 | 2693 → 3813 | 377.991 秒 | 247.991 秒 | SUCCESS |
| 按 Home 后保留进程 | 3975 → 3975 | 130.042 秒 | 0.042 秒 | SUCCESS |

冷启动组超过最早时刻 235.970 秒时，系统报告任务已就绪，尚未执行。随后打开另一款独立的开发应用查看设置时，系统调度了测试进程。同一进程还实际处理了一项已过期的其他账号任务，记录 `retired=true prompts=0 requests=0`。没有执行强制运行命令或调整系统时钟，观察到的先后顺序不足以证明唤醒原因。两组各一次，不能据此设定完成时限。

原始复测记录在 `android/worker-guard-cold-2.txt`、`android/worker-guard-warm-1.txt` 和 `android/worker-guard-schedule.txt`。在验证包中运行 `python verify-138012.py` 可从日志重新计算时间。详见[上传前恢复检查](drive-source-check.md)。
