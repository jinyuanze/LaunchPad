# 导入适配器的原版对照与验证

日期：2026-11-10（Asia/Shanghai）。对应检查报告 R05 / R06。

## 证据身份与范围

- 原版：`/Applications/LaunchOS.app`，版本 **2.4.1 / build 505**。
- Universal Mach-O SHA-256：`b191467fbef01cdf389edef7760a4bd96b00fde6711634d135be23b6e533773a`。
- 本次读取的是 **arm64** 反汇编。地址不可直接套用到 x86_64 或其他版本。
- REA 调度元数据：`ev_5cf5aa5640748037c0f7ff355f32b747d1841775a3f21d63116a9829c5daddd6`。
- REA 原生反汇编：`ev_156393804ff0d09bdf003d9b87f8da35ca240e4ff28fa59a3ea9d430c1b17d12`。
- 本地证据副本：`.analysis/rea/selected-metadata.json`、`.analysis/rea/launchos-disassembly.txt`。

本次复用了主任务保存的 REA 证据，没有新开分析会话，没有执行原版导入，也没有读取用户的真实启动台数据库。下面的“观察”指静态指令及调用关系，不代表运行时已经复现。

## R06：原版怎样从系统数据库重建布局

| 地址 | 静态观察 | 对实现的影响 |
| --- | --- | --- |
| `0x1000ab5b4` | 向 `sqlite3_prepare_v2` 传递 `SELECT item_id, title, bundleid, storeid FROM apps` | 应用记录按 item_id 与 items 连接；不能只统计 apps 数量。 |
| `0x1000ab918` | 读取 `SELECT item_id, title FROM groups` | 文件夹名称应从 groups 关系取得。 |
| `0x1000abc50` | 读取 `rowid, uuid, flags, type, parent_id, ordering`，按父级和顺序排序 | 页面、文件夹、应用必须按父子层级及存储顺序重建。 |
| `0x1000abcf0` 至 `0x1000abd18` | 分别读取列 3、4、5，即 type、parent_id、ordering | 类型和层级字段实际参与构造导入模型，并非仅字符串线索。 |
| `0x1000abd1c` 至 `0x1000abd34` | 以常数 `0x02010003` 右移 `type * 8`，raw type 1/2/3 映射到内部枚举 0/1/2；其余映射到 3 | 原版并非将 raw type 4 当作页面。 |
| `0x1000a73b0` 至 `0x1000a73b8` | 同时检查内部枚举等于 2、parent_id 等于 1，选入顶层页面数组 | 顶层页面是 **raw type 3，parent_id 1**。 |
| `0x1000a7658`、`0x1000a7a04` 后续 | 内部枚举 3 的分支查 apps 字典，匹配安装应用并构造 AppEntity | 复刻必须以 apps 关系定位真实应用，不能将重新扫描伪装成布局导入。 |
| `0x1000a7764`、`0x1000a80d4` 后续 | 内部枚举 1 的分支查 groups 字典并处理名称 | 文件夹对应 **raw type 2**。 |

据此，适配器支持经典 **root=1 / folder=2 / page=3 / app=4** 数据模型。其中 root 的 raw 类型和 app=4 的受支持取值是本适配器的格式约束；上述原版读取器对 raw type 0 或 >=4 都映射到内部枚举 3，因此不能把“原版仅接受 app=4”当作已证事实。原版对其他类型、异常根节点、所有 flags 的完整含义仍未知。

实现现在读取三张表并在同一 SQLite 只读事务中取得一致快照，重建页序、文件夹和应用顺序，支持文件夹内部页面按序展开，保留单应用文件夹。缺表、循环、断裂父级、重复应用、过深层级、无可恢复应用均报错。无法匹配已安装应用的 bundle ID 单独返回，不计入成功导入数量。使用完整失败检查、最大层级限制和只读事务属于复刻侧的工程改进，并非声称原版也采用完全相同策略。

## R05：备份原版观察与复刻侧校验

`BackupManager` 的类元数据位于 `0x1003a0510`，含 Core Data `context`。相关反汇编区域存在下列可复核路径：

