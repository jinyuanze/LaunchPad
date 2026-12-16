# R08 / R09：壁纸与手势对照及修复

原版：LaunchOS 2.4.1（505），`/Applications/LaunchOS.app/Contents/MacOS/LaunchOS`，通用二进制 SHA-256 `b191467fbef01cdf389edef7760a4bd96b00fde6711634d135be23b6e533773a`。以下地址对应本次检查的 arm64 切片。

## 可复核的原版观察

使用根任务保留的REA静态证据，不启动原版、不触发手势或窗口操作：

- 元数据：`.analysis/rea/selected-metadata.json`。Evidence ID：`ev_5cf5aa5640748037c0f7ff355f32b747d1841775a3f21d63116a9829c5daddd6`。
- 反汇编：`.analysis/rea/launchos-disassembly.txt`。Evidence ID：`ev_156393804ff0d09bdf003d9b87f8da35ca240e4ff28fa59a3ea9d430c1b17d12`。
- 完整证据包：`.analysis/rea/launchos-505-evidence.json`。这些是静态观察，不能据此宣称执行过对应路径。

`BackgroundViewController` 的已解码ivar包含 `wallpaperQueue`（对象偏移64，ivar记录地址 `0x10038c138`）及 `wallpaperRequestToken`（对象偏移72，ivar记录地址 `0x10038c158`）。字段名本身仅证明结构。

进一步的代码观察：

| 地址 | 静态指令事实 | 结论边界 |
| --- | --- | --- |
| `0x100005cf0`–`0x100005d04` | 从偏移槽 `0x10039ebc8` 取得对象字段偏移，读出字段、加1并写回，同时保留到x27 | 存在递增请求标识形态的实现；结合ivar结构，可推断用于请求版本控制 |
| `0x100005f2c` | 调用Swift `DispatchQueue.sync(execute:)` | 原版此路径确有同步等待；不能把本次全面异步化写成原版既有行为 |
| `0x100005f34`–`0x100005f3c` | 重读上述字段，与x27比较，不相等时跳到 `0x1000060ac` 的释放路径 | 这条路径存在防止过期结果提交的比较 |
| `0x100006560`–`0x100006568`、`0x1000066c4` | 从另一偏移槽 `0x10039ebc0` 读队列并调用Swift `DispatchQueue.async` | 原版另有异步路径；本次未完整恢复该闭包的全部控制流 |
| `0x10000a3a0`、`0x10000a3b4` | 分别调用 `CGSMainConnectionID`、`CGSHWCaptureWindowList` 的导入桩 | 原版使用私有窗口抓取接口 |
| `0x1000d5b68` | 调用 `CoreDockSendNotification` 导入桩 | 原版使用该Dock接口；不证明支持所有系统或失败回退 |
| `0x100007ffc`–`0x100008004` | 读取CIContext类并调用 `objc_allocWithZone` | 该路径有CIContext分配；本次复用上下文是独立性能改进 |

没有可用深度反编译引擎，尚未证明原版触控记录结构、手势回调线程保证、监听卸载策略或完整兼容性回退行为。项目原先注释中的旧地址未在此一概认证。

## 本次复刻侧工程修改

1. 手势驱动回调只在其缓冲区有效期间提取数值，随后投递主队列；识别器、AppState和窗口可见性读取均在主队列处理。关闭/重启监听通过加锁代际标识丢弃已排队的旧帧。
2. 抽出纯 `GestureMotionRecognizer`，保留原复刻0.016阈值与0.45秒冷却；一次连续物理手势完成后必须结束或不再满足手指数，才可开始下一次。硬件通道可用时不混入event-tap通道的同次输入。
3. `.off`时应用激活不再重建event tap；无关偏好通知不再重启所有监听。保留并移除两个通知observer。只创建一次私有触控设备并复用，框架handle保留到进程结束以保证函数指针有效，避免每次偏好变更再次dlopen/create；这是有界的进程生命周期资源选择，并未声称已恢复原版设备释放ABI。
4. 私有窗口抓取和Dock函数改为可选动态解析。抓取不可用时采用公开desktopImageURL并在后台用ImageIO解码；Dock符号不可用时跳过该辅助通知，主快捷键/窗口路径仍可用。触控硬编码96字节布局仍是待真机验证的私有ABI限制。
5. 壁纸刷新保留请求代际检查，切换到非壁纸背景也使旧请求失效；窗口打开不再同步等待抓取。主线程先快照NSScreen/NSWorkspace数据，同屏先呈现缓存图，后台获取新图；不同显示器不重用旧屏内容。复用CIContext，避免每次模糊都创建上下文。
6. 取得私有抓取结果后先验证CF类型为 `CGImage.typeID`，避免无条件强转；壁纸淡入结束回调也校验渲染代际，防止旧动画回调覆盖新图片或清空后的背景。

以上改动的动机来自已确认的复刻问题及部分原版结构/指令观察；动态回退、纯识别器和全面异步唤出均为复刻侧设计，不冒称原版逐行还原。

## 验证

保留 `Tests/LaunchOSTests/GestureMotionTests.swift` 的5个XCTest用例。当前CommandLineTools不能解析 `XCTest`，因此 `swift test --filter GestureMotionTests` 未通过，不能记为测试套件通过；该次构建中应用源文件已编译并链接，先前 `CGImageGetTypeID()` 的Swift API错误已改为 `CGImage.typeID`。

替代执行 `.analysis/validation/run-gesture-regression.sh`：直接编译生产识别器与从生产源提取的枚举，不导入或运行应用入口，不创建NSApplication、不读写用户数据库。5个场景、16项断言通过：同手势只触发一次、错误手指数/关闭模式复位、NaN恢复、跨手势冷却、stop/start旧帧失效。harness与源码保存在 `.analysis/validation/gesture`，可复跑。

主线程边界通过代码检查与 `dispatchPrecondition(.onQueue(.main))` 保证；本次未用真实触控硬件或GUI动态验证。不宣称完成多系统、权限拒绝/恢复、休眠唤醒、动画视觉效果或实际唤出延迟测量。
