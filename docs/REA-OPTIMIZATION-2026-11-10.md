# LaunchOS 新一轮逆向与优化检查

本轮为检查报告，不是修复交付。承接 `REVIEW-2026-11-09.md` 的 R05–R10 和 `FIXES-2026-11-10.md`，保留开始时所有未提交修改。没有启动原版、读取用户数据库、执行真实导入或修改应用源码。

## 目标与证据

- 原版 `/Applications/LaunchOS.app`：2.4.1，build 505；本轮重新读取 Info.plist 并计算 SHA-256。
- Universal 二进制 SHA-256：`b191467fbef01cdf389edef7760a4bd96b00fde6711634d135be23b6e533773a`。
- 本轮 lipo 提取 arm64，SHA-256：`5c9b8973fa1819ca95e47d4da8ee6909def0bff2caceaf189bcb35d783844338`。以下所有原版地址均属于这个切片。
- REA 6.8.0 / Ghidra 12.1.4，默认自动分析完成后查询；原版文件未改写。Universal 直接打开被引擎拒绝，改用薄切片后成功。
- 完整11条证据：`.analysis/rea/optimization-20261110/evidence.json`；证据快照 `snapshot.json`。快照不包含可重放的 primitive/workflow 条目，不是可继续编辑的 Ghidra 工程。该目录按既有规则被 Git 忽略。
- Ghidra 伪代码含 Swift ABI 类型恢复不准确、不可达块消除等限制；下述结论只采用明确调用、分支与常量，不照搬伪代码参数类型。没有动态行为或耗时测量证据。

## O01 / P1：原版数据库导入仍可能保存失败却显示成功（R05/R06续查）

**复刻源码确认**：`ApplicationManager.swift:1269` 的 `importFromExistingLaunchOSDatabaseIfAvailable` 是另一条独立路径，不能由已修复的系统导入/备份导入覆盖。它先替换内存布局，再调用返回 Bool 的 `saveLayoutToCoreData()`，忽略返回值，最后固定返回 true（约1368–1373行）。保存函数在461行明确可能 rollback 并返回 false。设置窗口296行据 true 显示“已成功…导入”。

这条路径还没有 `saveImportRecovery()`、数据库读取事务及来源恢复；SQL step 的异常结束没有与 SQLITE_DONE 区分。不能将只读打开数据库等同于多表一致快照，也不能将读取到部分记录等同于完整导入。

**建议**：抽出与系统导入同层的原版数据库适配器；先读取一致快照并完整验证，创建恢复备份，再提交事务，成功后发布状态。用 Result 报告失败/部分导入，传播保存失败。

**验收**：合成SQLite覆盖缺列、孤立关系、来源、隐藏项；注入保存失败，确认不返回成功、不丢旧布局。没有使用真实用户数据库验证。本项主要是复刻源码检查，未声称原版也采用某种事务方案。

## O02 / P1：原版备份存在加密外层，当前明文JSON路径不兼容（R05）

**新增原版静态证据**：`FUN_10006a064`（函数体 `0x10006a064–0x10006a36f`）读取文件后构造 SealedBox，调用 `CryptoKit.AES.GCM.open`，随后才创建 JSONDecoder 并 decode。反汇编在 `0x10006a1b8` 调用对应桩 `0x1002dc4a4`，`0x10006a2d4` 执行 JSON 解码调用；解码后仍有首个数值字段大于1的拒绝分支。

- 伪代码证据：`ev_44500eb9fc52072ec650b6e995f2d7c15fc52724a8befcdf5cdc95386b1f35bb`。
- 指令证据：`ev_2555414a705121339fe8c7e25b35acb0cea0f4b5b5dbd26864e5df65bd5a05b0`。

**复刻差异**：`ApplicationManager.swift:1495` 直接对文件字节执行 JSONDecoder；导出也是明文JSON，仍硬编码生产者版本 `2.4.0 / 485`。`Persistence.swift:243` 的“Matching”注释不足以证明文件兼容。

**建议**：将复刻JSON与原版格式识别分开，先准确报告“不支持的原版加密备份”，再开发独立的原版容器适配器。复刻格式显式增加 schemaVersion，生产者版本使用复刻自身版本。不要仅改扩展名或版本字符串便宣称兼容。

**未知**：完整包装格式、密钥来源、解码结构所有字段及原版导出路径尚未恢复；本轮没有提取或记录密钥。未执行真实备份往返。先前“完整schema未知”的结论继续成立，但现在已确认遗漏的不只是字段，还有加密外层。

## O03 / P2：搜索缺少原版的查询归一化、防抖和重复查询跳过（R08）

**新增原版静态证据**：`controlTextDidChange:`（`0x1001655ac`）经 `FUN_100165464` 进入 `FUN_100165650`。后者先 trim，移除 ASCII `'` 和 UTF-8 `E2 80 99`（`’`），再小写化；比较 pendingQuery/lastQuery，取消旧 DispatchWorkItem，再在主队列 asyncAfter 0.2秒。

