# 卸载模块：原版证据与 R01–R03 修复

更新：2026-11-10。目标为本机 `/Applications/LaunchOS.app`，版本 **2.4.1 / 505**，选取 **arm64**。完整通用二进制 SHA-256：`b191467fbef01cdf389edef7760a4bd96b00fde6711634d135be23b6e533773a`。

## 证据与范围

- REA 元数据 Evidence：`ev_5cf5aa5640748037c0f7ff355f32b747d1841775a3f21d63116a9829c5daddd6`。
- REA 原生反汇编 Evidence：`ev_156393804ff0d09bdf003d9b87f8da35ca240e4ff28fa59a3ea9d430c1b17d12`。
- 保留证据：`.analysis/rea/launchos-505-evidence.json`；检索文本：`.analysis/rea/launchos-disassembly.txt`。
- 反汇编记录的 `output_truncated` 为true，进程以SIGKILL结束，`completion_status` 为unknown。因此以下仅声明已捕获的具体指令范围，不能推断整个程序/函数集合已完成分析。没有可用深度反编译引擎，也没有执行原版卸载。
- Objective-C stub 与selector的关联另用系统 `otool` 和二进制只读解析核对；这是shell辅助证据，不另造REA Evidence ID。

## 原版已观察到的实现

### 报错之后仍检查源路径的实际状态

原版 `0x100060044` 是一段已捕获函数的入口。`0x100060198` 获取 `URL.path`，`0x1000601b8` 调用 `0x1002dfce0`，`0x1000601c8` 根据返回BOOL分支。返回false的路径继续进入日志构造，`0x100060214` 引用“trash reported error but source disappeared”对应消息；返回处 `0x100060754` 执行 `eor w0, w24, #1`，随后恢复栈并返回。

对该调用目标的核验：

1. `otool -arch arm64 -v -s __TEXT __objc_stubs` 显示 `0x1002dfce0` 将 `0x100397000 + 0x9a8` 的selector引用装入x1，再跳到Objective-C消息发送。
2. `otool -arch arm64 -v -s __DATA __objc_selrefs` 对应记录为 `0x1003979a8`；按Mach-O chained pointer目标及arm64 slice解析得到字符串地址 `0x10034c922`。
3. arm64 slice在通用文件中的偏移为 `4538368`；该字符串在完整文件偏移 `0x7a0922` 处，内容为 `fileExistsAtPath:`。

这条分支证明原版会在错误处理路径核对源文件是否仍存在，并根据该检查返回“已移除/未移除”。这是静态控制流观察，不是运行时成功率结论；该Swift函数的原始源码方法名尚未恢复。

### 管理员回退不是脚本返回就认定成功

已捕获范围 `0x10005f784` 至 `0x10005f800` 有两次对上述 `fileExistsAtPath:` stub 的调用：

- `0x10005f7a0` 检查第一个路径，返回true时跳往 `0x10005fc08`。
- `0x10005f7d8` 检查第二个路径，返回false时同样跳往 `0x10005fc08`。
- 两项检查通过后，`0x10005f7fc` 把w19设为1。
- 错误分支的 `0x10005fc40` 引用“admin trash fallback completed without expected move”，随后拼接source和destination路径。

由调用和条件分支可以得出，回退会检查“第一个路径不再存在、第二个路径存在”。将两者解释为源路径与废纸篓目标路径由同一分支的source/destination日志及URL调用支持。完整上游参数构造和管理员交互没有运行验证。

## 复刻采用的修复

### R01：删除结果与应用记录

`UninstallExecutor` 对每个路径独立记录结果。API成功但源仍存在视为失败；API报错后源确实消失则视为已移除。该结果判定与上述原版静态证据一致。仅当用户选中本体且它确实移走时才删除布局记录；仅清残留不结束应用、不删除本体记录。部分失败保留失败项与错误，可再次重试；已移除的本体不会在重试时重复删除记录。

本轮没有复刻未经完整验证的管理员回退。移除旧实现静默Finder AppleScript回退，权限失败保留在界面中。应用仍运行时只请求正常退出，待退出后重试，禁止强制终止。`lstat` 用于区分确实不存在与访问失败，也能检测断开的符号链接。这几项是复刻侧的明确工程设计，不声称与原版全部相同。

### R02：候选关联边界

精确bundle ID及已知Preferences/ByHost/Saved State格式可默认勾选；名字猜测和共享容器只作为待核实项，默认不选。去掉任意子串包含匹配，例如 `com.vendor.app2` 不再因 `com.vendor.app` 而入选。ByHost只接受合法UUID后缀，父子路径合并避免重复处理。每行显示匹配理由。

原版的完整候选匹配算法、共享容器所有权校验与默认勾选策略仍未由当前证据完整恢复。这一修复按已确认的复刻误匹配问题设计。

### R03：异步扫描归属

每次扫描分配独立token；只接收仍匹配当前token、应用ID与URL的结果。关闭窗口时使token失效，未完成的扫描不能重新填入旧列表。删除操作要求当前扫描已完成；执行期间不允许切换目标或重复提交。

当前元数据只显示原版 `AppUninstallManager` 的 `fileManager` 与 `userCacheAndTemporaryDirectories` 成员，vtable slot 12的实现指针未解析。不能据此声称原版使用相同token机制；这里是复刻侧的竞态修复。

## 验证

提交的 `Tests/LaunchOSTests/UninstallSafetyTests.swift` 有14项用例。当前CommandLineTools环境找不到XCTest，`swift test --filter UninstallSafetyTests` 在解析XCTest模块时失败，不能报告XCTest已通过。

替代验证命令：

```bash
python3 .analysis/validation/run-uninstall-probes.py
```

执行器直接编译实际 `Persistence.swift`、`UninstallSafety.swift`、`AppUninstallManager.swift`，重用以上14项用例，只替换XCTest断言/等待接口与无关UI/数据库协作者。若误触真实应用管理器或图标库，替身会立即失败。实际扫描使用注入结果，文件操作使用合成路径或临时目录内移动，不初始化真实用户数据库，也不运行应用卸载。

结果：14项全部通过，覆盖候选边界、共享项默认不选、父子目录去重、部分失败、迟发错误、假成功、断开符号链接、仅清残留、失败保留记录、部分失败重试、运行中应用阻止删除、关闭窗口使旧扫描失效、A/B乱序扫描以及同应用的新旧generation。标准XCTest运行、真实权限对话框和GUI手工验收仍待完整测试环境验证。