- `0x10006a2d4` 调用 `JSONDecoder.decode`。
- 解码成功分支在 `0x10006a320` 读取解码结构首个 word，`0x10006a324` 与 2 比较；小于 2 返回，其他值转入错误分支。
- `0x10006a34c` 构造错误 tag 1；`0x10006a3f4` 的 tag 1 分支对应 `Backup version is not supported`。
- 解码失败和文件读取失败走错误分支，存在 `Failed to read backup file` 提示。

这证明原版有版本拒绝与读取失败处理，但尚未还原首个 word 对应的字段名或完整备份包装。**不能据此将复刻 `metadata.version` 中的应用版本字符串与数值 2 比较**，也不能认定现有 JSON 模型与所有原版 `.launchos` 文件兼容。

`BackupValidator` 对复刻已定义的 `LaunchOSBackupDocument` 进行完整内存预校验，再返回待提交模型：网格 1…20、受支持浏览模式、非空版本标记、唯一应用/分组/来源 ID、分组关系、非负且无歧义的顺序、本地文件 URL、来源绝对路径和来源类型。保留自定义来源的启用状态、隐藏应用、别名与单应用文件夹。不按文件是否当前存在拒绝离线应用。

网格上限、结构校验、禁止网络 URL 和来源路径去重是复刻侧的修复设计；未宣称原版采用这些具体规则。未来若完成原版备份包装或 schema 解码，应新增版本适配器，保留当前复刻格式的兼容读取。

## 接口与整合责任

```swift
BackupValidator.validate(_ document: LaunchOSBackupDocument) throws -> ValidatedBackup
// columns, rows, browsingStyle, groups, hiddenApps, sources

SystemLaunchpadImporter.load(from: URL, availableApps: [LaunchpadApp]) throws
    -> SystemLaunchpadImportResult
// groups, unresolvedBundleIDs, appCount, folderCount
```

两个适配器不改 AppState、单例、Core Data 或用户偏好。ApplicationManager 负责验证成功后一次性提交来源、布局和设置，刷新监听，并对非空 `unresolvedBundleIDs` 显示“部分导入”。备份模型中的 `isSourceUnavailable` 初始为 false，调用方应依据扫描结果标记离线状态，而不能因此丢弃记录。

系统导入通过 bundle ID 匹配传入应用；同 bundle ID 有多个安装位置时选择标准路径字典序第一项。此策略可重复，但不是已验证的原版副本选择规则。无法从数据库重建未知应用的真实路径时只返回未解析项，不虚构文件 URL。

## 验证记录

已新增 `Tests/LaunchOSTests/ImportValidationTests.swift`，覆盖 **13 个测试方法**：备份 JSON 往返、来源/隐藏/别名/单项文件夹保留、网格极值、重复标识和位置、失联分组、非法 URL/来源、未知浏览模式、两页/文件夹原序、文件夹内部页序、未安装应用报告、缺表/空表/孤立节点、循环/重复应用和过深层级。

本机 CommandLineTools 的 `swift test` 在解析 `import XCTest` 时失败，故没有把 XCTest 测试套件标为通过。独立 Swift 断言 harness 编译实际 `Persistence.swift`、两个适配器和从生产文件提取的 `BrowsingStyle`，执行相同测试方法。断言包装仅在临时目录中替代测试框架入口，不是 XCTest 模块，也不触发应用入口或持久化单例。**13 个方法全部通过**；SQLite 夹具在临时目录创建并删除，其中验证导入前后的数据库主文件字节不变。

复跑脚本位于 `.analysis/validation/prepare-import-probes.py`；生成源码和可执行文件位于 `/tmp/launchos-import-probes`。命令：

```bash
python3 .analysis/validation/prepare-import-probes.py
env CLANG_MODULE_CACHE_PATH=/tmp/launchos-import-module-cache \
  swiftc -module-cache-path /tmp/launchos-import-module-cache \
  Sources/LaunchOS/Persistence.swift Sources/LaunchOS/BackupValidation.swift \
  Sources/LaunchOS/SystemLaunchpadImporter.swift \
  /tmp/launchos-import-probes/BrowsingStyle.swift \
  /tmp/launchos-import-probes/ImportValidationTests.swift \
  /tmp/launchos-import-probes/main.swift -o /tmp/launchos-import-probes/run -lsqlite3
/tmp/launchos-import-probes/run
```

未验证：真实系统启动台数据库、真实原版备份往返、GUI整合、多系统数据库差异。上述限制不能由合成测试或编译成功消除。
