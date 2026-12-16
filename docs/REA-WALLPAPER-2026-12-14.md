# REA 逆向报告：`LaunchOS 2.5.1 (build 546)` 虚化壁纸逻辑

## 1. 原版样本身份证据

- 应用路径：`/Applications/LaunchOS.app`
- `CFBundleShortVersionString`：`2.5.1`
- `CFBundleVersion`：`546`
- Universal Mach-O（`x86_64` + `arm64`）路径：`/Applications/LaunchOS.app/Contents/MacOS/LaunchOS`
  - SHA-256：`71b5d97fdb84bf2d4e94739c66a10321933c0da5c8e290dfbf7945f03473e1ea`
- `arm64` 薄切片路径：`.analysis/rea/wallpaper-20261213/LaunchOS-546-arm64`
  - Mach-O UUID：`1DF0AA3A-6C7A-3826-9627-54D303A20268`
  - SHA-256：`1caa059ea0d0db04777fab58113522a3363b39ca83f4832e9983de6fc9ef5b4f`
- REA / Ghidra 证据包（本地未提交分析产物）：
  - `.analysis/rea/wallpaper-20261213/objdump-546-evidence.json`
  - `.analysis/rea/wallpaper-20261213/ghidra-546-evidence.json`
  - `.analysis/rea/wallpaper-20261213/ghidra-546-full-wallpaper-evidence.json`（Ghidra 12.1.4 + REA 6.8.0 批量反编译 573 个过程）

## 2. 静态反编译观察（与旧版 2.4.1 / 旧复刻版的关键差异）

1. **无后台 Space 切换监听、无桌面图片文件回退、无私有 `CAFilter`、无 `CGPreflightScreenCaptureAccess`**：
   - 全二进制检索确认 **0 处** `NSWorkspace.activeSpaceDidChangeNotification`、`desktopImageURL`、`CAFilter`、`gaussianBlur`、`colorSaturate`、`CGPreflightScreenCaptureAccess` 或 `CGRequestScreenCaptureAccess`。
   - 旧复刻版之所以在后台切桌面时频繁触发 `tccd` 屏幕录制校验，根因在于旧版 `WallpaperBackdropController.init()` 注册了 `activeSpaceDidChangeNotification` 并在后台无条件截屏；原版 `2.5.1` 完全不监听该通知。

2. **`BackgroundViewController` 字段布局（`0x10031c530`–`0x10031c630`）与生命周期（`0x10002ea84`–`0x10003248c`）**：
   - 字段：`wallpaperContainerLayer`、`wallpaperLayer`、`standbyWallpaperLayer`、`appState`、`visualView: NSVisualEffectView?`、`glassView: NSGlassEffectView?`、`defaultsObserver`、`wallpaperQueue`（串行队列 `"app.remixdesign.LaunchOS.wallpaper"`，QoS `.userInitiated`）、`wallpaperRequestToken: Int`。
   - `viewDidLoad`（`0x10002eae0` -> `0x10002eb9c` + `0x10002fe50`）：
     - 图层顺序：先 `addSublayer(standbyWallpaperLayer)`（`opacity = 0`），再 `addSublayer(wallpaperLayer)`，最后将 `wallpaperContainerLayer` 挂到 `view.layer`。
     - 旧配置迁移：若 `!appState.isBlurWallpaper && appState.wallpaperBlurRadius > 0`，静默将 `wallpaperBlurRadius` 置为 `0`。
     - 监听内部 `"PreferencesChanged"` 通知（`0x10002ffb4`）：仅当 `notification.object` 为背景分类枚举值 `5` 时调用 `updateBackground(immediately: false)`。

3. **`updateBackground(immediately: Bool)`（`0x10002ed44`）全二进制仅 4 类调用点**：
   - `0x10004251c`（`LaunchpadWindowController.showWindow`，当 `!window.isVisible` 时）：`updateBackground(immediately: true)`。
   - `0x100043280` / `0x1000437b0`（`LaunchpadWindowController.trackProgress` 手势唤出且 `!window.isVisible` 时）：`updateBackground(immediately: true)`。
   - `0x100042d34`（`LaunchpadWindowController.updateDisplayMode`，显式切换全屏/窗口显示模式时）：`updateBackground(immediately: false)`。
   - `0x100030040`（`BackgroundViewController` 收到 `PreferencesChanged` 且 `object == 5` 时）：`updateBackground(immediately: false)`。

