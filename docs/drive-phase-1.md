# Saber Drive Dev · Phase 1

## 安装标识和基线

- 开发分支为 `saber-drive-dev`。固定上游 Saber 为 `4f965d627ece57d2dcf9c7488a6bd5b7eae30ce0`，Flutter 为 `7ba05ddf9b7af365a5d690bd7c42718d74a17a75`。
- Android 包名为 `com.adilhanney.saber.drivedev`，桌面图标名称为 **Saber Drive Dev**。开发 APK 使用 Phase 0.5 已生成的稳定开发证书。签名证书 SHA-1 为 `E5:1F:A2:80:BE:FB:E0:4A:41:A7:49:CA:4F:63:4E:5A:A3:BD:CC:0F`。
- 原版 APK 的包名是 `com.adilhanney.saber`。对两个 APK 的合并清单检查显示 ContentProvider authority 无交集。本阶段只检查构建产物，Android 同时安装仍需真机检查。
- 构建时由本机注入 `SABER_DRIVE_KEYSTORE` 与 `SABER_DRIVE_STORE_PASSWORD`，或使用本机未跟踪的 Android `key.properties`。升级开发版时保留同一包名和证书，开发版已关闭原版发布渠道的 APK 更新提示。应用仍采用独立的 Android 私有目录，验证时保持默认笔记目录。
- 原版 APK、原版报告和 WSL 原版测试 JSON 有独立副本。原版 APK SHA-256 为 `A42487352F6EF7AD4226D5C8DA2B28507951D5B12401022277869F87AFCA070D`。

## Google Cloud OAuth 设置