- 主要证据：`ev_a3c00a786c98f3fc50399c356049d00048004926b0c7cb257529fb1f2145a4a6`。
- 指令证据：`ev_ee6af86973aebec20e03bc186eafc9ac25626c6f09d2ca99668ece1a944a606d`。`0x100165b40–0x100165b4c` 构造 double `0x3fc999999999999a`，即0.2；`0x100165b80` 调用 asyncAfter。

**复刻差异**：`ApplicationManager.swift:168` 每次 didSet 直接 applyFilterAndSort。已有字段缓存解决重复拼音转换，但不等于输入防抖。`AppSearchIndex.swift` 只 trim/lowercase，且 ranked 内对每个应用重复归一化查询并构造缓存键。

**建议**：引入查询调度器，取消旧任务、跳过相同归一化查询，查询归一化移出逐应用循环；清空查询即时响应。0.2秒可作为原版对齐基线，是否采用须结合实际输入延迟测量。对中文输入法组合文本与 Return/清空操作分别制定规则。

**验收**：连续输入只提交最后查询；重复查询不重新评分；`'`/`’`归一化一致；中文输入与快速清空不回写旧结果。100/500/1000应用测量输入到呈现时间、评分次数。原版完整评分权重和输入法组合态策略仍未知，不能由此断言复刻评分算法与原版相同。

## O04 / P2：拖拽需要明确取消、提交与窗口关闭的状态边界（R10）

**新增原版静态证据**：`draggingSession:endedAtPoint:operation:`（`0x10010bcc4`）进入 `FUN_100119544`；先核验当前 session 与 draggingEnded，再根据 operation 值计算标志传入 `FUN_100109c50`。后者防重复结束、invalidate display link、清 session、取消 pendingDropActionTask，并区分标志分支与正常放置分支。

- `ev_d9f5f497fe31da4432074e8263bf21ab4058fd17561db6c78cdb4c471cf74a63`：结束操作分派。
- `ev_152018cbcc2444760db77a0c04927654dbae2e8c62fe1259b02aed3d433e7221`：清理与不同分支。该函数较大，证据包保存完整输出；本轮仅对结束入口和清理分支作结论。

**复刻风险**：悬停/跨页已直接改变 allGroups（save:false）；Escape（`InputAndMonitors.swift:216`）只关文件夹/抖动/搜索/窗口，没有拖拽取消分支；窗口 hide 清除的是 PagerInteractionState，而非 LaunchpadDragSession。resetDragState 只清字段，不恢复布局；鼠标释放监视器仍可能进入 endMainGridDrag 并保存。合并的延迟闭包也没有 session generation 检查。

**建议**：拖拽开始保存布局快照，显式 commit/cancel；Escape、失焦、隐藏窗口统一终止；延迟任务校验会话代际；预览期间与扫描结果提交协调。取消恢复、提交一次与布局ID守恒先用纯逻辑测试，再校准动画。

**边界**：已确认原版区分操作结果和清理路径；尚未完整证明原版取消时如何回滚持久布局。上述快照方案是复刻侧工程建议，Escape后的实际错误效果仍需GUI复现。

## O05 / P2：后台扫描优化没有覆盖系统导入入口（R07/R06）

`PreferencesWindowController.swift:306` 的按钮同步调用 `importSystemLaunchpadData()`；`ApplicationManager.swift:1387` 直接调用 ApplicationScanner.scan，然后同步SQLite读取和恢复备份导出。普通扫描已移到后台，但这条按钮调用仍在UI线程执行，因此存在大应用目录/慢卷阻塞风险。

**建议**：在串行后台任务中收集扫描和数据库值模型，主线程只负责 Core Data 上下文允许的提交及UI状态发布；导入期间显示进度并防重复，提交前检查请求代际。不能直接将 viewContext 整段搬到后台。

**验收**：注入延迟扫描与慢数据库，确认UI仍响应，取消或新请求后旧结果不提交。此处是源码确认的同步路径，尚未量化实际卡顿，不宣称原版导入更快。

## 本轮完成度与建议顺序

| 检查问题 | 状态 |
| --- | --- |
| 当前原版身份、深度引擎能否使用 | 已确认，完成薄切片Ghidra分析 |
| 备份兼容缺口 | 部分回答：加密外层已确认，完整schema/往返未完成 |
| 搜索优化差异 | 归一化和调度已确认；完整评分算法未恢复 |
| 拖拽结束与取消 | 清理/分支已确认；原版完整回滚语义与GUI待验 |
| 上轮修复遗漏的导入入口 | 源码确认O01/O05；未注入运行故障 |

建议按 O01 → O02格式识别与错误说明 → O03 → O04 → O05 实施；O02完整兼容作为独立逆向任务。源码检查与新增静态证据足以排序，不等于这些修复已经完成。

本轮 `git diff --check` 通过；未改源码，因此没有重新构建、运行XCTest或性能基准。REA会话已关闭并保存证据快照；当前服务器未提供 reset_investigation，未声称执行了该操作。工作日志关联 `20261110-006`、`20261110-007` 及本轮结束记录。