4. **模式分支与失败回退（`0x10002ed44`、`0x100030060`、`0x100030390`、`0x1000311e0`）**：
   - `.window` 模式：递增 `wallpaperRequestToken`，清空双缓冲壁纸层，移除 `visualView`，挂载 `NSGlassEffectView`（`style = 0`，`cornerRadius = 34.0`；macOS 27+ 设置 `Assets.car` 中的 `WindowGlassTint`，浅色 P3 `(1,1,1,0.2)` / 深色 P3 `(0,0,0,0)`）。**窗口模式完全不触发壁纸截屏**。
   - `.fullScreen` + `.glassEffect`：移除 `glassView`，递增 `wallpaperRequestToken`，清空双缓冲壁纸层，挂载 `NSVisualEffectView`（`blendingMode = .behindWindow`，`state = .active`，材质查表 `0x10028a610` = `[13 (.hudWindow), 15 (.fullScreenUI), 6 (.popover), 5 (.menu), 21 (.underWindowBackground)]`）。
   - `.fullScreen` + `.wallpaper`：
     - `immediately == true`（`0x10002efb0`）：通过 `wallpaperQueue.sync` 同步完成截屏与 CoreImage 渲染，无动画直接切换图层并移除 `visualView`。
     - `immediately == false`（`0x10002f5d8` -> `0x10002fddc` -> `0x100030908`）：通过 `wallpaperQueue.async` 异步截屏与渲染，回到主线程校验 `wallpaperRequestToken` 后，若已有旧壁纸则用 `CABasicAnimation(keyPath: "opacity")`（key `"wallpaperFadeIn"`，`duration = 0.36s`，`.easeInEaseOut`）交叉淡入并在完成后交换主备图层，同时移除 `visualView`。
     - 捕获失败（如未授予屏幕录制权限返回空，或 `window.screen == nil`）：记录 `"[ERROR] wallpaper capture failed"`，调用 `0x1000311e0` 清空壁纸层、移除 `visualView`，并将 `view.layer.backgroundColor` 设为 `NSColor.black.cgColor`（无 `desktopImageURL` 回退）。

5. **壁纸窗口筛选（`0x1000327a8`）与 CoreImage 降采样模糊管线（`0x1000312c8`）**：
   - 窗口筛选：`CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID)`，不按 `kCGWindowOwnerPID` 过滤；计算与 `CGDisplayBounds(displayID)` 的交集覆盖率 `coverage > 0.9`；评分 `score = coverage + (name.hasPrefix("Wallpaper") ? 2.0 : 0.0) + (layer < 0 ? 1.0 : 0.0)`，相同最高分保留首个候选（`<=`），再调用 `CGSHWCaptureWindowList(CGSMainConnectionID(), &bestID, 1, 0x80a00)`。
   - CoreImage 管线：每次创建 `CIContext(options: [.cacheIntermediates: false, .workingColorSpace: NSNull()])` 并在渲染后 `clearCaches()`：
     - `!isBlur`：`effectiveRadius = 0`，`downsampleScale = 1.0`，仅叠加 `CIColorMatrix`（RGB 对角线 `0.8`，Alpha `1.0`）。
     - `isBlur`：`effectiveRadius = max(2.0, blurRadius)`，从 `[1/3, 1/2, 2/3, 1.0]` 中选满足 `effectiveRadius * factor >= 4.0` 的最小系数，`downsampleScale = min(1.0, factor / pixelPerPoint)`；`clampedToExtent()` ->（`< 1.0` 时 `samplingLinear()` + `CGAffineTransformMakeScale`）-> `applyingGaussianBlur(sigma: downsampleScale * pixelPerPoint * effectiveRadius)` -> `cropped(to: targetRect)` -> `CIColorControls(saturation: 1.4)` -> `CIColorMatrix`（RGB 对角线 `0.7`，Alpha `1.0`）-> `createCGImage(..., format: .RGBA8, colorSpace: image.colorSpace ?? sRGB)`。

6. **AppState 默认值与偏好设置控件（`0x10008a380`–`0x10008a440`、`0x10022d948`–`0x10022ea00`）**：
   - `BackgroundType`：默认 `0`（系统壁纸）。
   - `IsBlurWallpaper`：默认 `true`。
   - `WallpaperBlurRadius`：`Int`，默认 `30`（`0x1e`）；设置页滑块范围 `0...40`，步进 `10`（`0x100295a00`、`0x10022e0ec`），`onChange` 联动 `isBlurWallpaper = (wallpaperBlurRadius > 0)` 并发送 `PreferencesChanged(object: 5)`。
   - `GlassMaterial`：默认 `0`（`.hudWindow`）；设置页滑块范围 `0...4`，步进 `1`（`0x1002959f0`、`0x10022ddf0`）。
