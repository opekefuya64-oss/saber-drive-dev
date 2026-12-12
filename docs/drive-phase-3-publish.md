# Phase 3.2 · Source 与 PDF 交付

同一笔记的两个输出引用同一份不可变提交。SQLite 从 `user_version=1` 原地升级到 2，持久化目录预约、已确认位置、摘要、文件修订、最近失败类别和每个任务的延迟。用同一事务登记 Source 和 PDF，按库串行认领。PDF 失败时 Source 仍可确认，反之亦然。未开始的旧版本可合并，已经向网络发送的版本必须先核对结果。改名和移动保持版本与 fileId，已确认同一份内容时仅更新元数据。

## 决策与风险

- 每个目录和输出先持久化预分配 ID。新建之前按应用标签和父目录查重。已确认对象缺失、移入垃圾箱、权限变化、重名、摘要或修订异常都会停止相应输出。沙箱沿用 `Saber Drive Dev Tests/Saber_Notes`，只处理合成样本。两个子树以相同层级保存 `.sba` 和 `.pdf`。
- [Drive appProperties](https://developers.google.com/workspace/drive/api/guides/properties) 记录笔记 UUID、输出角色、提交版本、文件组 SHA-256、媒体 SHA-256 和操作 UUID。实际路径来自文件名和父目录，不把正文、账号或完整本地路径写入属性。
- 首次用保留 ID 发起上传，后续走 [files.update](https://developers.google.com/workspace/drive/api/reference/rest/v3/files/update)。[可恢复上传](https://developers.google.com/workspace/drive/api/guides/manage-uploads) 的会话仅保存在应用私有数据库。重试先核对最新元数据，然后查询会话，按已接收偏移读取本地成品。断点续传期间保留同一 PDF 的逐字节内容，避免重新渲染引起尾部标识变化。无法确定最后分块结果且会话已过期时冻结该输出。不会用较新版本盲目覆盖。
- 普通笔记网络防抖 6 秒、连续书写最长等 30 秒。总成员超过约 20/100 MB 时分别等待 60/180 秒，连续写入最迟 3/9 分钟尝试。退出可提前请求，退避和服务器限流仍然有效。记录待办不受网络防抖影响。
- 单写设备是使用约束。启动会话时尽量带强 ETag，最终分块前再读元数据，完成后检查身份、位置、操作、大小、哈希和版本。版本跳跃会停队供检查，也可能因正常的额外变更而误触发。这些检查和本机 SQLite 租约都不能把 Drive 变成原子条件提交。模拟服务器忽略最终条件时，竞争写入可在最终提交前后被覆盖，事后只能检测跳号并停止下次发布。不能保证云端一定保留每个旧版本，参见 [Drive 历史修订](https://developers.google.com/workspace/drive/api/guides/manage-revisions)。保护本地版本，不自动删除任一端文件。
- Phase 2 旧的单独合成源包实验保持兼容。它按版本保存独立测试文件，不能用它证明双输出原地更新。新链路使用独立角色，和旧样本隔离。

## 验证

`flutter test --no-pub --concurrency=2 test/drive test/note_storage test/drive_pdf` 共 59 项通过。新增 16 项使用真实文件系统、真实 SQLite、PDFium、Saber v19 和模拟 HTTP 服务，覆盖分页、断网、上传响应丢失、会话失效、损坏、前后台争抢、账号切换、移动、外部修改、429、配额和双写竞态。未连接用户 Google 账号，也未将这些结果记作真实云端验收。
