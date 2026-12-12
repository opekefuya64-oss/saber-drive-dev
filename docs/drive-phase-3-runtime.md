# Phase 3.3 · 应用接入

## 开发包

在设置的 Google Drive 测试入口完成登录和 `drive.file` 授权。开发包只允许把独立测试区内的固定样本交给双输出任务。点击“生成或更新样本”写入新一版，开启“自动同步生成的样本”会在防抖后发布；“立即同步”可主动尝试。测试工作区只读写应用支持目录中按账号隔离的合成内容，未将现有本地笔记登记到 Google 账号。测试账号邮箱仅显示在已登录的设置页，不写进日志或请求标签。

在真实 OAuth、Drive 和恢复验收前，正式库入口由编译时开关关闭。正式库另需用户主动启用、绑定一个账号、Nextcloud 未登录且使用应用的分组保存目录。只登记启用后的新建版本，不自动认领其他目录、已存在的笔记或其他账号的任务。配置损坏时禁止自动传输。自动清理笔记正本未开启。

## 调度和验证范围

- 前台监听网络状态和生命周期，按持久化的下次执行时间唤醒。退出编辑器可提前请求同步。Android [WorkManager 任务](https://developer.android.com/develop/background-work/background-tasks/persistent/getting-started/define-work) 采用按账号与工作区命名的唯一任务。前台和后台共同使用 SQLite 租约，后台每次最多处理四个输出。Google 登录、授权和交互式恢复仅由前台入口发起。
- 仅 Wi-Fi 时同时使用后台非计费网络约束和 [Wi-Fi 传输类型](https://developer.android.com/develop/connectivity/network-ops/reading-network-state) 检查，请求前再次检查账号。正在传输的单个分块可能跨越网络切换，账户退出不能撤回已经到达服务端的请求。重启后必须先恢复同一 OAuth 身份才能处理旧会话。
- `connectivity_plus` 7.3.2、`pdfium_dart` 0.4.3、`ffi` 2.2.0 均来自原锁文件，仅由间接依赖改为直接引用。打包保留第三方许可信息。未更改上游测试参考图和阈值。
- 阶段全量 Flutter 测试共 388 通过、6 项上游 PDF golden 失败，新增失败 0。固定环境和数据见 [PDF 验证记录](drive-phase-3-pdf.md)。[双输出验证记录](drive-phase-3-publish.md) 区分模拟服务和实际联调。应用层另有 4 项自动测试覆盖账号停用、设置隔离、暂停后手动同步、PDF 重新启用和 Wi-Fi 策略。

开发包不能替代 OPPO 实机验收。需在测试区单独验证 Google 账号长效授权、真实断点续传、条件更新、网络恢复和 ColorOS 回收后的执行机会。