Google 的 Personal 用户类型支持建立 Android 和 Web OAuth 客户端，由项目创建账号使用，且免除 External Testing 的七天测试令牌过期规则。当前未用真实账号验证 Personal 与 Android 登录、增量授予 `drive.file` 或跨天静默授权的端到端行为。测试页在前台尝试静默恢复，Google 要求 UI 时重新点击授权。后台授权及应用长期运行需要单独实测。 [Google Auth Platform 的 Personal 模式](https://support.google.com/cloud/answer/15544987?hl=en) · [google_sign_in_android 配置](https://pub.dev/packages/google_sign_in_android)

1. 在浏览器中使用将来在平板上使用的 Google 账号创建一个独立项目，例如 **Saber Drive Dev**，并将 Google Auth Platform 用户类型设为 Personal。 [Personal 模式设置](https://console.cloud.google.com/auth/overview/personal)
2. 选中这个项目，到 [Drive API 页面](https://console.cloud.google.com/apis/library/drive.googleapis.com) 点击 **Enable**。在 Google Auth Platform → Data Access 添加 `https://www.googleapis.com/auth/drive.file`。Saber 请求的 Drive 权限只有这一项。 [Drive OAuth 权限](https://developers.google.com/workspace/drive/api/guides/api-specific-auth)
3. 在 [OAuth Clients](https://console.cloud.google.com/auth/clients) 创建 **Android** 类型客户端。填写包名 `com.adilhanney.saber.drivedev` 和上面的证书 SHA-1，保持两个客户端都在同一个项目里。
4. 在同一页再创建 **Web application** 类型客户端。Android 插件以它的 **Client ID** 作为 `serverClientId`。此实现无 Web 回调和站点，控制台允许时将 JavaScript origins 和 redirect URIs 留空。应用界面只接收以 `.apps.googleusercontent.com` 结尾的 Web Client ID。
5. 在平板打开 **Saber Drive Dev → Settings → Google Drive test**。粘贴 Web Client ID，点击 **Google login**，用项目创建者账号登录，再点击 **Authorize Drive**。预先打包的方式是构建时添加 `--dart-define=SABER_DRIVE_WEB_CLIENT_ID=<Web_client_ID>`。应用无需 Client secret、账号密码或任何手动复制的令牌。
6. 如需替换 OAuth 项目，先在测试页 **Sign out**，输入新 ID 并点击 **Google login** 保存，然后完全退出并重新打开开发版。测试日志和续传状态按 OAuth 客户端与 Google 账号组合隔离。

一个 Personal 项目只能由其创建者授权。第二账号实测需要专门的多测试用户项目。正式个人使用优先保留 Personal。如果实际设备验证发现该组合不可用，再评估仅请求 `drive.file` 的 External Production 项目并遵循控制台要求，或在适用的同一 Workspace 组织内使用 Internal。External Testing 适合短期双账号验收。

## OPPO 平板验收

1. 保留原版。把交付的 APK 安装到平板。如果已启用开发者选项与 USB 调试，也可用 `adb install -r <APK>`。核对应用列表中两款均可打开，测试开发版默认目录，避开原版笔记目录和私人文件。测试期间保持系统安全配置。
2. 确认 Google Play 服务已启用、系统能添加 Google 账号、浏览器能打开 Google Drive。按上面的 OAuth 步骤登录并授权，记录是否存在 Google Play 服务、账号或网络问题。
3. 连按两次 **Create test folders**，每次 Source ID 应相同。Google Drive 中应有独立的 `Saber Drive Dev Tests/Saber_Notes/{Source,PDF}`。
4. 点击 **Upload sample** 两次，再点击 **Update sample** 两次。样本约 2 MiB。检查 `fileId` 始终相同。重复创建读取原版本，更新则产生版本和校验值变化。用 **Download and verify** 核验长度、Drive 校验值和原样本 SHA-256。
5. 上传或更新进行中关闭网络。网络恢复后重新打开测试页并点击同一操作，检查同一 ID 恢复。在测试专用目录中，另一次测试可退出进程后重开，以验证本地日志记录与上传会话的恢复。Phase 1 的恢复入口由页面操作触发。
6. 在 Drive 网页只移动、重命名或删除此生成样本。回开发版点击 **Update sample** 或 **Download and verify**，应报告 conflict，既有 ID 不应被替换为新文件。把测试样本放回原位不会回退 Drive 版本，后续测试可使用另一个测试项目。
7. 在仍授权的情况下重启开发版，验证状态是否静默恢复。随后在 Google 账号的应用连接管理中撤销测试项目权限，复测授权提示和重新授予，并在 8 天后复测一次。应用退出后自行补传、OPPO 系统回收及后台任务按后续阶段的真机用例记录。
8. 多账号项目里依次用两个账号走上述步骤。分别记录目录与样本 ID，再切回首账号验证回到原测试文件。Personal 的第二账号拒绝本身也应单独记录。

测试日志仅显示动作、错误类别/状态、生成文件的 ID、版本及摘要。上传会话 URI 属于应用私有状态。分享截图前可裁掉顶部的 Web Client ID 和无需排查的文件 ID。

## Drive 测试与并发边界

- 最终版本在 WSL 完整 Flutter 测试中有 336 项通过，6 项失败。逐项比较确认失败均为原版 PDF golden，完整测试中的差异幅度也与原版一致。阶段新增的 15 项 Drive 模拟测试和 1 项实际保存路径复现全部通过。变更范围内 Dart 分析与格式检查通过。Windows 主机的 Flutter 测试依赖仍受本机原生编译器配置限制。
- 客户端调用 Drive v3，先在账号私有日志保存预分配 ID，再创建目录或二进制文件。分块上传持久化会话地址，读取 308 的 Range 决定下一块。完成状态由稳定 ID、唯一操作标记和摘要共同确认。遇到已知版本变化、删除、取消共享或无法确认元数据时停下。
- 模拟测试覆盖重复目录、稳定 ID、重复创建、原位更新、最后响应丢失、断网和进程重建、过期会话、授权失效、下载校验、损坏下载清理、限流、账号隔离、外部修改和删除，以及两种最终提交语义。运行 `flutter test test/drive`。
- 续传复用同一次未完成传输的数据范围。成功后的新版本仍上传完整内容。测试页只处理生成样本，没有后台任务，未接入编辑器、正式 Source/PDF 或用户账号中的现有文件。卸载后恢复、批量恢复、冷数据卸载和附件去重均不在这一阶段。
- 文件元数据有强 ETag 时在 PATCH 开启会话时发送 `If-Match`，发送最后一个分块前重读版本。模拟服务演示，如果条件只在会话开启时验证，外部写入仍能抢在最后 PUT 之前。真实 Drive 是否在最后 PUT 执行原子条件提交尚未验证。 [Drive 可恢复上传](https://developers.google.com/workspace/drive/api/guides/manage-uploads) · [files.update](https://developers.google.com/workspace/drive/api/reference/rest/v3/files/update)
- 正式自动写入前，建议一台设备持有写入资格，其余设备只读。下载和校验旧版本后再尝试写入，保留独立版本备份和本地不可变快照，冲突时冻结发布、保留两份数据并提示人工选择。若真实 Drive 证实无法保护同 ID 最终提交，正式 Source 应先采用不可变版本文件，等安全发布方案验证后再启用原位覆盖。

## 保存代次技术验证

`test/editor_save_generation_repro_test.dart` 在真实 Editor 的 `.sbn2` 已序列化、异步写入刚开始时加入第二笔，随后读回文件。磁盘有一笔，内存有两笔，保存标记却为已保存。该测试刻画现有问题，修复后应改为断言新笔保持待保存，且下一次提交包含两笔。运行 `flutter test test/editor_save_generation_repro_test.dart`。

Phase 2 先修复保存边界。把可保存的编辑代次与正文和附件绑定，用独立的提交记录恢复中断的跨文件写入，为退出提交提供可等待的完成信号，并只向云端发布校验成功的不可变快照。退出等待、断电/杀进程恢复、文件 I/O 故障与前台书写延迟需要另外验证。大型课件分别记录 20、100、200 MB 的额外写入量、临时空间、源包生成时间和流量，按开销合并发布。

## PDFium 技术验证与 golden 记录

- `scripts/phase1_pdfium_overlay.py` 在合成底稿上调用 Saber 当前的 PDFium chromium_8125，在原页面对象上增加矢量路径和半透明高亮。独立验证了三页原文字可提取、原矢量保留、叠加矢量存在、页框与顺序保留，旋转覆盖 0°、90°、270° 和偏移 CropBox。输入 2,154 字节，输出 3,624 字节。Ghostscript 96 dpi 渲染的叠加区域外最大单通道像素差为 1/255。交付包括原 PDF、叠加 PDF 和渲染预览。
- 当前样本笔迹为合成路径。Saber 现有 PDF 导入保留原 PDF 资源与页索引，现有 PDF 导出器可生成普通笔的矢量轮廓。下一步可用 `pdfrx_engine` 的 `useNativeDocumentHandle` 将实际笔迹按底稿变换写入 PDFium，分别验证编辑器的缩放、裁剪、页面增删及顺序、笔刷和文本/图片。大件文件的耗时、内存、字体、链接/表单、加密或签名 PDF 均有待验证。现阶段未改变应用的 PDF 导出行为。
- 脚本的 `generate` 和 `verify` 步骤需要 `pypdf==7.3.1` 和 `reportlab==5.1.3`。依次在输出目录上运行 `generate`、`overlay --library <libpdfium.so>`、`verify`。用 Ghostscript `-dUseCropBox -sDEVICE=png16m -r96 -dTextAlphaBits=4 -dGraphicsAlphaBits=4` 渲染原件及输出，命名为 `source-%d.png` 与 `overlay-%d.png`。对渲染目录运行 `verify-render` 校验标记覆盖范围以外的像素。
- 原版 WSL 完整测试是 320 通过、6 项 PDF golden 差异。六个基准样本为 `v18_pencil`、`v19_pens`、`v19_quill_languages`、`v19_separate_assets`、`v6_stress_test_179`、`v9_quill`。同环境独立 PDF 子集也命中这六项，差异区间分别约 1.07%–2.09%（完整运行）与 16.08%–37.95%（PDF 子集）。幅度存在未定位的环境或运行状态依赖。基准图和阈值保留。
- 上游同一 fixture 的预览 golden 会调用 `tester.loadAssets` 并载入 Dekko，PDF golden 则直接生成 PDF，再交给 Ghostscript。因此应分别控制前序测试的字体加载和测试进程状态，再比较完整测试与 PDF 子集。当前它们只是调查线索。原版和开发版各用独立临时目录可防止 PDF 子集并行时覆盖同名临时文件。
- Phase 3 开始前固定 Linux 镜像及 Ghostscript 构建、字体文件与校验值、Flutter/PDFium、并发度、Locale 和渲染参数。在干净进程中重复跑原版/开发版 PDF 子集与完整测试，保留实际、预期、差异图和参数。用同一套环境建立可重复的对照，再评审 PDF 导出质量。
