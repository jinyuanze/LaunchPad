import Foundation
import AppKit
import SwiftUI
import QuartzCore
import CoreImage
import UniformTypeIdentifiers
import ImageIO
import os.log

private let windowLogger = Logger(subsystem: "app.remixdesign.LaunchOS", category: "Window")

// MARK: - Replicated LaunchOS 2.5.1 (build 546) BackgroundViewController (`0x10002ea84`–`0x100033508`)

/// Pure calculation & CoreImage helpers extracted from `LaunchOS.BackgroundViewController` (`0x1000312c8`–`0x1000332f4`)
/// so the exact 2.5.1 downsampling, blur/color-matrix pipeline, and window scoring can also be unit-tested directly.
public enum WallpaperPipeline251 {
    public struct WindowCandidate: Equatable {
        public let windowID: UInt32
        public let score: Double

        public init(windowID: UInt32, score: Double) {
            self.windowID = windowID
            self.score = score
        }
    }

    public struct DownsamplePlan: Equatable {
        public let effectiveRadius: Double
        public let pixelPerPoint: Double
        public let downsampleScale: Double
        public let targetWidth: Double
        public let targetHeight: Double
        public let sigma: Double
    }

    /// Replicates `0x10003148c`–`0x100031660` in `FUN_1000312c8`:
    /// Computes effective blur radius, adaptive `[1/3, 1/2, 2/3, 1.0]` point-scale downsampling factor
    /// where `effectiveRadius * factor >= 4.0`, target pixel size (`frinta`, clamped `>= 1`), and Gaussian `sigma`.
    public static func computeDownsamplePlan(
        imageWidth: Int,
        imageHeight: Int,
        isBlur: Bool,
        blurRadius: Double,
        screenPointsWidth: Double
    ) -> DownsamplePlan {
        let pixelPerPoint = screenPointsWidth > 0.0 ? (Double(imageWidth) / screenPointsWidth) : 1.0
        let effectiveRadius: Double
        let downsampleScale: Double

        if !isBlur {
            effectiveRadius = 0.0
            downsampleScale = 1.0
        } else {
            effectiveRadius = blurRadius <= 2.0 ? 2.0 : blurRadius
            let pointScale: Double
            if effectiveRadius * (1.0 / 3.0) >= 4.0 {
                pointScale = 1.0 / 3.0
            } else if effectiveRadius * 0.5 >= 4.0 {
                pointScale = 0.5
            } else if effectiveRadius * (2.0 / 3.0) >= 4.0 {
                pointScale = 2.0 / 3.0
            } else {
                pointScale = 1.0
            }
            downsampleScale = min(1.0, pointScale / pixelPerPoint)
        }

        let targetWidth = max(1.0, (Double(imageWidth) * downsampleScale).rounded())
        let targetHeight = max(1.0, (Double(imageHeight) * downsampleScale).rounded())
        let sigma = downsampleScale * pixelPerPoint * effectiveRadius

        return DownsamplePlan(
            effectiveRadius: effectiveRadius,
            pixelPerPoint: pixelPerPoint,
            downsampleScale: downsampleScale,
            targetWidth: targetWidth,
            targetHeight: targetHeight,
            sigma: sigma
        )
    }

    /// Replicates `FUN_1000312c8` (`0x1000312c8`–`0x100031aa0`):
    /// CoreImage downsampled Gaussian blur + `CIColorControls` saturation (`1.4`) + `CIColorMatrix` (`0.7` blurred / `0.8` unblurred).
    /// Creates a per-call `CIContext(options: [.cacheIntermediates: false, .workingColorSpace: NSNull()])` and calls `clearCaches()`.
    public static func processWallpaperImage(
        _ image: CGImage,
        isBlur: Bool,
        blurRadius: Double,
        screenPointsWidth: Double
    ) -> CGImage {
        let width = image.width
        let height = image.height
        guard width >= 1, height >= 1 else {
            return image
        }

        let context = CIContext(options: [
            .cacheIntermediates: false,
            .workingColorSpace: NSNull()
        ])

        let plan = computeDownsamplePlan(
            imageWidth: width,
            imageHeight: height,
            isBlur: isBlur,
            blurRadius: blurRadius,
            screenPointsWidth: screenPointsWidth
        )
        let targetRect = CGRect(x: 0.0, y: 0.0, width: plan.targetWidth, height: plan.targetHeight)

        var ciImage = CIImage(cgImage: image).clampedToExtent()
        if plan.downsampleScale < 1.0 {
            ciImage = ciImage
                .samplingLinear()
                .transformed(by: CGAffineTransform(scaleX: plan.downsampleScale, y: plan.downsampleScale))
        }

        let brightnessFactor: CGFloat
        if plan.effectiveRadius > 0.0 {
            ciImage = ciImage
                .applyingGaussianBlur(sigma: plan.sigma)
                .cropped(to: targetRect)
                .applyingFilter("CIColorControls", parameters: [
                    kCIInputSaturationKey: 1.4
                ])
            brightnessFactor = 0.7
        } else {
            brightnessFactor = 0.8
        }

        ciImage = ciImage.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: brightnessFactor, y: 0.0, z: 0.0, w: 0.0),
            "inputGVector": CIVector(x: 0.0, y: brightnessFactor, z: 0.0, w: 0.0),
            "inputBVector": CIVector(x: 0.0, y: 0.0, z: brightnessFactor, w: 0.0),
            "inputAVector": CIVector(x: 0.0, y: 0.0, z: 0.0, w: 1.0)
        ])

        let colorSpace = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        let output = context.createCGImage(
            ciImage,
            from: targetRect,
            format: .RGBA8,
            colorSpace: colorSpace
        )
        context.clearCaches()
        return output ?? image
    }

    /// Replicates `0x100032990`–`0x100032ed0` in `FUN_1000327a8`:
    /// Selects the highest-scoring on-screen window covering `> 0.9` of `screenBounds`:
    /// `score = coverage + (name.hasPrefix("Wallpaper") ? 2.0 : 0.0) + (layer < 0 ? 1.0 : 0.0)`
    public static func selectBestWallpaperWindowID(
        from windowList: [[String: Any]],
        screenBounds: CGRect
    ) -> UInt32? {
        guard screenBounds.width > 0.0, screenBounds.height > 0.0 else {
            return nil
        }
        let screenArea = Double(screenBounds.width * screenBounds.height)
        var candidates: [WindowCandidate] = []

        for dict in windowList {
            let windowNumber: UInt32?
            if let num = dict[kCGWindowNumber as String] as? UInt32 {
                windowNumber = num
            } else if let nsNum = dict[kCGWindowNumber as String] as? NSNumber {
                windowNumber = nsNum.uint32Value
            } else {
                windowNumber = nil
            }
            guard let winID = windowNumber,
                  let boundsObj = dict[kCGWindowBounds as String] as? NSDictionary,
                  let windowBounds = CGRect(dictionaryRepresentation: boundsObj) else {
                continue
            }

            let intersection = windowBounds.intersection(screenBounds)
            guard !intersection.isNull else { continue }
            let coverage = Double(intersection.width * intersection.height) / screenArea
            guard coverage > 0.9 else { continue }

            let hasWallpaperPrefix = (dict[kCGWindowName as String] as? String)?.hasPrefix("Wallpaper") ?? false
            var score = coverage
            if hasWallpaperPrefix {
                score += 2.0
            }
            if let windowLayer = (dict[kCGWindowLayer as String] as? Int) ?? (dict[kCGWindowLayer as String] as? NSNumber)?.intValue,
               windowLayer < 0 {
                score += 1.0
            }
            candidates.append(WindowCandidate(windowID: winID, score: score))
        }

        guard var best = candidates.first else {
            return nil
        }
        for candidate in candidates.dropFirst() where candidate.score > best.score {
            best = candidate
        }
        return best.windowID
    }

    /// Replicates `FUN_1000327a8` (`0x1000327a8`–`0x1000332f4`):
    /// Captures the active Space wallpaper window for `screen` via `CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID)`
    /// and `CGSHWCaptureWindowList(CGSMainConnectionID(), &windowID, 1, 0x80a00)`. No `desktopImageURL` fallback.
    public static func captureWallpaper(for screen: NSScreen) -> CGImage? {
        let displayID: CGDirectDisplayID?
        if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32 {
            displayID = num
        } else if let nsNum = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
            displayID = nsNum.uint32Value
        } else {
            displayID = nil
        }
        guard let displayID = displayID else {
            return nil
        }

        let screenBounds = CGDisplayBounds(displayID)
        let windowList = (CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]]) ?? []
        guard var bestWindowID = selectBestWallpaperWindowID(from: windowList, screenBounds: screenBounds) else {
            return nil
        }

        if let mainConnection = NativeOptionalSymbols.mainConnection,
           let captureWindow = NativeOptionalSymbols.captureWindow {
            let cid = mainConnection()
            if let cfArray = captureWindow(cid, &bestWindowID, 1, 0x80a00)?.takeRetainedValue(),
               CFArrayGetCount(cfArray) > 0,
               let pointer = CFArrayGetValueAtIndex(cfArray, 0) {
                let value = Unmanaged<CFTypeRef>.fromOpaque(pointer).takeUnretainedValue()
                if CFGetTypeID(value) == CGImage.typeID {
                    return unsafeBitCast(value, to: CGImage.self)
                }
            }
        }

        windowLogger.error("[ERROR] wallpaper capture failed")
        return nil
    }
}

/// Exact replication of `LaunchOS.BackgroundViewController` from LaunchOS 2.5.1 (build 546, arm64 `0x10002ea84`–`0x100033508`).
/// - No `NSWorkspace.activeSpaceDidChangeNotification` observer
/// - No `NSWorkspace.desktopImageURL` fallback
/// - No private `CAFilter` (`gaussianBlur` / `colorSaturate` / `colorMatrix`)
/// - `.window` mode uses `NSGlassEffectView` (`style = 0`, `cornerRadius = 34.0`, macOS 27+ `WindowGlassTint`)
/// - `.fullScreen` + `.glassEffect` uses `NSVisualEffectView` (`blendingMode = .behindWindow`, `state = .active`, `DAT_10028a610` material)
/// - `.fullScreen` + `.wallpaper` runs synchronous capture+CoreImage blur when opening (`immediately == true`),
///   or asynchronous capture+CoreImage blur with `0.36s` `.easeInEaseOut` `"wallpaperFadeIn"` cross-fade when updating (`immediately == false`),
///   falling back to `NSColor.black.cgColor` on `view.layer` if capture fails (`0x1000311e0`).
public final class BackgroundViewController: NSViewController {
    private let wallpaperContainerLayer = CALayer()
    private var wallpaperLayer = CALayer()
    private var standbyWallpaperLayer = CALayer()
    private let appState: AppState
    private var visualView: NSVisualEffectView?
    private var glassView: NSView?
    private var defaultsObserver: NSObjectProtocol?
    private let wallpaperQueue = DispatchQueue(label: "app.remixdesign.LaunchOS.wallpaper", qos: .userInitiated)
    private var wallpaperRequestToken: Int = 0

    /// Asset catalog `WindowGlassTint` (`0x10026dfd0` + `Assets.car`):
    /// Aqua Display P3 `(1, 1, 1, 0.2)`, DarkAqua Display P3 `(0, 0, 0, 0.0)`.
    private static let windowGlassTintColor = NSColor(name: nil) { appearance in
        let match = appearance.bestMatch(from: [.darkAqua, .vibrantDark, .aqua, .vibrantLight])
        if match == .darkAqua || match == .vibrantDark {
            return NSColor(displayP3Red: 0.0, green: 0.0, blue: 0.0, alpha: 0.0)
        }
        return NSColor(displayP3Red: 1.0, green: 1.0, blue: 1.0, alpha: 0.2)
    }

    public init(appState: AppState = .shared) {
        self.appState = appState
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let defaultsObserver {
            NotificationCenter.default.removeObserver(defaultsObserver)
        }
    }

    /// `0x10002ea84`: `loadView`
    public override func loadView() {
        self.view = NSView()
    }

    /// `0x10002eae0`: `viewDidLoad` -> `FUN_10002eb9c` + `FUN_10002fe50`
    public override func viewDidLoad() {
        super.viewDidLoad()
        setupViewAndLayers()
        observePreferences()
    }

    /// `0x10002eb40`: `viewDidLayout` -> `FUN_100031ac0`
    public override func viewDidLayout() {
        super.viewDidLayout()
        updateWallpaperLayerFrames()
    }

    /// `0x10002eb9c`: configures layer hierarchy, runs `!isBlurWallpaper && wallpaperBlurRadius > 0` migration, updates frames.
    private func setupViewAndLayers() {
        view.wantsLayer = true
        configureContainerLayer()
        Self.configureWallpaperLayer(wallpaperLayer)
        Self.configureWallpaperLayer(standbyWallpaperLayer)
        standbyWallpaperLayer.opacity = 0.0

        wallpaperContainerLayer.addSublayer(standbyWallpaperLayer)
        wallpaperContainerLayer.addSublayer(wallpaperLayer)
        view.layer?.addSublayer(wallpaperContainerLayer)

        appState.migrateLegacyWallpaperBlurIfNeeded()
        updateWallpaperLayerFrames()
    }

    /// `0x10002fe50` & `0x10002ffb4`: observes `"PreferencesChanged"` on `.main`, filtering strictly for `.background` (`5`).
    private func observePreferences() {
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: .preferencesChanged,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let category = notification.object as? PreferenceCategory,
                  category == .background else { return }
            self?.updateBackground(immediately: false)
        }
    }

    /// `0x100030798`: configures `wallpaperContainerLayer`
    private func configureContainerLayer() {
        wallpaperContainerLayer.masksToBounds = true
        wallpaperContainerLayer.actions = [
            "bounds": NSNull(),
            "position": NSNull(),
            "frame": NSNull()
        ]
    }

    /// `0x1000325b8`: configures `wallpaperLayer` / `standbyWallpaperLayer`
    private static func configureWallpaperLayer(_ layer: CALayer) {
        layer.contentsGravity = .resizeAspectFill
        layer.masksToBounds = true
        layer.actions = [
            "contents": NSNull(),
            "filters": NSNull(),
            "opacity": NSNull(),
            "bounds": NSNull(),
            "position": NSNull(),
            "frame": NSNull()
        ]
    }

    /// `0x100031ac0`: updates container, primary, and standby layer frames with disabled implicit actions.
    private func updateWallpaperLayerFrames() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let b = view.bounds
        wallpaperContainerLayer.frame = b
        wallpaperLayer.frame = b
        standbyWallpaperLayer.frame = b
        CATransaction.commit()
    }

    private func resolveBackingScale(preferredScreen: NSScreen? = nil) -> CGFloat {
        if let window = view.window {
            return window.backingScaleFactor
        }
        if let preferredScreen {
            return preferredScreen.backingScaleFactor
        }
        if let mainScreen = NSScreen.main {
            return mainScreen.backingScaleFactor
        }
        return 2.0
    }

    /// `0x10002ed44` (`FUN_10002ed44`):
    /// - `immediately == true` (`1`): called when opening LaunchPad from hidden (`0x1000423c8`, `0x100042f90`)
    /// - `immediately == false` (`0`): called when `displayMode` changes (`0x100042ce0`) or background preference changes (`0x10002ffb4`)
    public func updateBackground(immediately: Bool) {
        _ = self.view // Ensure viewDidLoad has run before reading/updating layers
        switch appState.displayMode {
        case .window:
            wallpaperRequestToken += 1
            clearWallpaperLayers(scale: resolveBackingScale())
            visualView?.removeFromSuperview()
            visualView = nil
            configureWindowGlassView()

        case .fullScreen:
            glassView?.removeFromSuperview()
            glassView = nil

            switch appState.backgroundType {
            case .glassEffect:
                wallpaperRequestToken += 1
                clearWallpaperLayers(scale: resolveBackingScale())
                configureVisualEffectView(
                    material: appState.glassMaterial.nsMaterial,
                    blendingMode: .behindWindow
                )

            case .wallpaper:
                if immediately {
                    updateWallpaperSynchronously()
                } else {
                    updateWallpaperAsynchronously()
                }
            }
        }
    }

    /// `0x10002efb0` (`FUN_10002efb0`): synchronous capture + CoreImage blur on `wallpaperQueue.sync`, immediate swap without fade.
    private func updateWallpaperSynchronously() {
        guard let window = view.window, let screen = window.screen else {
            applyCaptureFailureFallback(scale: resolveBackingScale())
            return
        }

        wallpaperRequestToken += 1
        let requestToken = wallpaperRequestToken
        let scale = window.backingScaleFactor
        let isBlur = appState.isBlurWallpaper
        let blurRadius = Double(appState.wallpaperBlurRadius)
        let hasExistingContents = (wallpaperLayer.contents != nil)
        let targetLayer = hasExistingContents ? standbyWallpaperLayer : wallpaperLayer
        let screenWidth = Double(screen.frame.width)

        var processedImage: CGImage?
        wallpaperQueue.sync {
            autoreleasepool {
                guard let captured = WallpaperPipeline251.captureWallpaper(for: screen) else {
                    return
                }
                autoreleasepool {
                    processedImage = WallpaperPipeline251.processWallpaperImage(
                        captured,
                        isBlur: isBlur,
                        blurRadius: blurRadius,
                        screenPointsWidth: screenWidth
                    )
                }
            }
        }

        guard wallpaperRequestToken == requestToken else { return }
        guard let cgImage = processedImage else {
            applyCaptureFailureFallback(scale: scale)
            return
        }

        wallpaperLayer.removeAllAnimations()
        standbyWallpaperLayer.removeAllAnimations()

        if !hasExistingContents {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            targetLayer.contents = cgImage
            targetLayer.contentsScale = scale
            targetLayer.opacity = 1.0
            standbyWallpaperLayer.contents = nil
            standbyWallpaperLayer.opacity = 0.0
            CATransaction.commit()
        } else {
            let oldLayer = wallpaperLayer
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            targetLayer.removeFromSuperlayer()
            targetLayer.contents = cgImage
            targetLayer.contentsScale = scale
            targetLayer.frame = view.bounds
            targetLayer.opacity = 1.0
            oldLayer.opacity = 1.0
            wallpaperContainerLayer.insertSublayer(targetLayer, above: oldLayer)
            CATransaction.commit()

            finalizeLayerSwap(oldLayer: oldLayer, newLayer: targetLayer, expectedToken: requestToken)
        }

        visualView?.removeFromSuperview()
        visualView = nil
    }

    /// `0x10002f5d8` -> `0x10002fac4` -> `0x10002fddc`: asynchronous capture + CoreImage blur on `wallpaperQueue.async`,
    /// followed by main-queue `0.36s` `.easeInEaseOut` `"wallpaperFadeIn"` cross-fade if `wallpaperLayer.contents != nil`.
    private func updateWallpaperAsynchronously() {
        guard let window = view.window, let screen = window.screen else {
            applyCaptureFailureFallback(scale: resolveBackingScale())
            return
        }

        wallpaperRequestToken += 1
        let requestToken = wallpaperRequestToken
        let scale = window.backingScaleFactor
        let isBlur = appState.isBlurWallpaper
        let blurRadius = Double(appState.wallpaperBlurRadius)
        let hasExistingContents = (wallpaperLayer.contents != nil)
        let targetLayer = hasExistingContents ? standbyWallpaperLayer : wallpaperLayer
        let screenWidth = Double(screen.frame.width)

        wallpaperQueue.async { [weak self] in
            guard self != nil else { return }
            var processedImage: CGImage?
            autoreleasepool {
                guard let captured = WallpaperPipeline251.captureWallpaper(for: screen) else {
                    return
                }
                autoreleasepool {
                    processedImage = WallpaperPipeline251.processWallpaperImage(
                        captured,
                        isBlur: isBlur,
                        blurRadius: blurRadius,
                        screenPointsWidth: screenWidth
                    )
                }
            }

            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.wallpaperRequestToken == requestToken else { return }
                guard let cgImage = processedImage else {
                    self.applyCaptureFailureFallback(scale: scale)
                    return
                }
                self.applyWallpaperLayerContents(
                    cgImage,
                    scale: scale,
                    targetLayer: targetLayer,
                    crossFadeOverExisting: hasExistingContents,
                    animated: true
                )
                self.visualView?.removeFromSuperview()
                self.visualView = nil
            }
        }
    }

    /// `0x100030908` (`FUN_100030908`): applies rendered wallpaper `CGImage` and optionally runs `0.36s` `"wallpaperFadeIn"`.
    private func applyWallpaperLayerContents(
        _ cgImage: CGImage,
        scale: CGFloat,
        targetLayer: CALayer,
        crossFadeOverExisting: Bool,
        animated: Bool
    ) {
        wallpaperLayer.removeAllAnimations()
        standbyWallpaperLayer.removeAllAnimations()

        if !crossFadeOverExisting {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            targetLayer.contents = cgImage
            targetLayer.contentsScale = scale
            targetLayer.opacity = 1.0
            standbyWallpaperLayer.contents = nil
            standbyWallpaperLayer.opacity = 0.0
            CATransaction.commit()
            return
        }

        let oldLayer = wallpaperLayer
        let expectedToken = wallpaperRequestToken

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        targetLayer.removeFromSuperlayer()
        targetLayer.contents = cgImage
        targetLayer.contentsScale = scale
        targetLayer.frame = view.bounds
        targetLayer.opacity = 1.0
        oldLayer.opacity = 1.0
        wallpaperContainerLayer.insertSublayer(targetLayer, above: oldLayer)
        CATransaction.commit()

        if animated {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = NSNumber(value: 0)
            fade.toValue = NSNumber(value: 1)
            fade.duration = 0.36
            fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)

            CATransaction.begin()
            CATransaction.setCompletionBlock { [weak self, weak oldLayer, weak targetLayer] in
                guard let self = self,
                      let oldLayer = oldLayer,
                      let newLayer = targetLayer else { return }
                self.finalizeLayerSwap(oldLayer: oldLayer, newLayer: newLayer, expectedToken: expectedToken)
            }
            targetLayer.add(fade, forKey: "wallpaperFadeIn")
            CATransaction.commit()
        } else {
            finalizeLayerSwap(oldLayer: oldLayer, newLayer: targetLayer, expectedToken: expectedToken)
        }
    }

    /// `0x100030ddc` & `0x100030f80`: swaps `wallpaperLayer` and `standbyWallpaperLayer` if `wallpaperRequestToken` still matches.
    private func finalizeLayerSwap(oldLayer: CALayer, newLayer: CALayer, expectedToken: Int) {
        guard wallpaperRequestToken == expectedToken, wallpaperLayer === oldLayer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        newLayer.removeAllAnimations()
        oldLayer.removeAllAnimations()
        oldLayer.contents = nil
        oldLayer.opacity = 0.0
        wallpaperLayer = newLayer
        standbyWallpaperLayer = oldLayer
        CATransaction.commit()
    }

    /// `0x100031128` (`FUN_100031128`): clears both wallpaper layers and resets opacities/scales.
    private func clearWallpaperLayers(scale: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        wallpaperLayer.removeAllAnimations()
        standbyWallpaperLayer.removeAllAnimations()
        wallpaperLayer.contents = nil
        standbyWallpaperLayer.contents = nil
        wallpaperLayer.contentsScale = scale
        standbyWallpaperLayer.contentsScale = scale
        wallpaperLayer.opacity = 1.0
        standbyWallpaperLayer.opacity = 0.0
        CATransaction.commit()
    }

    /// `0x1000311e0` (`FUN_1000311e0`): clears wallpaper layers, removes `visualView`, and sets `view.layer.backgroundColor = .black`.
    private func applyCaptureFailureFallback(scale: CGFloat) {
        clearWallpaperLayers(scale: scale)
        visualView?.removeFromSuperview()
        visualView = nil

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let rootLayer = view.layer {
            rootLayer.backgroundColor = NSColor.black.cgColor
        }
        CATransaction.commit()
    }

    /// `0x100030060` (`FUN_100030060`): attaches/updates `NSVisualEffectView` for `.fullScreen` + `.glassEffect`.
    private func configureVisualEffectView(
        material: NSVisualEffectView.Material,
        blendingMode: NSVisualEffectView.BlendingMode
    ) {
        let effectView = visualView ?? NSVisualEffectView()
        effectView.translatesAutoresizingMaskIntoConstraints = false
        effectView.blendingMode = blendingMode
        effectView.material = material
        effectView.state = .active
        if effectView.superview == nil {
            view.addSubview(effectView)
            NSLayoutConstraint.activate([
                effectView.topAnchor.constraint(equalTo: view.topAnchor),
                effectView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                effectView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                effectView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
            ])
        }
        visualView = effectView
    }

    /// `0x100030390` (`FUN_100030390`): attaches/updates `NSGlassEffectView` (`style = 0`, `cornerRadius = 34.0`) for `.window` mode.
    private func configureWindowGlassView() {
        let targetGlassView: NSView
        if let existing = glassView {
            targetGlassView = existing
        } else if let glassClass = NSClassFromString("NSGlassEffectView") as? NSView.Type {
            targetGlassView = glassClass.init(frame: .zero)
        } else {
            let fallback = NSVisualEffectView()
            fallback.blendingMode = .behindWindow
            fallback.material = .hudWindow
            fallback.state = .active
            fallback.wantsLayer = true
            fallback.layer?.cornerRadius = 34.0
            fallback.layer?.masksToBounds = true
            targetGlassView = fallback
        }

        targetGlassView.translatesAutoresizingMaskIntoConstraints = false
        let styleSel = NSSelectorFromString("setStyle:")
        if targetGlassView.responds(to: styleSel) {
            typealias SetStyleIMP = @convention(c) (AnyObject, Selector, Int) -> Void
            let imp = unsafeBitCast(targetGlassView.method(for: styleSel), to: SetStyleIMP.self)
            imp(targetGlassView, styleSel, 0)
        }
        let cornerSel = NSSelectorFromString("setCornerRadius:")
        if targetGlassView.responds(to: cornerSel) {
            typealias SetCornerRadiusIMP = @convention(c) (AnyObject, Selector, CGFloat) -> Void
            let imp = unsafeBitCast(targetGlassView.method(for: cornerSel), to: SetCornerRadiusIMP.self)
            imp(targetGlassView, cornerSel, 34.0)
        }
        if ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0)) {
            let tintSel = NSSelectorFromString("setTintColor:")
            if targetGlassView.responds(to: tintSel) {
                typealias SetTintColorIMP = @convention(c) (AnyObject, Selector, NSColor) -> Void
                let imp = unsafeBitCast(targetGlassView.method(for: tintSel), to: SetTintColorIMP.self)
                imp(targetGlassView, tintSel, Self.windowGlassTintColor)
            }
        }

        if targetGlassView.superview == nil {
            view.addSubview(targetGlassView)
            NSLayoutConstraint.activate([
                targetGlassView.topAnchor.constraint(equalTo: view.topAnchor),
                targetGlassView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                targetGlassView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                targetGlassView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
            ])
        }
        glassView = targetGlassView
    }
}

public struct BackgroundViewControllerRepresentable: NSViewControllerRepresentable {
    public let controller: BackgroundViewController

    public init(controller: BackgroundViewController) {
        self.controller = controller
    }

    public func makeNSViewController(context: Context) -> BackgroundViewController {
        controller
    }

    public func updateNSViewController(_ nsViewController: BackgroundViewController, context: Context) {}
}

/// Replicates `AlwaysKeyPanel` from LaunchOS binary (`LaunchpadWindowController.swift`)
/// Overrides `constrainFrameRect` so macOS never clips the fullscreen panel to avoid MenuBar or Dock.
public final class AlwaysKeyPanel: NSPanel {
    public override var canBecomeKey: Bool { true }
    public override var canBecomeMain: Bool { true }

    public override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        if AppState.shared.displayMode == .fullScreen {
            return screen?.frame ?? frameRect
        }
        return super.constrainFrameRect(frameRect, to: screen)
    }
}

/// Observable pager & window transition state replicating LaunchOS binary's `CAAnimationGroup` parameters:
/// - Show: duration `0.24s * (1 - alpha)`, timing `.easeOut`, foreground scale `1.05 -> 1.0`, opacity `0.0 -> 1.0`
/// - Hide: duration `0.24s * alpha`, timing `.easeOut`, foreground scale `1.0 -> 1.05`, opacity `1.0 -> 0.0`
public final class PagerInteractionState: ObservableObject {
    public static let shared = PagerInteractionState()
    @Published public var dragOffset: CGFloat = 0
    @Published public var isDragging: Bool = false
    @Published public var transitionScale: CGFloat = 1.0
    @Published public var transitionOpacity: Double = 1.0
    @Published public var screenLayoutRevision: UInt64 = 0
    var blankAreaDrag: BlankAreaDragSession?
    var reboundTapDeadline: TimeInterval = 0

    func beginPageRebound() {
        reboundTapDeadline = ProcessInfo.processInfo.systemUptime + 0.5
    }

    var blankAreaPointerID: UUID?

    public func cancelBlankAreaDrag() {
        blankAreaPointerID = nil
        guard blankAreaDrag != nil else { return }
        blankAreaDrag = nil
        isDragging = false
        dragOffset = 0
        LaunchpadDragSession.shared.endMarqueeSelection()
    }

    private init() {}
}

/// Window transition state machine (`0 = idle`, `1 = showing`, `2 = hiding` at offset `0xb88` in original binary)
public enum WindowTransitionState: UInt8 {
    case idle = 0
    case showing = 1
    case hiding = 2
}

/// Replicates the exact multi-screen, safe-area (Notch / MenuBar / Dock), window/surface sizing,
/// grid cell (`columnSize`), and dynamic icon sizing (`itemSide`) formulas reverse-engineered from `LaunchOS`:
/// - `minimumWindowSize(for:)` (`0x10001a814`)
/// - `updateWindowModeAndFrame` / `surfaceView` (`0x1000195b8` & `0x100019e18`)
/// - `LaunchpadContentView.layout` (`0x100100f84`–`0x100102608`)
/// - `maxIconSide(forScreenHeight:)` (`0x1001081d4`) & `computeItemSide` (`0x100108328`)
public struct LaunchpadScreenLayoutMetrics: Equatable {
    public let displayMode: DisplayMode
    public let columns: Int
    public let rows: Int
    public let screenFrame: CGRect
    public let visibleFrame: CGRect
    public let windowSize: CGSize
    public let surfaceSize: CGSize
    public let surfaceOriginInWindow: CGPoint
    public let safeTopInset: CGFloat
    public let safeBottomInset: CGFloat
    public let safeLeftInset: CGFloat
    public let safeRightInset: CGFloat
    /// Safe content frame in top-left `surfaceView` coordinates (`LaunchpadRootSpace`)
    public let safeFrame: CGRect
    /// Individual grid slot size (`114x108` in `.window` mode; dynamic in `.fullScreen` mode)
    public let columnSize: CGSize
    /// Total width of the `columns` grid matrix (`columnSize.width * CGFloat(columns)`)
    public let gridTotalWidth: CGFloat
    /// Total height of the `rows` grid matrix (`columnSize.height * CGFloat(rows)`)
    public let gridTotalHeight: CGFloat
    /// Left/right margin from `safeFrame.minX` to the grid matrix (`contentX - safeFrame.minX`)
    public let horizontalMargin: CGFloat
    /// Top header height inside `safeFrame` (`88.0` in `.fullScreen`, `70.0` in `.window`)
    public let topHeaderHeight: CGFloat
    /// Bottom footer height inside `safeFrame` (`72.0` in `.fullScreen`, `38.0` in `.window`)
    public let bottomFooterHeight: CGFloat
    /// Search bar frame width (`240.0` in `.fullScreen`, `safeFrame.width` in `.window`) and height (`40.0` in `.fullScreen`, `56.0` in `.window`)
    public let searchBarSize: CGSize
    /// Search bar top offset from `safeFrame.minY` (`16.0` in `.fullScreen`, `0.0` in `.window`)
    public let searchBarTopOffset: CGFloat
    /// Dynamic icon / folder container side (`74.0` in `.window`, `56..128` in `.fullScreen` quantized to multiples of `8.0`)
    public let itemSide: CGFloat

    /// `0x10001a814`: `LaunchpadWindowController.minimumWindowSize(for:)`
    public static func minimumWindowSize(for screen: NSScreen, columns: Int, rows: Int) -> CGSize {
        let visibleFrame = screen.visibleFrame
        let cols = CGFloat(max(1, columns))
        let rws = CGFloat(max(1, rows))
        // `cols * 114.0 + 44.0` (`22.0 * 2` horizontal padding)
        let desiredWidth = cols * 114.0 + 44.0
        // `rows * 108.0 + 56.0 (searchBar) + 24.0 (pageDots) + 28.0 (vertical padding) = rows * 108.0 + 108.0`
        let desiredHeight = rws * 108.0 + 56.0 + 24.0 + 28.0
        let maxWidth = max(1.0, visibleFrame.width / 1.05)
        let maxHeight = max(1.0, visibleFrame.height / 1.05)
        let width = min(maxWidth, max(100.0, desiredWidth))
        let height = min(maxHeight, max(100.0, desiredHeight))
        return CGSize(width: width, height: height)
    }

    /// `0x1000195b8` & `0x100019e18`: Outer `AlwaysKeyPanel` frame in `.fullScreen` (`screen.frame`) vs `.window` (`ceil(innerSize * 1.05)` clamped to `visibleFrame`)
    public static func outerWindowFrame(for screen: NSScreen, mode: DisplayMode, columns: Int, rows: Int) -> NSRect {
        switch mode {
        case .fullScreen:
            return screen.frame
        case .window:
            let visible = screen.visibleFrame
            let innerSize = minimumWindowSize(for: screen, columns: columns, rows: rows)
            let outerWidth = ceil(innerSize.width * 1.05)
            let outerHeight = ceil(innerSize.height * 1.05)
            let unclampedX = visible.minX + (visible.width - outerWidth) * 0.5
            let unclampedY = visible.minY + (visible.height - outerHeight) * 0.5
            let maxX = max(visible.minX, visible.maxX - outerWidth)
            let maxY = max(visible.minY, visible.maxY - outerHeight)
            let x = round(min(max(unclampedX, visible.minX), maxX))
            let y = round(min(max(unclampedY, visible.minY), maxY))
            return NSRect(x: x, y: y, width: outerWidth, height: outerHeight)
        }
    }

    /// `0x1001081d4`: Step-function maximum `itemSide` cap based on `screen.frame.height`
    public static func maxIconSide(forScreenHeight screenHeight: CGFloat) -> CGFloat {
        if screenHeight >= 1080.0 {
            return 128.0
        } else if screenHeight >= 1050.0 {
            return 120.0
        } else if screenHeight >= 980.0 {
            return 104.0
        } else if screenHeight >= 940.0 {
            return 96.0
        } else if screenHeight >= 900.0 {
            return 88.0
        } else if screenHeight >= 820.0 {
            return 80.0
        } else if screenHeight >= 720.0 {
            return 72.0
        } else {
            return 56.0
        }
    }

    /// `0x100108328`: Computes dynamic `itemSide` in `.fullScreen` mode, quantized to multiples of `8.0`
    public static func computeFullScreenItemSide(
        columnWidth: CGFloat,
        columnHeight: CGFloat,
        screenHeight: CGFloat
    ) -> CGFloat {
        let titleFont = NSFont.systemFont(ofSize: 13.0, weight: .medium)
        let labelHeight = ceil(titleFont.boundingRectForFont.height) + 8.0
        let availHeight = columnHeight - labelHeight
        let effectiveHeight = availHeight >= 0 ? min(availHeight, columnWidth) : max(0.0, columnWidth)
        let maxAllowedByCell = max(0.0, floor(effectiveHeight / 8.0) * 8.0)
        let scaledCellSide = max(0.0, floor((min(columnWidth, columnHeight) * 0.74) / 8.0) * 8.0)
        let screenCap = maxIconSide(forScreenHeight: screenHeight)
        return max(48.0, min(screenCap, min(maxAllowedByCell, scaledCellSide)))
    }

    /// `0x100100f84`–`0x100102608`: Full layout metric calculation for `LaunchpadContentView`
    public static func compute(
        for screen: NSScreen,
        displayMode: DisplayMode,
        columns: Int,
        rows: Int,
        hideDock: Bool
    ) -> LaunchpadScreenLayoutMetrics {
        let cols = max(1, columns)
        let rws = max(1, rows)
        let baseFrame = screen.frame
        let visibleFrame = screen.visibleFrame

        switch displayMode {
        case .window:
            let innerSize = minimumWindowSize(for: screen, columns: cols, rows: rws)
            let outerSize = CGSize(width: ceil(innerSize.width * 1.05), height: ceil(innerSize.height * 1.05))
            let surfaceOrigin = CGPoint(
                x: round((outerSize.width - innerSize.width) * 0.5),
                y: round((outerSize.height - innerSize.height) * 0.5)
            )
            let safeFrame = CGRect(origin: .zero, size: innerSize)

            // `0x1002ee640`: Fixed `114.0 x 108.0` cell size in `.window` mode (scaled down only if clamped by `visibleFrame / 1.05`)
            let desiredGridWidth = CGFloat(cols) * 114.0
            let desiredGridHeight = CGFloat(rws) * 108.0
            let colW = (safeFrame.width >= desiredGridWidth + 44.0)
                ? 114.0
                : max(64.0, (safeFrame.width - 44.0) / CGFloat(cols))
            let colH = (safeFrame.height >= desiredGridHeight + 108.0)
                ? 108.0
                : max(64.0, (safeFrame.height - 108.0) / CGFloat(rws))
            let columnSize = CGSize(width: colW, height: colH)
            let gridTotalWidth = colW * CGFloat(cols)
            let gridTotalHeight = colH * CGFloat(rws)
            let horizontalMargin = max(22.0, (safeFrame.width - gridTotalWidth) * 0.5)

            // `0x100101ae8` & `0x10012e39c`: Search bar `56.0` at top (`offset 0`), `14.0` gap before row 0 -> `70.0` top header; `38.0` bottom footer
            let topHeaderHeight: CGFloat = 70.0
            let bottomFooterHeight: CGFloat = max(24.0, safeFrame.height - topHeaderHeight - gridTotalHeight)
            let scaleRatio = min(1.0, min(colW / 114.0, colH / 108.0))
            let itemSide = round(74.0 * scaleRatio)

            return LaunchpadScreenLayoutMetrics(
                displayMode: .window,
                columns: cols,
                rows: rws,
                screenFrame: baseFrame,
                visibleFrame: visibleFrame,
                windowSize: outerSize,
                surfaceSize: innerSize,
                surfaceOriginInWindow: surfaceOrigin,
                safeTopInset: 0.0,
                safeBottomInset: 0.0,
                safeLeftInset: 0.0,
                safeRightInset: 0.0,
                safeFrame: safeFrame,
                columnSize: columnSize,
                gridTotalWidth: gridTotalWidth,
                gridTotalHeight: gridTotalHeight,
                horizontalMargin: horizontalMargin,
                topHeaderHeight: topHeaderHeight,
                bottomFooterHeight: bottomFooterHeight,
                searchBarSize: CGSize(width: safeFrame.width, height: 56.0),
                searchBarTopOffset: 0.0,
                itemSide: itemSide
            )

        case .fullScreen:
            // `0x10010153c`–`0x1001018e0`: Safe Area Insets (MacBook Notch, MenuBar, and optional Dock reservation)
            let insets = screen.safeAreaInsets
            let left = max(0.0, insets.left)
            let right = max(0.0, insets.right)
            let bottom = max(0.0, insets.bottom)
            let menuBarHeight = max(0.0, baseFrame.maxY - visibleFrame.maxY)
            // `0x1001016cc`: `top = (insets.top < 0 || insets.top <= menuBarHeight) ? menuBarHeight : insets.top`
            let top = (insets.top < 0.0 || insets.top <= menuBarHeight) ? menuBarHeight : insets.top

            var safeLeft = left
            var safeRight = right
            var safeBottom = bottom
            let safeTop = top

            // `0x100101734`–`0x1001017c8`: Subtract Dock margins when `!hideDock`
            if !hideDock {
                let dockLeft = max(0.0, visibleFrame.minX - baseFrame.minX)
                let dockRight = max(0.0, baseFrame.maxX - visibleFrame.maxX)
                let dockBottom = max(0.0, visibleFrame.minY - baseFrame.minY)
                safeLeft += dockLeft
                safeRight += dockRight
                safeBottom += dockBottom
            }

            let safeWidth = max(320.0, baseFrame.width - safeLeft - safeRight)
            let safeHeight = max(320.0, baseFrame.height - safeTop - safeBottom)
            // In top-left `surfaceView` coordinates (`LaunchpadRootSpace`), `y = safeTop`
            let safeFrame = CGRect(x: safeLeft, y: safeTop, width: safeWidth, height: safeHeight)

            // `0x10010197c`–`0x100101acc`:
            // `extraCols = cols > 6 ? (cols - 7) : 0`
            // `maxGridWidth = CGFloat(extraCols) * 80.0 + 1760.0`
            // `columnWidth = min(safeFrame.width / CGFloat(cols + 1), maxGridWidth / CGFloat(cols))`
            let extraCols = cols > 6 ? (cols - 7) : 0
            let maxGridWidth = CGFloat(extraCols) * 80.0 + 1760.0
            let columnWidth = min(safeWidth / CGFloat(cols + 1), maxGridWidth / CGFloat(cols))

            // `0x100101ae8`–`0x100101b30`: `gridTotalHeight = safeFrame.height - 88.0 - 72.0` (`= safeFrame.height - 160.0`)
            let topHeaderHeight: CGFloat = 88.0
            let bottomFooterHeight: CGFloat = 72.0
            let gridTotalHeight = max(200.0, safeHeight - topHeaderHeight - bottomFooterHeight)
            let columnHeight = gridTotalHeight / CGFloat(rws)
            let columnSize = CGSize(width: columnWidth, height: columnHeight)
            let gridTotalWidth = columnWidth * CGFloat(cols)
            let horizontalMargin = max(0.0, (safeWidth - gridTotalWidth) * 0.5)

            let itemSide = computeFullScreenItemSide(
                columnWidth: columnWidth,
                columnHeight: columnHeight,
                screenHeight: baseFrame.height
            )

            return LaunchpadScreenLayoutMetrics(
                displayMode: .fullScreen,
                columns: cols,
                rows: rws,
                screenFrame: baseFrame,
                visibleFrame: visibleFrame,
                windowSize: baseFrame.size,
                surfaceSize: baseFrame.size,
                surfaceOriginInWindow: .zero,
                safeTopInset: safeTop,
                safeBottomInset: safeBottom,
                safeLeftInset: safeLeft,
                safeRightInset: safeRight,
                safeFrame: safeFrame,
                columnSize: columnSize,
                gridTotalWidth: gridTotalWidth,
                gridTotalHeight: gridTotalHeight,
                horizontalMargin: horizontalMargin,
                topHeaderHeight: topHeaderHeight,
                bottomFooterHeight: bottomFooterHeight,
                searchBarSize: CGSize(width: 240.0, height: 40.0),
                searchBarTopOffset: 16.0,
                itemSide: itemSide
            )
        }
    }
}

/// Replicates `LaunchpadWindowController` from LaunchOS binary (`LaunchpadWindowController.swift`)
public final class LaunchpadWindowController: NSObject, NSWindowDelegate {
    public static let shared = LaunchpadWindowController()

    /// Base transition duration `0.24` (`0x3fceb851eb851eb8` in `LaunchOS` binary at `0x1000155d8` / `0x1000164f0`)
    private static let baseTransitionDuration: TimeInterval = 0.24
    /// Zoom-out scale factor `1.05` (`0x3ff0cccccccccccd` in `LaunchOS` binary at `0x100016858` / `0x100017268`)
    private static let hiddenForegroundScale: CGFloat = 1.05

    public private(set) var panel: AlwaysKeyPanel?
    public private(set) var backgroundViewController: BackgroundViewController?
    public private(set) var isVisible: Bool = false
    public private(set) var transitionState: WindowTransitionState = .idle
    private var animationGeneration: UInt64 = 0
    private var lastShowDate: Date = .distantPast
    private var lastHideDate: Date = .distantPast
    private var lastConfiguredDisplayMode: DisplayMode?
    /// Observed at `0x100010ee4`–`0x1000124f4`: `screenObserver` & cached `screenInfo: (count: Int, visibleFrame: CGRect)`
    private var screenObserver: NSObjectProtocol?
    private var preferencesObserver: NSObjectProtocol?
    private var screenInfo: (count: Int, visibleFrame: CGRect) = (0, .zero)

    private override init() {
        super.init()
        let initialScreen = resolveTargetScreen()
        screenInfo = (NSScreen.screens.count, initialScreen?.visibleFrame ?? .zero)

        // Observe `NSApplication.didChangeScreenParametersNotification` (`0x100010ee4`–`0x1000124f4`)
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleScreenParametersChanged()
        }

        preferencesObserver = NotificationCenter.default.addObserver(
            forName: .preferencesChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self = self else { return }
            PagerInteractionState.shared.screenLayoutRevision &+= 1
            if self.panel != nil {
                self.reconfigureWindowMode(animate: false)
            }
        }

        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.launchos.debug.openFirstFolder"),
            object: nil,
            queue: .main
        ) { _ in
            if let folder = ApplicationManager.shared.allGroups.first(where: { $0.isFolder }) {
                withAnimation(.easeInOut(duration: 0.28)) {
                    ApplicationManager.shared.openedFolderID = folder.id
                }
            }
        }
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.launchos.debug.closeFolder"),
            object: nil,
            queue: .main
        ) { _ in
            withAnimation(.easeInOut(duration: 0.28)) {
                ApplicationManager.shared.openedFolderID = nil
            }
        }
    }

    deinit {
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
        if let preferencesObserver {
            NotificationCenter.default.removeObserver(preferencesObserver)
        }
    }

    /// Replicates `0x100012190`–`0x1000124f4`:
    /// Checks `(NSScreen.screens.count, currentScreen.visibleFrame)` against `screenInfo`;
    /// when changed, updates `screenInfo`, re-computes window & surface frames, triggers layout, and restarts `HotCornersMonitor`.
    private func handleScreenParametersChanged() {
        let newCount = NSScreen.screens.count
        guard let activeScreen = panel?.screen ?? resolveTargetScreen() else {
            screenInfo = (newCount, .zero)
            return
        }
        let newVisibleFrame = activeScreen.visibleFrame
        if screenInfo.count == newCount && screenInfo.visibleFrame == newVisibleFrame {
            return
        }
        screenInfo = (newCount, newVisibleFrame)
        PagerInteractionState.shared.screenLayoutRevision &+= 1

        if let panel = panel, let screen = resolveTargetScreen() {
            let mode = AppState.shared.displayMode
            let rect = windowFrame(for: screen, mode: mode)
            let targetLevel = windowLevel(for: mode)
            if targetLevel.rawValue > panel.level.rawValue {
                syncAuxiliaryWindowLevels(launchpadVisible: isVisible, launchpadLevel: targetLevel, orderAbovePanel: false)
            }
            panel.level = targetLevel
            panel.collectionBehavior = Self.desiredCollectionBehavior(for: mode)
            panel.hasShadow = false
            panel.setFrame(rect, display: true, animate: false)
            panel.contentView?.frame = NSRect(origin: .zero, size: rect.size)
            panel.contentView?.needsLayout = true
            panel.contentView?.layoutSubtreeIfNeeded()
            syncAuxiliaryWindowLevels(launchpadVisible: isVisible, launchpadLevel: targetLevel, orderAbovePanel: true)
        }
        HotCornersMonitor.shared.start()
    }

    public static func desiredCollectionBehavior(for mode: DisplayMode) -> NSWindow.CollectionBehavior {
        switch mode {
        case .fullScreen:
            return [.moveToActiveSpace, .canJoinAllApplications, .fullScreenAuxiliary, .stationary, .ignoresCycle, .transient]
        case .window:
            return [.moveToActiveSpace, .transient, .ignoresCycle]
        }
    }

    public static func shouldTreatAsActivelyPresented(
        isVisible: Bool,
        panelIsVisible: Bool,
        isOnActiveSpace: Bool,
        alphaValue: CGFloat,
        transitionState: WindowTransitionState
    ) -> Bool {
        isVisible && panelIsVisible && isOnActiveSpace && alphaValue >= 0.05 && transitionState != .hiding
    }

    private func makePanel(rect: NSRect, mode: DisplayMode) -> AlwaysKeyPanel {
        let styleMask: NSWindow.StyleMask = [.borderless, .fullSizeContentView]
        let newPanel = AlwaysKeyPanel(
            contentRect: rect,
            styleMask: styleMask,
            backing: .buffered,
            defer: false
        )
        newPanel.isFloatingPanel = true
        newPanel.hidesOnDeactivate = false
        newPanel.animationBehavior = .none
        newPanel.appearance = NSAppearance(named: .darkAqua)
        newPanel.isOpaque = false
        newPanel.backgroundColor = .clear
        newPanel.hasShadow = false
        newPanel.titleVisibility = .hidden
        newPanel.titlebarAppearsTransparent = true
        newPanel.isMovable = false
        newPanel.level = windowLevel(for: mode)
        newPanel.collectionBehavior = Self.desiredCollectionBehavior(for: mode)
        newPanel.acceptsMouseMovedEvents = true
        newPanel.delegate = self

        let bgVC = BackgroundViewController()
        self.backgroundViewController = bgVC
        self.lastConfiguredDisplayMode = mode

        let rootView = LaunchpadRootView(backgroundViewController: bgVC)
            .ignoresSafeArea(.all)
        let hostingView = ScrollWheelInterceptingHostingView(rootView: rootView)
        hostingView.frame = NSRect(origin: .zero, size: rect.size)
        hostingView.autoresizingMask = [.width, .height]
        if #available(macOS 13.0, *) {
            hostingView.sizingOptions = []
        }
        newPanel.contentView = hostingView
        hostingView.layoutSubtreeIfNeeded()
        return newPanel
    }

    public func setupWindowIfNeeded() {
        guard panel == nil, let screen = resolveTargetScreen() else { return }
        let mode = AppState.shared.displayMode
        let rect = windowFrame(for: screen, mode: mode)
        screenInfo = (NSScreen.screens.count, screen.visibleFrame)
        self.panel = makePanel(rect: rect, mode: mode)
    }

    public func reconfigureWindowMode(animate: Bool = true) {
        guard let panel = panel, let screen = resolveTargetScreen() else { return }
        let mode = AppState.shared.displayMode
        let modeChanged = (lastConfiguredDisplayMode != mode)
        lastConfiguredDisplayMode = mode
        let rect = windowFrame(for: screen, mode: mode)
        screenInfo = (NSScreen.screens.count, screen.visibleFrame)
        PagerInteractionState.shared.screenLayoutRevision &+= 1

        let targetLevel = windowLevel(for: mode)
        if targetLevel.rawValue > panel.level.rawValue {
            syncAuxiliaryWindowLevels(launchpadVisible: isVisible, launchpadLevel: targetLevel, orderAbovePanel: false)
        }

        panel.hasShadow = false
        panel.level = targetLevel
        panel.collectionBehavior = Self.desiredCollectionBehavior(for: mode)
        panel.setFrame(rect, display: true, animate: animate)
        panel.contentView?.frame = NSRect(origin: .zero, size: rect.size)
        panel.contentView?.needsLayout = true
        panel.contentView?.layoutSubtreeIfNeeded()
        syncAuxiliaryWindowLevels(launchpadVisible: isVisible, launchpadLevel: targetLevel, orderAbovePanel: true)

        // Replicates `0x100042ce0`: updateDisplayMode calls `backgroundVC.updateBackground(immediately: false)`
        if modeChanged {
            backgroundViewController?.updateBackground(immediately: false)
        }
    }

    public func toggle() {
        if let panel = panel,
           Self.shouldTreatAsActivelyPresented(
               isVisible: isVisible,
               panelIsVisible: panel.isVisible,
               isOnActiveSpace: panel.isOnActiveSpace,
               alphaValue: panel.alphaValue,
               transitionState: transitionState
           ) {
            hide()
        } else {
            show()
        }
    }

    public func show() {
        guard let screen = resolveTargetScreen() else {
            windowLogger.warning("show() skipped: no NSScreen available.")
            return
        }
        setupWindowIfNeeded()
        guard var panel = self.panel else { return }
        if isVisible {
            if Self.shouldTreatAsActivelyPresented(
                isVisible: true,
                panelIsVisible: panel.isVisible,
                isOnActiveSpace: panel.isOnActiveSpace,
                alphaValue: panel.alphaValue,
                transitionState: transitionState
            ) {
                // A reopen request may still need to bring the panel forward,
                // but must not restart an already visible foreground at alpha 0.
                syncAuxiliaryWindowLevels(launchpadVisible: true, launchpadLevel: panel.level, orderAbovePanel: false)
                NSApp.activate(ignoringOtherApps: true)
                panel.makeKeyAndOrderFront(nil)
                panel.orderFrontRegardless()
                syncAuxiliaryWindowLevels(launchpadVisible: true, launchpadLevel: panel.level, orderAbovePanel: true)
                return
            }
            windowLogger.warning(
                "Resetting stale visibility state (panel.isVisible=\(panel.isVisible), isOnActiveSpace=\(panel.isOnActiveSpace), alpha=\(panel.alphaValue))."
            )
            isVisible = false
            transitionState = .idle
            if panel.isVisible && !panel.isOnActiveSpace {
                panel.orderOut(nil)
            }
        }

        let appMgr = ApplicationManager.shared
        let pager = PagerInteractionState.shared
        // Restoring a hidden window is a state reset, not a folder-close or
        // page-change animation. Disable implicit animations as well.
        var restoration = Transaction(animation: nil)
        restoration.disablesAnimations = true
        withTransaction(restoration) {
            if !panel.isVisible,
               let delay = AppState.shared.returnToHome.seconds,
               Date().timeIntervalSince(lastHideDate) >= delay {
                AppState.shared.currentPage = 0
                appMgr.openedFolderID = nil
                appMgr.currentSearchQuery = ""
                appMgr.isUninstallJiggleMode = false
                appMgr.selectedGroupIDs.removeAll()
                appMgr.inlineRenamingGroupID = nil
                appMgr.inlineRenamingFolderAppID = nil
            }
            pager.reboundTapDeadline = 0
            pager.cancelBlankAreaDrag()
            pager.dragOffset = 0
            pager.isDragging = false
        }

        let mode = AppState.shared.displayMode
        lastConfiguredDisplayMode = mode
        let rect = windowFrame(for: screen, mode: mode)
        screenInfo = (NSScreen.screens.count, screen.visibleFrame)
        pager.screenLayoutRevision &+= 1

        if panel.isVisible && !panel.isOnActiveSpace {
            panel.orderOut(nil)
        }
        panel.collectionBehavior = Self.desiredCollectionBehavior(for: mode)
        panel.level = windowLevel(for: mode)
        panel.hasShadow = false
        panel.setFrame(rect, display: true)
        panel.contentView?.frame = NSRect(origin: .zero, size: rect.size)

        // Compute current alpha and proportional duration `0.24 * (1.0 - currentAlpha)` (`0x1000155d0` / `0x100015a68`)
        let wasVisible = panel.isVisible && panel.isOnActiveSpace && transitionState == .hiding
        let startAlpha: CGFloat = wasVisible ? max(0.0, min(1.0, panel.alphaValue)) : 0.0
        let duration = max(0.06, Self.baseTransitionDuration * Double(1.0 - startAlpha))

        animationGeneration &+= 1
        let capturedGen = animationGeneration
        transitionState = .showing
        isVisible = true
        lastShowDate = Date()

        if !wasVisible {
            panel.alphaValue = 0.0
            withTransaction(restoration) {
                pager.transitionScale = Self.hiddenForegroundScale
                pager.transitionOpacity = 0.0
            }
            // Commit the restored folder/page and hidden foreground before
            // issuing the animated target values in the next transaction.
            panel.contentView?.layoutSubtreeIfNeeded()
            // Replicates `0x1000423c8`: `if window == nil || !window.isVisible { configureFrame(); backgroundVC.updateBackground(immediately: true) }`
            backgroundViewController?.updateBackground(immediately: true)
        }

        syncAuxiliaryWindowLevels(launchpadVisible: true, launchpadLevel: panel.level, orderAbovePanel: false)
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()

        if !panel.isOnActiveSpace {
            panel.orderOut(nil)
            panel.collectionBehavior = Self.desiredCollectionBehavior(for: mode)
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
            panel.orderFrontRegardless()
        }

        if !panel.isOnActiveSpace {
            windowLogger.warning("Panel \(panel.windowNumber) remained off active Space; rebuilding panel.")
            let rebuilt = makePanel(rect: rect, mode: mode)
            rebuilt.alphaValue = wasVisible ? startAlpha : 0.0
            rebuilt.contentView?.layoutSubtreeIfNeeded()
            backgroundViewController?.updateBackground(immediately: true)
            panel.delegate = nil
            panel.orderOut(nil)
            panel.close()
            self.panel = rebuilt
            panel = rebuilt
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
            panel.orderFrontRegardless()
        }

        syncAuxiliaryWindowLevels(launchpadVisible: true, launchpadLevel: panel.level, orderAbovePanel: true)

        let targetPanel = panel

        // Animate foreground scale `1.05 -> 1.0` & opacity `0.0 -> 1.0` (`0x100015d78`..`0x100015f70`)
        withAnimation(.easeOut(duration: duration)) {
            pager.transitionScale = 1.0
            pager.transitionOpacity = 1.0
        }

        // Animate window & background backdrop opacity `0.0 -> 1.0` (`0x100015668` / `0x100015c68`)
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            context.allowsImplicitAnimation = true
            targetPanel.animator().alphaValue = 1.0
        }, completionHandler: { [weak self] in
            guard let self = self,
                  self.panel === targetPanel,
                  self.transitionState == .showing,
                  self.animationGeneration == capturedGen else { return }
            self.transitionState = .idle
            targetPanel.alphaValue = 1.0
        })
    }

    public func hide(completion: (() -> Void)? = nil) {
        LaunchpadDragSession.shared.cancelDrag()

        guard let panel = panel, (isVisible || transitionState == .showing) else {
            completion?()
            return
        }

        let pager = PagerInteractionState.shared
        let startAlpha: CGFloat = max(0.05, min(1.0, panel.alphaValue))
        // Proportional fade-out duration `0.24 * currentAlpha` (`0x1000161a8` / `0x1000164f0`)
        let duration = max(0.06, Self.baseTransitionDuration * Double(startAlpha))

        animationGeneration &+= 1
        let capturedGen = animationGeneration
        transitionState = .hiding
        isVisible = false
        lastHideDate = Date()

        ApplicationManager.shared.isUninstallJiggleMode = false
        pager.reboundTapDeadline = 0
        pager.cancelBlankAreaDrag()
        pager.dragOffset = 0
        pager.isDragging = false

        // Animate foreground scale `1.0 -> 1.05` & opacity `1.0 -> 0.0` (`0x1000167f0`..`0x100016a08`)
        withAnimation(.easeOut(duration: duration)) {
            pager.transitionScale = Self.hiddenForegroundScale
            pager.transitionOpacity = 0.0
        }

        // Animate window & background backdrop opacity `1.0 -> 0.0` (`0x1000161f0` / `0x100016664`),
        // then `orderOut(nil)` in completion handler (`0x1000171d8`..`0x100017310`)
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            context.allowsImplicitAnimation = true
            panel.animator().alphaValue = 0.0
        }, completionHandler: { [weak self] in
            guard let self = self,
                  self.transitionState == .hiding,
                  self.animationGeneration == capturedGen else { return }
            self.transitionState = .idle
            panel.alphaValue = 0.0
            panel.orderOut(nil)
            self.syncAuxiliaryWindowLevels(launchpadVisible: false, launchpadLevel: .floating, orderAbovePanel: false)
            completion?()
        })
    }

    public var currentWindowLevel: NSWindow.Level {
        panel?.level ?? windowLevel(for: AppState.shared.displayMode)
    }

    public var hasVisibleAuxiliaryWindow: Bool {
        let uninstallerVisible = UninstallWindowController.shared.window?.isVisible ?? false
        let prefsVisible = PreferencesWindowController.shared.window?.isVisible ?? false
        let reorgVisible = ReorganizeLayoutWindowController.shared.window?.isVisible ?? false
        return uninstallerVisible || prefsVisible || reorgVisible
    }

    public func syncAuxiliaryWindowLevels(
        launchpadVisible: Bool? = nil,
        launchpadLevel: NSWindow.Level? = nil,
        orderAbovePanel: Bool = false
    ) {
        let visible = launchpadVisible ?? isVisible
        let level = launchpadLevel ?? currentWindowLevel

        PreferencesWindowController.shared.syncWindowLevel(
            launchpadVisible: visible,
            launchpadLevel: level
        )
        let prefsWindow = PreferencesWindowController.shared.window
        let prefsVisible = prefsWindow?.isVisible ?? false
        let prefsLevel = prefsWindow?.level ?? .floating

        ReorganizeLayoutWindowController.shared.syncWindowLevel(
            launchpadVisible: visible,
            launchpadLevel: level,
            preferencesVisible: prefsVisible,
            preferencesLevel: prefsLevel
        )

        if orderAbovePanel, visible, let panel = panel, panel.isVisible {
            if let prefsWindow, prefsWindow.isVisible {
                prefsWindow.order(.above, relativeTo: panel.windowNumber)
            }
            if let reorgWindow = ReorganizeLayoutWindowController.shared.window, reorgWindow.isVisible {
                reorgWindow.order(.above, relativeTo: panel.windowNumber)
            }
        }
    }

    public func windowDidResignKey(_ notification: Notification) {
        guard (notification.object as AnyObject?) === panel else { return }
        LaunchpadDragSession.shared.cancelDrag()
        PagerInteractionState.shared.cancelBlankAreaDrag()
        guard Date().timeIntervalSince(lastShowDate) > 0.5 else { return }
        if isVisible && !hasVisibleAuxiliaryWindow && !NSApp.isActive {
            hide()
        }
    }

    private func windowLevel(for mode: DisplayMode) -> NSWindow.Level {
        if mode == .fullScreen {
            if AppState.shared.hideDock {
                // Above MenuBar (24) and Dock (20) so all 4 edges are completely covered
                return NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 3)
            } else {
                // Just below Dock (`kCGDockWindowLevelKey = 20`) so the macOS Dock remains visible inside the reserved `safeFrame` Dock inset (`0x100101734`)
                return NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) - 1)
            }
        } else {
            return .floating
        }
    }

    public func currentTargetScreen() -> NSScreen {
        if let panelScreen = panel?.screen {
            return panelScreen
        }
        return targetScreen()
    }

    public func resolveTargetScreen() -> NSScreen? {
        let screens = NSScreen.screens
        guard let fallback = NSScreen.main ?? screens.first else {
            return nil
        }
        switch AppState.shared.showOn {
        case .primary:
            return screens.first ?? fallback
        case .active:
            return NSScreen.main ?? screens.first ?? fallback
        case .cursor:
            let mouseLoc = NSEvent.mouseLocation
            return screens.first(where: { NSMouseInRect(mouseLoc, $0.frame, false) }) ?? fallback
        case .dock:
            if let dockScreen = Self.resolveDockScreen(from: screens) {
                return dockScreen
            }
            return fallback
        }
    }

    /// Replicates `LaunchpadWindowController.resolveTargetScreen()` (`0x10002beac` & `0x10002bbe8`)
    public func targetScreen() -> NSScreen {
        resolveTargetScreen() ?? NSScreen.main ?? NSScreen.screens[0]
    }

    /// Replicates `0x10002bbe8`: Finds the screen where `visibleFrame` is inset at bottom/left/right by the Dock
    private static func resolveDockScreen(from screens: [NSScreen]) -> NSScreen? {
        var bestScreen: NSScreen?
        var maxDockInset: CGFloat = 0.0
        for screen in screens {
            let f = screen.frame
            let v = screen.visibleFrame
            let dockBottom = max(0.0, v.minY - f.minY)
            let dockLeft = max(0.0, v.minX - f.minX)
            let dockRight = max(0.0, f.maxX - v.maxX)
            let inset = max(dockBottom, max(dockLeft, dockRight))
            if inset > maxDockInset {
                maxDockInset = inset
                bestScreen = screen
            }
        }
        return maxDockInset > 1.0 ? bestScreen : nil
    }

    /// Replicates `0x1000195b8`, `0x100019e18`, & `0x10001a814`:
    /// - `.fullScreen`: `screen.frame`
    /// - `.window`: `ceil(minimumWindowSize(for: screen) * 1.05)` centered and clamped in `screen.visibleFrame`
    private func windowFrame(for screen: NSScreen, mode: DisplayMode) -> NSRect {
        let state = AppState.shared
        return LaunchpadScreenLayoutMetrics.outerWindowFrame(
            for: screen,
            mode: mode,
            columns: state.columnsPerPage,
            rows: state.rowsPerPage
        )
    }
}

/// Captures two-finger horizontal/vertical scroll wheel gestures on macOS trackpad & mouse wheel for interactive animated page switching
public final class ScrollWheelInterceptingHostingView<Content: View>: NSHostingView<Content> {
    private var accumulatedDelta: CGFloat = 0
    private var lastDiscreteTurnTime: Date = .distantPast
    private var gestureHasTurnedPage: Bool = false

    public override func scrollWheel(with event: NSEvent) {
        guard PagerInteractionState.shared.blankAreaDrag == nil else { return }
        super.scrollWheel(with: event)

        let state = AppState.shared
        let appMgr = ApplicationManager.shared
        let pager = PagerInteractionState.shared

        guard state.browsingStyle == .paged,
              appMgr.currentSearchQuery.isEmpty,
              appMgr.openedFolderID == nil else {
            return
        }

        let totalPages = max(1, appMgr.totalPages)

        if event.hasPreciseScrollingDeltas {
            // Continuous trackpad two-finger swipe with live drag offset
            let delta = abs(event.scrollingDeltaX) >= abs(event.scrollingDeltaY)
                ? event.scrollingDeltaX
                : event.scrollingDeltaY

            switch event.phase {
            case .began:
                accumulatedDelta = 0
                gestureHasTurnedPage = false
                pager.isDragging = true
                pager.dragOffset = 0

            case .changed:
                guard !gestureHasTurnedPage else { return }
                accumulatedDelta += delta

                // Apply rubber-band resistance on first and last page
                let atFirst = state.currentPage <= 0 && accumulatedDelta > 0
                let atLast = state.currentPage >= totalPages - 1 && accumulatedDelta < 0
                let resistance: CGFloat = (atFirst || atLast) ? 0.25 : 1.0
                pager.dragOffset = accumulatedDelta * resistance

                let triggerThreshold: CGFloat = 46.0
                if accumulatedDelta < -triggerThreshold && state.currentPage < totalPages - 1 {
                    pager.beginPageRebound()
                    gestureHasTurnedPage = true
                    pager.isDragging = false
                    let nextPage = state.currentPage + 1
                    withAnimation(.spring(response: 0.34, dampingFraction: 0.88)) {
                        pager.dragOffset = 0
                        state.currentPage = nextPage
                    }
                    LaunchpadDragSession.shared.handlePageSwitchDuringDrag(to: nextPage)
                } else if accumulatedDelta > triggerThreshold && state.currentPage > 0 {
                    pager.beginPageRebound()
                    gestureHasTurnedPage = true
                    pager.isDragging = false
                    let nextPage = state.currentPage - 1
                    withAnimation(.spring(response: 0.34, dampingFraction: 0.88)) {
                        pager.dragOffset = 0
                        state.currentPage = nextPage
                    }
                    LaunchpadDragSession.shared.handlePageSwitchDuringDrag(to: nextPage)
                }

            case .ended, .cancelled:
                if !gestureHasTurnedPage {
                    if accumulatedDelta != 0 { pager.beginPageRebound() }
                    let commitThreshold: CGFloat = 18.0
                    let targetPage: Int
                    if accumulatedDelta < -commitThreshold && state.currentPage < totalPages - 1 {
                        targetPage = state.currentPage + 1
                    } else if accumulatedDelta > commitThreshold && state.currentPage > 0 {
                        targetPage = state.currentPage - 1
                    } else {
                        targetPage = state.currentPage
                    }
                    let didChange = (targetPage != state.currentPage)
                    pager.isDragging = false
                    withAnimation(.spring(response: 0.34, dampingFraction: 0.88)) {
                        pager.dragOffset = 0
                        state.currentPage = targetPage
                    }
                    if didChange {
                        LaunchpadDragSession.shared.handlePageSwitchDuringDrag(to: targetPage)
                    }
                }
                accumulatedDelta = 0
                gestureHasTurnedPage = false

            default:
                break
            }
        } else {
            // Discrete mouse scroll wheel
            guard Date().timeIntervalSince(lastDiscreteTurnTime) > 0.20 else { return }
            let delta = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY)
                ? event.scrollingDeltaX
                : event.scrollingDeltaY
            if delta < -0.3 && state.currentPage < totalPages - 1 {
                lastDiscreteTurnTime = Date()
                let nextPage = state.currentPage + 1
                withAnimation(.spring(response: 0.34, dampingFraction: 0.88)) {
                    state.currentPage = nextPage
                }
                LaunchpadDragSession.shared.handlePageSwitchDuringDrag(to: nextPage)
            } else if delta > 0.3 && state.currentPage > 0 {
                lastDiscreteTurnTime = Date()
                let nextPage = state.currentPage - 1
                withAnimation(.spring(response: 0.34, dampingFraction: 0.88)) {
                    state.currentPage = nextPage
                }
                LaunchpadDragSession.shared.handlePageSwitchDuringDrag(to: nextPage)
            }
        }
    }
}

/// Visual Effect wrapper replicating `BackgroundViewController`
public struct VisualEffectBackground: NSViewRepresentable {
    public var material: NSVisualEffectView.Material
    public var blendingMode: NSVisualEffectView.BlendingMode

    public func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        view.autoresizingMask = [.width, .height]
        return view
    }

    public func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
    }
}

/// Interactive Drag, Reorder, Folder Merge, Folder Detach, and Marquee Selection Engine
/// Replicates `LaunchpadContentView` (`0x100105100`–`0x10011c500`), `LaunchpadContentView+MultiDrag` (`0x100140000`–`0x100148000`),
/// and `LaunchpadDragPreviewView` (`0x100145cf0`–`0x10014a500`).
public final class LaunchpadDragSession: ObservableObject {
    public static let shared = LaunchpadDragSession()

    /// Main-grid group cell frames in `"LaunchpadRootSpace"`
    public var cellFrames: [String: CGRect] = [:]
    /// Folder cell icon frames in `"LaunchpadRootSpace"` for `0.28s` open/close hero morph (`openedFolderSourceFrames`)
    public var folderIconFrames: [String: CGRect] = [:]
    /// Last known source rect for the currently opened or closing folder
    @Published public var lastOpenedFolderSourceRect: CGRect? = nil
    /// Opened folder glass card frame in `"LaunchpadRootSpace"` (`openedFolderClipView`)
    public var openedFolderCardFrame: CGRect = .zero
    /// App cell frames inside the opened folder in `"LaunchpadRootSpace"`
    public var openedFolderAppFrames: [String: CGRect] = [:]
    /// Current container size (`surfaceSize`) for edge page-flip detection & mathematical slot calculation
    public var containerSize: CGSize = .zero
    /// Latest reverse-engineered screen & safe-area layout metrics (`0x100100f84`–`0x100102608`)
    public var currentMetrics: LaunchpadScreenLayoutMetrics? = nil

    /// Press feedback state (`isPressed`, `0.8` alpha at `0x10015b73c`)
    @Published public var pressedItemID: String? = nil
    /// Active drag state (`isDragging`)
    @Published public var isDragging: Bool = false
    /// Drop commit flight animation state (`0x10010c3d8`–`0x10010d7c8`)
    @Published public var isCommittingDrop: Bool = false
    @Published public var dropCommitScale: CGFloat = 1.0

    /// IDs of main-grid groups being dragged (single or multi-drag stack)
    @Published public var draggedGroupIDs: [String] = []
    /// Preview groups rendered in `LaunchpadDragPreviewOverlay`
    @Published public var dragPreviewGroups: [LaunchpadGroup] = []
    /// Non-nil when dragging an app inside an opened folder (`0x10011a428`)
    @Published public var draggedFolderID: String? = nil
    @Published public var draggedFolderApp: LaunchpadApp? = nil

    /// Current pointer position in `"LaunchpadRootSpace"`
    @Published public var cursorLocation: CGPoint = .zero
    /// Hover merge target group ID (`isDraggingMerge` at `0x1000f92b0` & `0x100153cac`)
    @Published public var mergeTargetGroupID: String? = nil
    /// Live incoming app for 3x3 folder preview (`incomingDropAppID` at `0x100154860`)
    @Published public var incomingDropApp: LaunchpadApp? = nil
    /// Screen edge auto-paging direction (`-1` left, `0` none, `+1` right)
    @Published public var activeEdgeDirection: Int = 0

    /// Rubber-band marquee selection (`SelectionMarqueeView` at `0x100140000`)
    @Published public var isMarqueeSelecting: Bool = false
    @Published public var marqueeStartPoint: CGPoint = .zero
    @Published public var marqueeCurrentPoint: CGPoint = .zero

    private var sessionGeneration = 0
    private var longPressWorkItem: DispatchWorkItem? = nil
    private var pressActivation = PressActivationState()
    private var reorderHoverWorkItem: DispatchWorkItem? = nil
    private var mergeHoverWorkItem: DispatchWorkItem? = nil
    private var edgeFlipWorkItem: DispatchWorkItem? = nil
    private var lastReorderTargetKey: String? = nil
    private var pendingMergeCandidateID: String? = nil

    /// Window-level mouse continuation state so cross-page moves and folder detaches never cancel an active drag
    private var localMouseMonitor: Any? = nil
    private var activePressGroup: LaunchpadGroup? = nil
    private var activePressFolder: LaunchpadGroup? = nil
    private var activePressFolderApp: LaunchpadApp? = nil
    private var pressStartLocation: CGPoint = .zero

    private init() {
        installWindowMouseContinuationMonitor()
    }

    private func installWindowMouseContinuationMonitor() {
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp]) { [weak self] event in
            guard let self = self else { return event }
            guard (self.isDragging || self.pressedItemID != nil), !self.isCommittingDrop else {
                return event
            }
            guard self.containerSize.height > 0,
                  event.window === LaunchpadWindowController.shared.panel else { return event }

            // Convert NSWindow bottom-left coordinates into top-left `surfaceView` (`"LaunchpadRootSpace"`) coordinates
            let winPoint = event.locationInWindow
            let windowHeight = self.currentMetrics?.windowSize.height ?? self.containerSize.height
            let surfaceOrigin = self.currentMetrics?.surfaceOriginInWindow ?? .zero
            let rootPoint = CGPoint(
                x: winPoint.x - surfaceOrigin.x,
                y: (windowHeight - winPoint.y) - surfaceOrigin.y
            )

            switch event.type {
            case .leftMouseDragged:
                if self.isDragging {
                    if self.draggedFolderID != nil,
                       let folder = self.activePressFolder,
                       let app = self.activePressFolderApp {
                        self.updateFolderAppDrag(folder: folder, app: app, locationInRoot: rootPoint)
                    } else if let group = self.activePressGroup ?? self.dragPreviewGroups.first {
                        self.updateMainGridDrag(for: group, locationInRoot: rootPoint)
                    }
                } else if self.pressedItemID != nil {
                    let dist = hypot(rootPoint.x - self.pressStartLocation.x, rootPoint.y - self.pressStartLocation.y)
                    if dist > 4.0 {
                        if let folder = self.activePressFolder, let app = self.activePressFolderApp {
                            self.updateFolderAppDrag(folder: folder, app: app, locationInRoot: rootPoint)
                        } else if let group = self.activePressGroup {
                            self.updateMainGridDrag(for: group, locationInRoot: rootPoint)
                        }
                    }
                }

            case .leftMouseUp:
                if self.isDragging {
                    if self.draggedFolderID != nil {
                        self.endFolderAppDrag()
                    } else {
                        self.endMainGridDrag()
                    }
                } else if self.pressedItemID != nil {
                    self.cancelPress()
                }

            default:
                break
            }
            return event
        }
    }

    public var marqueeRect: CGRect {
        CGRect(
            x: min(marqueeStartPoint.x, marqueeCurrentPoint.x),
            y: min(marqueeStartPoint.y, marqueeCurrentPoint.y),
            width: abs(marqueeCurrentPoint.x - marqueeStartPoint.x),
            height: abs(marqueeCurrentPoint.y - marqueeStartPoint.y)
        )
    }

    public func isGroupHiddenAsPlaceholder(_ groupID: String) -> Bool {
        guard isDragging && !isCommittingDrop else { return false }
        return draggedGroupIDs.contains(groupID)
    }

    public func isFolderAppHiddenAsPlaceholder(_ appID: String) -> Bool {
        guard isDragging && !isCommittingDrop else { return false }
        return draggedFolderApp?.id == appID
    }

    // MARK: - Mathematical Main Grid Slot Geometry (`0x10010b33c`–`0x10010c3d0` & `0x100100f84`–`0x100102608`)

    public func mainGridMetrics() -> (cols: Int, rows: Int, gridOriginX: CGFloat, gridOriginY: CGFloat, cellWidth: CGFloat, cellHeight: CGFloat, itemSide: CGFloat) {
        let state = AppState.shared
        let m = currentMetrics ?? LaunchpadScreenLayoutMetrics.compute(
            for: LaunchpadWindowController.shared.currentTargetScreen(),
            displayMode: state.displayMode,
            columns: state.columnsPerPage,
            rows: state.rowsPerPage,
            hideDock: state.hideDock
        )
        let gridOriginX = m.safeLeftInset + m.horizontalMargin
        let gridOriginY = m.safeTopInset + m.topHeaderHeight
        return (m.columns, m.rows, gridOriginX, gridOriginY, m.columnSize.width, m.columnSize.height, m.itemSide)
    }

    public func mainGridSlotRect(forSlotIndex idx: Int) -> CGRect {
        let m = mainGridMetrics()
        let r = idx / m.cols
        let c = idx % m.cols
        return CGRect(
            x: m.gridOriginX + CGFloat(c) * m.cellWidth,
            y: m.gridOriginY + CGFloat(r) * m.cellHeight,
            width: m.cellWidth,
            height: m.cellHeight
        )
    }

    public func nearestMainGridSlotIndex(at point: CGPoint) -> Int {
        let m = mainGridMetrics()
        let col = min(max(0, Int(floor((point.x - m.gridOriginX) / max(1.0, m.cellWidth)))), m.cols - 1)
        let row = min(max(0, Int(floor((point.y - m.gridOriginY) / max(1.0, m.cellHeight)))), m.rows - 1)
        return row * m.cols + col
    }

    // MARK: - Pointer Down & 0.55s Long-Press Jiggle Trigger (`0x10015d0b0`–`0x10015db44`)

    public func beginPress(
        itemID: String,
        group: LaunchpadGroup? = nil,
        folder: LaunchpadGroup? = nil,
        folderApp: LaunchpadApp? = nil,
        startLocation: CGPoint = .zero
    ) {
        guard pressedItemID != itemID, !isDragging else { return }
        activePressGroup = group
        activePressFolder = folder
        activePressFolderApp = folderApp
        pressStartLocation = startLocation
        pressedItemID = itemID
        pressActivation.begin()
        longPressWorkItem?.cancel()
        guard !ApplicationManager.shared.isUninstallJiggleMode,
              !NSEvent.modifierFlags.contains(.command) else { return }
        let generation = sessionGeneration
        let work = DispatchWorkItem { [weak self] in
            guard self?.sessionGeneration == generation else { return }
            guard let self = self, !self.isDragging, self.pressedItemID == itemID else { return }
            self.pressActivation.longPressFired()
            withAnimation(.spring(response: 0.26, dampingFraction: 0.68)) {
                ApplicationManager.shared.isUninstallJiggleMode = true
            }
        }
        longPressWorkItem = work
        // Long-press scheduling is rechecked against build 505; see REA-INTERACTION-2026-11-10.md.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.55, execute: work)
    }

    public func consumePressClick() -> Bool {
        pressActivation.consumeClick()
    }

    public func cancelPress() {
        longPressWorkItem?.cancel()
        longPressWorkItem = nil
        if pressedItemID != nil {
            pressedItemID = nil
        }
    }

    // MARK: - Cross-Page Transfer Helper (`0x10011064c`–`0x1001124e4`)

    public func handlePageSwitchDuringDrag(to targetPage: Int) {
        guard isDragging, !isCommittingDrop, draggedFolderID == nil, !draggedGroupIDs.isEmpty else { return }
        let appManager = ApplicationManager.shared
        reorderHoverWorkItem?.cancel()
        mergeHoverWorkItem?.cancel()
        lastReorderTargetKey = nil
        pendingMergeCandidateID = nil
        clearMergeTarget()

        let preferredSlot = nearestMainGridSlotIndex(at: cursorLocation)
        withAnimation(.easeInOut(duration: 0.36)) {
            for (offset, id) in draggedGroupIDs.enumerated() {
                appManager.moveGroupToEndOfPage(
                    draggedID: id,
                    targetPage: targetPage,
                    preferredSlotIndex: preferredSlot + offset,
                    save: false
                )
            }
        }
        refreshCurrentPageSlotFrames()
    }

    public func refreshCurrentPageSlotFrames() {
        let state = AppState.shared
        guard state.browsingStyle == .paged, containerSize.width > 200 else { return }
        let pageGroups = ApplicationManager.shared.groups(forPage: state.currentPage)
        for (idx, grp) in pageGroups.enumerated() {
            let rect = mainGridSlotRect(forSlotIndex: idx)
            cellFrames[grp.id] = rect
            if grp.isFolder {
                folderIconFrames[grp.id] = rect
            }
        }
    }

    // MARK: - Main Grid Drag Lifecycle

    public func updateMainGridDrag(for group: LaunchpadGroup, locationInRoot: CGPoint) {
        let appManager = ApplicationManager.shared
        let state = AppState.shared

        if !isDragging {
            guard !appManager.isImporting else { return }
            cancelPress()
            // Observed at `0x10010f7c4`: Dragging is only allowed in `.custom` sort mode
            guard state.sortBy == .custom, appManager.currentSearchQuery.isEmpty else {
                appManager.showStatusToast("仅在“自定义”排序模式下支持拖拽调整位置")
                return
            }

            activePressGroup = group
            sessionGeneration &+= 1
            appManager.beginDragLayout()
            isDragging = true
            isCommittingDrop = false
            dropCommitScale = 1.06
            cursorLocation = locationInRoot

            if appManager.selectedGroupIDs.contains(group.id) && appManager.selectedGroupIDs.count > 1 {
                let orderedSelected = appManager.allGroups
                    .filter { appManager.selectedGroupIDs.contains($0.id) }
                    .sorted { ($0.page, $0.order) < ($1.page, $1.order) }
                // Put the actively grabbed group first in the fanned stack
                var stacked = orderedSelected.filter { $0.id != group.id }
                stacked.insert(group, at: 0)
                draggedGroupIDs = stacked.map { $0.id }
                dragPreviewGroups = stacked
            } else {
                appManager.selectedGroupIDs.removeAll()
                draggedGroupIDs = [group.id]
                dragPreviewGroups = [group]
            }
            refreshCurrentPageSlotFrames()
            return
        }

        cursorLocation = locationInRoot
        evaluateMainGridHover(at: locationInRoot)
    }

    public func endMainGridDrag() {
        guard isDragging, !isCommittingDrop else {
            if !isCommittingDrop {
                cancelPress()
            }
            return
        }
        reorderHoverWorkItem?.cancel()
        mergeHoverWorkItem?.cancel()
        edgeFlipWorkItem?.cancel()
        activeEdgeDirection = 0
        lastReorderTargetKey = nil
        pendingMergeCandidateID = nil

        let appManager = ApplicationManager.shared
        let state = AppState.shared
        let primaryID = draggedGroupIDs.first

        refreshCurrentPageSlotFrames()

        // Determine target destination for smooth drop flight (`0x10010c3d8`–`0x10010d7c8`)
        if let mergeTargetID = mergeTargetGroupID {
            let targetRect = cellFrames[mergeTargetID]
            isCommittingDrop = true
            withAnimation(.easeInOut(duration: 0.24)) {
                if let rect = targetRect {
                    cursorLocation = CGPoint(x: rect.midX, y: rect.midY - 10)
                }
                dropCommitScale = 0.28
            }
            let idsToMerge = draggedGroupIDs
            let generation = sessionGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
                guard self.sessionGeneration == generation, self.isCommittingDrop else { return }
                withAnimation(.easeInOut(duration: 0.28)) {
                    appManager.mergeGroups(draggedIDs: idsToMerge, intoTargetID: mergeTargetID)
                }
                appManager.commitDragLayout()
                self.resetDragState()
            }
        } else {
            // Ensure primary dragged item is on `state.currentPage` if user switched pages before dropping
            if state.browsingStyle == .paged,
               let firstID = primaryID,
               let firstGrp = appManager.allGroups.first(where: { $0.id == firstID }),
               firstGrp.page != state.currentPage {
                let preferredSlot = nearestMainGridSlotIndex(at: cursorLocation)
                withAnimation(.easeInOut(duration: 0.36)) {
                    appManager.moveGroupToEndOfPage(
                        draggedID: firstID,
                        targetPage: state.currentPage,
                        preferredSlotIndex: preferredSlot,
                        save: false
                    )
                }
            }

            // If multi-dragging > 1 items without merging, move all selected items next to the primary dragged item
            if draggedGroupIDs.count > 1, let firstID = primaryID {
                let otherIDs = Array(draggedGroupIDs.dropFirst())
                for otherID in otherIDs.reversed() {
                    appManager.reorderGroup(draggedID: otherID, targetID: firstID, insertAfter: true, save: false)
                }
            }
            appManager.commitDragLayout()
            refreshCurrentPageSlotFrames()

            let resolvedRect: CGRect? = {
                if let firstID = primaryID {
                    if state.browsingStyle == .paged {
                        let pageGroups = appManager.groups(forPage: state.currentPage)
                        if let idx = pageGroups.firstIndex(where: { $0.id == firstID }) {
                            return mainGridSlotRect(forSlotIndex: idx)
                        }
                    }
                    return cellFrames[firstID]
                }
                return nil
            }()

            if let slotRect = resolvedRect {
                isCommittingDrop = true
                withAnimation(.easeInOut(duration: 0.22)) {
                    cursorLocation = CGPoint(x: slotRect.midX, y: slotRect.midY)
                    dropCommitScale = 1.0
                }
                let generation = sessionGeneration
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.20) {
                    guard self.sessionGeneration == generation else { return }
                    self.resetDragState()
                }
            } else {
                resetDragState()
            }
        }
    }

    // MARK: - Opened Folder Inner App Drag & Detach Lifecycle (`0x10011a428`–`0x10011b708`)

    public func updateFolderAppDrag(folder: LaunchpadGroup, app: LaunchpadApp, locationInRoot: CGPoint) {
        let appManager = ApplicationManager.shared
        let state = AppState.shared

        if !isDragging {
            guard !appManager.isImporting else { return }
            cancelPress()
            guard state.sortBy == .custom else {
                appManager.showStatusToast("仅在“自定义”排序模式下支持拖拽调整位置")
                return
            }
            activePressFolder = folder
            activePressFolderApp = app
            sessionGeneration &+= 1
            appManager.beginDragLayout()
            isDragging = true
            isCommittingDrop = false
            dropCommitScale = 1.06
            cursorLocation = locationInRoot
            draggedFolderID = folder.id
            draggedFolderApp = app
            dragPreviewGroups = [
                LaunchpadGroup(
                    id: "folder-drag-\(app.id)",
                    name: app.displayName,
                    isFolder: false,
                    page: folder.page,
                    order: app.order,
                    apps: [app]
                )
            ]
            return
        }

        cursorLocation = locationInRoot

        // If already detached to the main grid during this drag session, evaluate main grid hover!
        if draggedFolderID == nil && !draggedGroupIDs.isEmpty {
            evaluateMainGridHover(at: locationInRoot)
            return
        }

        guard let activeFolderID = draggedFolderID,
              let activeApp = draggedFolderApp else { return }

        // Check if cursor moved outside `openedFolderClipView` (`0x10011abdc`–`0x10011b584`)
        let detachBounds = openedFolderCardFrame.insetBy(dx: -20, dy: -20)
        if !openedFolderCardFrame.isEmpty && !detachBounds.contains(locationInRoot) {
            reorderHoverWorkItem?.cancel()
            lastReorderTargetKey = nil
            // Detach app from folder, close folder overlay (`0.28s`), and continue dragging on main grid!
            withAnimation(.easeInOut(duration: 0.28)) {
                if let newGroup = appManager.detachAppFromFolder(
                    appID: activeApp.id,
                    folderID: activeFolderID,
                    targetPage: state.currentPage,
                    save: false
                ) {
                    self.draggedFolderID = nil
                    self.draggedFolderApp = nil
                    self.activePressGroup = newGroup
                    self.draggedGroupIDs = [newGroup.id]
                    self.dragPreviewGroups = [newGroup]
                }
                appManager.openedFolderID = nil
            }
            refreshCurrentPageSlotFrames()
            return
        }

        // Otherwise, reorder inside the opened folder (`0x10011a428`–`0x10011ab00`)
        evaluateOpenedFolderHover(folderID: activeFolderID, draggedAppID: activeApp.id, at: locationInRoot)
    }

    public func endFolderAppDrag() {
        if draggedFolderID == nil && !draggedGroupIDs.isEmpty {
            endMainGridDrag()
            return
        }
        guard isDragging, !isCommittingDrop else {
            if !isCommittingDrop {
                cancelPress()
            }
            return
        }
        reorderHoverWorkItem?.cancel()
        lastReorderTargetKey = nil
        ApplicationManager.shared.commitDragLayout()

        if let appID = draggedFolderApp?.id, let slotRect = openedFolderAppFrames[appID] {
            isCommittingDrop = true
            withAnimation(.easeInOut(duration: 0.20)) {
                cursorLocation = CGPoint(x: slotRect.midX, y: slotRect.midY)
                dropCommitScale = 1.0
            }
            let generation = sessionGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                guard self.sessionGeneration == generation else { return }
                self.resetDragState()
            }
        } else {
            resetDragState()
        }
    }

    // MARK: - Hit-Testing & Live Slot Shifting (`0.36s` `.easeInEaseOut`, `0x100111ac8`–`0x100114954`)

    private func scheduleEdgePageFlip(direction: Int) {
        edgeFlipWorkItem?.cancel()
        guard direction != 0 else { return }

        let generation = sessionGeneration
        let work = DispatchWorkItem { [weak self] in
            guard self?.sessionGeneration == generation else { return }
            guard let self = self, self.isDragging, !self.isCommittingDrop, self.activeEdgeDirection == direction else { return }
            let appManager = ApplicationManager.shared
            let state = AppState.shared
            let currentGroups = appManager.groups(forPage: state.currentPage)
            let canCreateTrailingPage = (direction > 0)
                && (state.currentPage == appManager.totalPages - 1)
                && (currentGroups.count > self.draggedGroupIDs.count)
            let maxReachablePage = canCreateTrailingPage ? appManager.totalPages : (appManager.totalPages - 1)
            let nextPage = max(0, min(maxReachablePage, state.currentPage + direction))

            if nextPage != state.currentPage {
                self.reorderHoverWorkItem?.cancel()
                self.mergeHoverWorkItem?.cancel()
                self.lastReorderTargetKey = nil
                self.pendingMergeCandidateID = nil
                self.clearMergeTarget()

                let preferredSlot = self.nearestMainGridSlotIndex(at: self.cursorLocation)
                withAnimation(.spring(response: 0.36, dampingFraction: 0.86)) {
                    for (offset, id) in self.draggedGroupIDs.enumerated() {
                        appManager.moveGroupToEndOfPage(
                            draggedID: id,
                            targetPage: nextPage,
                            preferredSlotIndex: preferredSlot + offset,
                            save: false
                        )
                    }
                    state.currentPage = min(nextPage, max(0, appManager.totalPages - 1))
                }
                self.refreshCurrentPageSlotFrames()

                // Continue flipping across multiple pages if pointer remains held at the screen edge
                let edgeMargin: CGFloat = 56.0
                let stillInLeft = (direction < 0 && self.cursorLocation.x < edgeMargin && state.currentPage > 0)
                let stillInRight = (direction > 0 && self.cursorLocation.x > self.containerSize.width - edgeMargin && state.currentPage < appManager.totalPages - 1)
                if stillInLeft || stillInRight {
                    self.scheduleEdgePageFlip(direction: direction)
                } else {
                    self.activeEdgeDirection = 0
                }
            } else {
                self.activeEdgeDirection = 0
            }
        }
        edgeFlipWorkItem = work
        // Observed at `0x100112448`: edge hover page turn trigger
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: work)
    }

    private func evaluateMainGridHover(at point: CGPoint) {
        guard let primaryDraggedID = draggedGroupIDs.first else { return }
        let appManager = ApplicationManager.shared
        let state = AppState.shared

        let pageGroups = state.browsingStyle == .paged
            ? appManager.groups(forPage: state.currentPage)
            : appManager.filteredGroups

        if state.browsingStyle == .paged {
            refreshCurrentPageSlotFrames()
        }

        // 1. Screen-edge hover page flip (`0x10011064c`–`0x1001124e4`)
        if state.browsingStyle == .paged && containerSize.width > 200 {
            let edgeMargin: CGFloat = 56.0
            let canFlipRight = (state.currentPage < appManager.totalPages - 1)
                || (state.currentPage == appManager.totalPages - 1 && pageGroups.count > draggedGroupIDs.count)
            let newEdgeDir: Int
            if point.x < edgeMargin && state.currentPage > 0 {
                newEdgeDir = -1
            } else if point.x > containerSize.width - edgeMargin && canFlipRight {
                newEdgeDir = 1
            } else {
                newEdgeDir = 0
            }

            if newEdgeDir != activeEdgeDirection {
                activeEdgeDirection = newEdgeDir
                scheduleEdgePageFlip(direction: newEdgeDir)
            }
            // While hovering inside the screen-edge page-turn strip, avoid firing edge-cell reorders
            if newEdgeDir != 0 {
                return
            }
        }

        // 2. Hit-test target cells on current page (`0x100111ac8`–`0x100111bbc` & `0x10010f8f0`)
        let draggedGroup = appManager.allGroups.first(where: { $0.id == primaryDraggedID })
        let canMergeIntoTarget = !(draggedGroup?.isFolder ?? false) && draggedGroupIDs.allSatisfy { id in
            !(appManager.allGroups.first(where: { $0.id == id })?.isFolder ?? false)
        }

        for (slotIdx, target) in pageGroups.enumerated() where !draggedGroupIDs.contains(target.id) {
            let frame: CGRect
            if state.browsingStyle == .paged && containerSize.width > 200 {
                frame = mainGridSlotRect(forSlotIndex: slotIdx)
            } else if let recorded = cellFrames[target.id] {
                frame = recorded
            } else {
                continue
            }

            let hitRect = frame.insetBy(dx: -2, dy: -2)
            guard hitRect.contains(point) else { continue }

            // Replicate `LaunchpadContentView` (`0x100111b4c`–`0x100111bbc`):
            // Each cell has an inner `itemSide x itemSide` `contentView` centered horizontally in `cellWidth`.
            // - Center core of `contentView` (`±max(18.0, itemSide * 0.27)` horizontally, within icon vertical bounds): `.mergeIntoFolder` (`action = 2`)
            // - Left of center (`point.x < frame.midX`) outside merge core: `.moveBefore` (`action = 0`)
            // - Right of center (`point.x >= frame.midX`) outside merge core: `.moveAfter` (`action = 1`)
            let itemSide = currentMetrics?.itemSide ?? 96.0
            let labelAreaHeight: CGFloat = state.hideNames ? 0.0 : 24.0
            let totalContentHeight = itemSide + labelAreaHeight
            let dxFromCenter = point.x - frame.midX
            let iconTopY = frame.minY + max(0.0, floor((frame.height - totalContentHeight) * 0.5))
            let iconBottomY = iconTopY + itemSide
            let mergeHalfWidth = max(18.0, itemSide * 0.27)
            let isInsideIconMergeCore = canMergeIntoTarget
                && abs(dxFromCenter) <= mergeHalfWidth
                && point.y >= iconTopY + itemSide * 0.10
                && point.y <= iconBottomY - itemSide * 0.08

            if isInsideIconMergeCore {
                reorderHoverWorkItem?.cancel()
                lastReorderTargetKey = nil
                if mergeTargetGroupID != target.id && pendingMergeCandidateID != target.id {
                    pendingMergeCandidateID = target.id
                    mergeHoverWorkItem?.cancel()
                    let generation = sessionGeneration
                    let mergeWork = DispatchWorkItem { [weak self] in
                        guard self?.sessionGeneration == generation else { return }
                        guard let self = self, self.isDragging, self.pendingMergeCandidateID == target.id else { return }
                        withAnimation(.easeInOut(duration: 0.18)) {
                            self.mergeTargetGroupID = target.id
                            self.incomingDropApp = self.dragPreviewGroups.first?.primaryApp
                        }
                    }
                    mergeHoverWorkItem = mergeWork
                    // Observed at `0x10010f8f0`: `0.10s` (`0x3fb999999999999a`) dwell before activating merge target
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.10, execute: mergeWork)
                }
                return
            } else {
                mergeHoverWorkItem?.cancel()
                pendingMergeCandidateID = nil
                clearMergeTarget()

                let insertAfter = dxFromCenter >= 0
                let key = "\(target.id)-\(insertAfter ? "after" : "before")"
                if lastReorderTargetKey != key {
                    lastReorderTargetKey = key
                    reorderHoverWorkItem?.cancel()
                    let generation = sessionGeneration
                    let work = DispatchWorkItem { [weak self] in
                        guard self?.sessionGeneration == generation else { return }
                        guard let self = self, self.isDragging else { return }
                        // Observed at `0x10010d830`: `0.36s` `CAMediaTimingFunction(name: .easeInEaseOut)`
                        withAnimation(.easeInOut(duration: 0.36)) {
                            appManager.reorderGroup(
                                draggedID: primaryDraggedID,
                                targetID: target.id,
                                insertAfter: insertAfter,
                                save: false
                            )
                        }
                        self.refreshCurrentPageSlotFrames()
                    }
                    reorderHoverWorkItem = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: work)
                }
                return
            }
        }

        // Not hovering any cell: clear merge target and check `.moveToEnd` (`pendingDropAction == 3`, `0x100113c98`)
        mergeHoverWorkItem?.cancel()
        pendingMergeCandidateID = nil
        clearMergeTarget()

        if let lastIdx = pageGroups.indices.last {
            let lastGroup = pageGroups[lastIdx]
            let lastFrame = (state.browsingStyle == .paged && containerSize.width > 200)
                ? mainGridSlotRect(forSlotIndex: lastIdx)
                : (cellFrames[lastGroup.id] ?? .zero)

            if lastGroup.id != primaryDraggedID && !lastFrame.isEmpty {
                let isAfterLast = (point.y > lastFrame.maxY) || (point.y >= lastFrame.minY && point.x > lastFrame.maxX + 12)
                if isAfterLast {
                    let key = "moveToEnd-\(state.currentPage)"
                    if lastReorderTargetKey != key {
                        lastReorderTargetKey = key
                        reorderHoverWorkItem?.cancel()
                        let generation = sessionGeneration
                        let work = DispatchWorkItem { [weak self] in
                            guard self?.sessionGeneration == generation else { return }
                            guard let self = self, self.isDragging else { return }
                            withAnimation(.easeInOut(duration: 0.36)) {
                                appManager.moveGroupToEndOfPage(
                                    draggedID: primaryDraggedID,
                                    targetPage: state.currentPage,
                                    save: false
                                )
                            }
                            self.refreshCurrentPageSlotFrames()
                        }
                        reorderHoverWorkItem = work
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.10, execute: work)
                    }
                }
            }
        } else if state.browsingStyle == .paged {
            // Empty page: move dragged group onto this page immediately
            let key = "moveToEmptyPage-\(state.currentPage)"
            if lastReorderTargetKey != key {
                lastReorderTargetKey = key
                withAnimation(.easeInOut(duration: 0.36)) {
                    appManager.moveGroupToEndOfPage(
                        draggedID: primaryDraggedID,
                        targetPage: state.currentPage,
                        save: false
                    )
                }
                refreshCurrentPageSlotFrames()
            }
        }
    }

    private func evaluateOpenedFolderHover(folderID: String, draggedAppID: String, at point: CGPoint) {
        let appManager = ApplicationManager.shared
        guard let folder = appManager.allGroups.first(where: { $0.id == folderID }) else { return }

        for targetApp in folder.apps where targetApp.id != draggedAppID {
            guard let frame = openedFolderAppFrames[targetApp.id] else { continue }
            guard frame.insetBy(dx: -4, dy: -4).contains(point) else { continue }
            let insertAfter = (point.x - frame.minX) > frame.width * 0.5
            let key = "folder-\(targetApp.id)-\(insertAfter)"
            if lastReorderTargetKey != key {
                lastReorderTargetKey = key
                reorderHoverWorkItem?.cancel()
                let generation = sessionGeneration
                let work = DispatchWorkItem { [weak self] in
                    guard self?.sessionGeneration == generation else { return }
                    guard let self = self, self.isDragging else { return }
                    withAnimation(.easeInOut(duration: 0.36)) {
                        appManager.reorderAppInFolder(
                            folderID: folderID,
                            draggedAppID: draggedAppID,
                            targetAppID: targetApp.id,
                            insertAfter: insertAfter,
                            save: false
                        )
                    }
                }
                reorderHoverWorkItem = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: work)
            }
            return
        }

        // Check `.moveToEnd` inside folder (`0x10010d830`)
        if let lastApp = folder.apps.last,
           lastApp.id != draggedAppID,
           let lastFrame = openedFolderAppFrames[lastApp.id] {
            if point.y > lastFrame.maxY || (point.y >= lastFrame.minY && point.x > lastFrame.maxX + 10) {
                let key = "folder-moveToEnd"
                if lastReorderTargetKey != key {
                    lastReorderTargetKey = key
                    reorderHoverWorkItem?.cancel()
                    let generation = sessionGeneration
                    let work = DispatchWorkItem { [weak self] in
                        guard self?.sessionGeneration == generation else { return }
                        guard let self = self, self.isDragging else { return }
                        withAnimation(.easeInOut(duration: 0.36)) {
                            appManager.moveAppToEndOfFolder(folderID: folderID, draggedAppID: draggedAppID, save: false)
                        }
                    }
                    reorderHoverWorkItem = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.10, execute: work)
                }
            }
        }
    }

    // MARK: - Rubber-Band Marquee Selection (`SelectionMarqueeView`, `0x100140000`)

    public func updateMarqueeSelection(start: CGPoint, current: CGPoint) {
        let appManager = ApplicationManager.shared
        guard appManager.openedFolderID == nil, !isDragging else { return }
        if !isMarqueeSelecting {
            isMarqueeSelecting = true
            marqueeStartPoint = start
        }
        marqueeCurrentPoint = current
        let rect = marqueeRect
        let pageGroups = AppState.shared.browsingStyle == .paged
            ? appManager.groups(forPage: AppState.shared.currentPage)
            : appManager.filteredGroups

        var selected = Set<String>()
        for (idx, grp) in pageGroups.enumerated() {
            let cellRect = (AppState.shared.browsingStyle == .paged && containerSize.width > 200)
                ? mainGridSlotRect(forSlotIndex: idx)
                : (cellFrames[grp.id] ?? .zero)
            if !cellRect.isEmpty && rect.intersects(cellRect.insetBy(dx: 12, dy: 12)) {
                selected.insert(grp.id)
            }
        }
        appManager.selectedGroupIDs = selected
    }

    public func endMarqueeSelection() {
        isMarqueeSelecting = false
    }

    private func clearMergeTarget() {
        if mergeTargetGroupID != nil || incomingDropApp != nil {
            withAnimation(.easeInOut(duration: 0.18)) {
                mergeTargetGroupID = nil
                incomingDropApp = nil
            }
        }
    }

    public func cancelDrag() {
        ApplicationManager.shared.cancelDragLayout()
        resetDragState()
    }

    public func resetDragState() {
        sessionGeneration &+= 1
        pressActivation.cancel()

        reorderHoverWorkItem?.cancel()
        mergeHoverWorkItem?.cancel()
        edgeFlipWorkItem?.cancel()
        longPressWorkItem?.cancel()
        activeEdgeDirection = 0
        lastReorderTargetKey = nil
        pendingMergeCandidateID = nil
        activePressGroup = nil
        activePressFolder = nil
        activePressFolderApp = nil
        pressStartLocation = .zero
        pressedItemID = nil
        isDragging = false
        isCommittingDrop = false
        dropCommitScale = 1.0
        draggedGroupIDs = []
        dragPreviewGroups = []
        draggedFolderID = nil
        draggedFolderApp = nil
        mergeTargetGroupID = nil
        incomingDropApp = nil
    }
}

/// Floating Drag Preview replicating `LaunchpadDragPreviewView`, `LaunchpadDragCardView`, and `LaunchpadDragCountBadge`
/// (`0x100145cf0`–`0x10014a500`):
/// - Lifts the dragged icon(s) at `0.85` opacity and `1.06x` scale
/// - In multi-drag (`dragPreviewGroups.count > 1`), fans up to 5 cards with slight rotation/offset and shows a red capsule count badge
public struct LaunchpadDragPreviewOverlay: View {
    @ObservedObject var dragSession = LaunchpadDragSession.shared
    @ObservedObject var state = AppState.shared

    private var iconDimension: CGFloat {
        dragSession.currentMetrics?.itemSide ?? 96.0
    }

    public var body: some View {
        let previewItems = Array(dragSession.dragPreviewGroups.prefix(5))
        let totalCount = dragSession.dragPreviewGroups.count

        ZStack(alignment: .topTrailing) {
            ForEach(Array(previewItems.enumerated().reversed()), id: \.element.id) { index, grp in
                let fanAngle: Double = index == 0 ? 0 : (index % 2 == 1 ? Double(index) * 4.5 : -Double(index) * 4.0)
                let fanOffset = CGSize(
                    width: CGFloat(index) * (index % 2 == 1 ? 6.0 : -5.0),
                    height: -CGFloat(index) * 4.0
                )
                dragCardView(for: grp, isPrimary: index == 0 && totalCount == 1)
                    .rotationEffect(.degrees(fanAngle))
                    .offset(fanOffset)
            }

            // `LaunchpadDragCountBadge` (`0x100149800`) when multi-dragging > 1 items
            if totalCount > 1 {
                Text("\(totalCount)")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 8)
                    .frame(minWidth: 26, minHeight: 26)
                    .background(
                        Capsule()
                            .fill(Color.red)
                            .overlay(Capsule().stroke(Color.white, lineWidth: 1.8))
                    )
                    .shadow(color: .black.opacity(0.35), radius: 4, x: 0, y: 2)
                    .offset(x: 6, y: -6)
            }
        }
        .scaleEffect(dragSession.dropCommitScale)
        .opacity(0.88)
        .position(x: dragSession.cursorLocation.x, y: dragSession.cursorLocation.y)
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private func dragCardView(for group: LaunchpadGroup, isPrimary: Bool) -> some View {
        let itemSide = iconDimension
        VStack(spacing: 8) {
            if group.isFolder {
                // `0x100154454` & `0x100154630`: `folderSide = trunc(itemSide * 0.81)`, `cornerRadius = round(max(4.0, folderSide * 0.26))`
                let boxSize = trunc(itemSide * 0.81)
                let cornerRadius = round(max(4.0, boxSize * 0.26))
                ZStack {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(Color.white.opacity(0.24))
                        .overlay(
                            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                                .stroke(Color.white.opacity(0.36), lineWidth: 1)
                        )
                        .frame(width: boxSize, height: boxSize)
                        .shadow(color: .black.opacity(0.38), radius: 12, x: 0, y: 6)

                    let previewApps = Array(group.apps.prefix(9))
                    // `0x1002eedd0`: `miniIconSide = folderSide * 0.24`, `miniSpacing = folderSide * 0.024`
                    let miniSize = boxSize * 0.24
                    let miniSpacing = boxSize * 0.024
                    LazyVGrid(
                        columns: Array(repeating: GridItem(.fixed(miniSize), spacing: miniSpacing), count: 3),
                        alignment: .leading,
                        spacing: miniSpacing
                    ) {
                        ForEach(previewApps) { app in
                            Image(nsImage: AppIconRepository.shared.icon(for: app, pointSize: 48))
                                .resizable()
                                .interpolation(.high)
                                .frame(width: miniSize, height: miniSize)
                        }
                    }
                    .frame(
                        width: miniSize * 3 + miniSpacing * 2,
                        height: miniSize * 3 + miniSpacing * 2,
                        alignment: .topLeading
                    )
                }
                .frame(width: itemSide, height: itemSide)
            } else if let app = group.primaryApp {
                Image(nsImage: AppIconRepository.shared.icon(for: app))
                    .resizable()
                    .interpolation(.high)
                    .frame(width: itemSide, height: itemSide)
                    .shadow(color: .black.opacity(0.42), radius: 14, x: 0, y: 8)
            }

            if isPrimary && !state.hideNames {
                Text(group.name)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundColor(.white)
                    .shadow(color: .black.opacity(0.65), radius: 2, x: 0, y: 1)
                    .lineLimit(1)
                    .frame(width: itemSide + 16, height: 20)
            }
        }
    }
}

/// Main Launchpad interactive interface replicating `LaunchpadContentView`, `LaunchpadAppView`, `LaunchpadFolderView`
public struct LaunchpadRootView: View {
    @ObservedObject var state = AppState.shared
    @ObservedObject var appManager = ApplicationManager.shared
    @ObservedObject var pager = PagerInteractionState.shared
    @ObservedObject var dragSession = LaunchpadDragSession.shared
    public let backgroundViewController: BackgroundViewController
    @FocusState private var isSearchFocused: Bool

    public init(
        backgroundViewController: BackgroundViewController = LaunchpadWindowController.shared.backgroundViewController ?? BackgroundViewController()
    ) {
        self.backgroundViewController = backgroundViewController
    }

    public var body: some View {
        GeometryReader { geo in
            let _ = pager.screenLayoutRevision
            let screen = LaunchpadWindowController.shared.currentTargetScreen()
            let metrics = LaunchpadScreenLayoutMetrics.compute(
                for: screen,
                displayMode: state.displayMode,
                columns: state.columnsPerPage,
                rows: state.rowsPerPage,
                hideDock: state.hideDock
            )
            let cols = metrics.columns
            let rows = metrics.rows
            let pageCount = max(1, appManager.totalPages)
            let isFullScreen = (metrics.displayMode == .fullScreen)
            let safeSize = metrics.safeFrame.size
            let topHeaderHeight = metrics.topHeaderHeight
            let bottomFooterHeight = metrics.bottomFooterHeight
            let gridAreaHeight = metrics.gridTotalHeight

            ZStack {
                if !isFullScreen {
                    // Transparent outer 5% scale headroom area (`ceil(innerSize * 1.05)` from `0x1000195b8`)
                    Color.clear
                        .contentShape(Rectangle())
                        .overlay(blankPointerSurface)
                }

                // `surfaceView` (`0x100019e18`: fills screen in `.fullScreen`, or `innerSize` with `cornerRadius = 30.0` in `.window`)
                ZStack(alignment: .topLeading) {
                    // 1. Background Layer across `surfaceSize` (opacity-only fade in `.fullScreen`, card-clipped in `.window`)
                    backgroundLayer(size: metrics.surfaceSize)
                        .frame(width: metrics.surfaceSize.width, height: metrics.surfaceSize.height)
                        .clipped()
                        .opacity(pager.transitionOpacity)
                        .contentShape(Rectangle())
                        .overlay(blankPointerSurface)

                    // 2. Safe-Area Content (`safeFrame` inset by Notch / MenuBar / Dock from `0x10010153c`–`0x1001018e0`)
                    VStack(spacing: 0) {
                        // Top Bar (`88.0` in `.fullScreen` with `16.0` top offset and `240x40` search bar; `70.0` in `.window` with `56.0` search header + `14.0` gap)
                        topBarView(metrics: metrics)
                            .frame(width: safeSize.width, height: topHeaderHeight)

                        // 3. Grid Content (`columnSize = 114x108` & `itemSide = 74` in `.window`; dynamic `columnSize` & `itemSide` in `.fullScreen`)
                        ZStack {
                            if appManager.filteredGroups.isEmpty {
                                emptySearchPlaceholder
                            } else if !appManager.currentSearchQuery.isEmpty {
                                searchResultsGridContent(
                                    metrics: metrics,
                                    cols: cols,
                                    rows: rows,
                                    containerWidth: safeSize.width,
                                    gridHeight: gridAreaHeight
                                )
                            } else if state.browsingStyle == .paged {
                                animatedPagedGridContent(
                                    metrics: metrics,
                                    cols: cols,
                                    rows: rows,
                                    pageCount: pageCount,
                                    containerWidth: safeSize.width,
                                    gridHeight: gridAreaHeight
                                )
                            } else {
                                verticalScrollGridContent(
                                    metrics: metrics,
                                    cols: cols,
                                    rows: rows,
                                    containerWidth: safeSize.width,
                                    gridHeight: gridAreaHeight
                                )
                            }

                            if !appManager.selectedGroupIDs.isEmpty && !dragSession.isDragging {
                                VStack {
                                    multiSelectToolbar
                                        .padding(.top, 4)
                                    Spacer()
                                }
                            }
                        }
                        .frame(width: safeSize.width, height: gridAreaHeight)

                        // 4. Bottom Page Dots (`24.0` height positioned `16.0` above `safeFrame.maxY` at `0x1001023c8`)
                        bottomBarView(pageCount: pageCount, isFullScreen: isFullScreen)
                            .frame(width: safeSize.width, height: bottomFooterHeight)
                    }
                    .frame(width: safeSize.width, height: safeSize.height)
                    .padding(.top, metrics.safeTopInset)
                    .padding(.bottom, metrics.safeBottomInset)
                    .padding(.leading, metrics.safeLeftInset)
                    .padding(.trailing, metrics.safeRightInset)
                    .frame(width: metrics.surfaceSize.width, height: metrics.surfaceSize.height, alignment: .topLeading)
                    .scaleEffect(
                        (appManager.openedFolderID != nil ? 0.94 : 1.0) * (isFullScreen ? pager.transitionScale : 1.0),
                        anchor: .center
                    )
                    .opacity((appManager.openedFolderID != nil ? 0.001 : 1.0) * pager.transitionOpacity)
                    .allowsHitTesting(appManager.openedFolderID == nil)
                    .animation(.easeInOut(duration: 0.28), value: appManager.openedFolderID != nil)

                    // 5. Rubber-band Marquee Selection Rectangle (`SelectionMarqueeView` at `0x100140000`)
                    if dragSession.isMarqueeSelecting {
                        let mRect = dragSession.marqueeRect
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.accentColor.opacity(0.18))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .stroke(Color.accentColor.opacity(0.75), lineWidth: 1.2)
                            )
                            .frame(width: mRect.width, height: mRect.height)
                            .position(x: mRect.midX, y: mRect.midY)
                            .allowsHitTesting(false)
                            .zIndex(8)
                    }

                    // 6. Opened Folder Overlay (`LaunchpadContentView+Folder.swift` `0x10011c578`–`0x100128488`)
                    if let folderID = appManager.openedFolderID,
                       let folder = appManager.allGroups.first(where: { $0.id == folderID }) {
                        OpenedFolderOverlayView(
                            group: folder,
                            metrics: metrics,
                            sourceFolderRect: dragSession.folderIconFrames[folderID] ?? dragSession.lastOpenedFolderSourceRect
                        )
                        .id(folderID)
                        .zIndex(10)
                    }

                    // 7. Floating Drag Preview (`LaunchpadDragPreviewView` `0x100145cf0`)
                    if dragSession.isDragging && !dragSession.dragPreviewGroups.isEmpty {
                        LaunchpadDragPreviewOverlay()
                            .zIndex(20)
                    }

                    // 7b. Screen-Edge Drag Page-Flip Indicator (`0x10011064c`–`0x1001124e4`)
                    if dragSession.isDragging && dragSession.activeEdgeDirection != 0 {
                        HStack {
                            if dragSession.activeEdgeDirection < 0 {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                                        .fill(Color.white.opacity(0.14))
                                        .frame(width: 36, height: 120)
                                    Image(systemName: "chevron.compact.left")
                                        .font(.system(size: 28, weight: .semibold))
                                        .foregroundColor(.white.opacity(0.85))
                                }
                                .padding(.leading, 10)
                                .transition(.opacity.combined(with: .scale))
                            }
                            Spacer()
                            if dragSession.activeEdgeDirection > 0 {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                                        .fill(Color.white.opacity(0.14))
                                        .frame(width: 36, height: 120)
                                    Image(systemName: "chevron.compact.right")
                                        .font(.system(size: 28, weight: .semibold))
                                        .foregroundColor(.white.opacity(0.85))
                                }
                                .padding(.trailing, 10)
                                .transition(.opacity.combined(with: .scale))
                            }
                        }
                        .frame(width: metrics.surfaceSize.width, height: metrics.surfaceSize.height)
                        .allowsHitTesting(false)
                        .animation(.easeInOut(duration: 0.18), value: dragSession.activeEdgeDirection)
                        .zIndex(25)
                    }

                    // 8. Status Toast (`LaunchpadContentView.showStatusMessage` `0x10010f7c4`)
                    if let toast = appManager.statusToastMessage {
                        VStack {
                            Spacer()
                            Text(toast)
                                .font(.system(size: 13.5, weight: .medium))
                                .foregroundColor(.white)
                                .padding(.horizontal, 18)
                                .padding(.vertical, 10)
                                .background(
                                    Capsule()
                                        .fill(Color.black.opacity(0.68))
                                        .overlay(Capsule().stroke(Color.white.opacity(0.22), lineWidth: 0.8))
                                )
                                .shadow(color: .black.opacity(0.35), radius: 10, x: 0, y: 4)
                                .padding(.bottom, metrics.safeBottomInset + bottomFooterHeight + 16)
                        }
                        .frame(width: metrics.surfaceSize.width, height: metrics.surfaceSize.height)
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                        .zIndex(30)
                    }
                }
                .coordinateSpace(name: "LaunchpadRootSpace")
                .frame(width: metrics.surfaceSize.width, height: metrics.surfaceSize.height)
                // `0x100019e18`: `surfaceView` has `cornerRadius = 30.0`, `cornerCurve = .continuous` in `.window` mode
                .clipShape(RoundedRectangle(cornerRadius: isFullScreen ? 0.0 : 30.0, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: isFullScreen ? 0.0 : 30.0, style: .continuous)
                        .stroke(Color.white.opacity(isFullScreen ? 0.0 : 0.22), lineWidth: isFullScreen ? 0.0 : 1.0)
                )
                .shadow(
                    color: isFullScreen ? .clear : .black.opacity(0.38 * pager.transitionOpacity),
                    radius: isFullScreen ? 0 : 28,
                    x: 0,
                    y: isFullScreen ? 0 : 14
                )
                .scaleEffect(isFullScreen ? 1.0 : pager.transitionScale, anchor: .center)
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .onChange(of: metrics) { _, newMetrics in
                pager.cancelBlankAreaDrag()
                dragSession.containerSize = newMetrics.surfaceSize
                dragSession.currentMetrics = newMetrics
            }
            .onChange(of: pageCount) { _, newPageCount in
                pager.cancelBlankAreaDrag()
                if state.currentPage >= newPageCount {
                    withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                        state.currentPage = max(0, newPageCount - 1)
                    }
                }
            }
            .onAppear {
                dragSession.containerSize = metrics.surfaceSize
                dragSession.currentMetrics = metrics
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    isSearchFocused = true
                }
            }
        }
        .ignoresSafeArea(.all)
        .onChange(of: appManager.currentSearchQuery) { _, _ in pager.cancelBlankAreaDrag() }
        .onChange(of: appManager.openedFolderID) { _, _ in pager.cancelBlankAreaDrag() }
        .onChange(of: state.browsingStyle) { _, _ in pager.cancelBlankAreaDrag() }
        .onChange(of: state.currentPage) { _, page in
            // A delayed page notification must not cancel a new press that
            // already began on the destination page.
            if let session = pager.blankAreaDrag, session.initialPage != page {
                pager.cancelBlankAreaDrag()
            }
        }
        .onDisappear { pager.cancelBlankAreaDrag() }
    }

    private var blankPointerSurface: BlankAreaPointerSurface {
        BlankAreaPointerSurface(reboundDeadline: {
            let eligible = LaunchpadWindowController.shared.isVisible
                && !LaunchpadWindowController.shared.hasVisibleAuxiliaryWindow
                && state.browsingStyle == .paged && appManager.currentSearchQuery.isEmpty
                && !pager.isDragging && pager.blankAreaDrag == nil
                && !dragSession.isDragging && !dragSession.isCommittingDrop && dragSession.pressedItemID == nil
                && appManager.openedFolderID == nil && !appManager.isUninstallJiggleMode
                && appManager.selectedGroupIDs.isEmpty && appManager.inlineRenamingGroupID == nil
                && appManager.inlineRenamingFolderAppID == nil
            return eligible && pager.reboundTapDeadline > 0 ? pager.reboundTapDeadline : nil
        }, dismissOnReboundTap: { LaunchpadWindowController.shared.hide() }, onEvent: handleBlankAreaPointer)
    }

    private func handleBlankAreaPointer(_ event: BlankAreaPointerSurface.Event) {
        if event.phase == .cancelled {
            guard pager.blankAreaPointerID == event.id else { return }
            withAnimation(.spring(response: 0.35, dampingFraction: 0.88)) {
                pager.cancelBlankAreaDrag()
            }
            return
        }
        if event.phase == .began {
            pager.cancelBlankAreaDrag()
            guard !dragSession.isDragging, !dragSession.isCommittingDrop,
                  dragSession.pressedItemID == nil else { return }
            let pageCount = max(1, appManager.totalPages)
            pager.blankAreaPointerID = event.id
            pager.blankAreaDrag = BlankAreaDragSession(
                initialPage: min(max(0, state.currentPage), pageCount - 1),
                pageCount: pageCount,
                width: max(1, dragSession.currentMetrics?.safeFrame.width ?? dragSession.containerSize.width),
                allowsPaging: state.browsingStyle == .paged && appManager.currentSearchQuery.isEmpty
                    && appManager.openedFolderID == nil,
                selects: NSEvent.modifierFlags.contains(.command) && appManager.openedFolderID == nil
            )
        }
        guard pager.blankAreaPointerID == event.id, var session = pager.blankAreaDrag else { return }
        // AppKit points use a fixed window coordinate space, with Y increasing up.
        let translation = CGSize(width: event.location.x - event.start.x,
                                 height: event.start.y - event.location.y)
        session.update(translation)
        pager.blankAreaDrag = session
        if event.phase == .ended {
            withAnimation(.spring(response: 0.35, dampingFraction: 0.88)) {
                pager.cancelBlankAreaDrag()
                if session.mode == .paging {
                    pager.beginPageRebound()
                    state.currentPage = min(max(0, appManager.totalPages - 1), session.targetPage(
                        translation: translation.width))
                }
            }
            if session.isTap { handleBlankAreaTap() }
        } else if session.mode == .paging {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                pager.isDragging = true
                pager.dragOffset = session.offset(for: translation.width)
            }
        } else if session.mode == .marquee {
            let windowHeight = dragSession.currentMetrics?.windowSize.height ?? dragSession.containerSize.height
            let origin = dragSession.currentMetrics?.surfaceOriginInWindow ?? .zero
            func rootPoint(_ point: CGPoint) -> CGPoint {
                CGPoint(x: point.x - origin.x, y: windowHeight - point.y - origin.y)
            }
            dragSession.updateMarqueeSelection(start: rootPoint(event.start), current: rootPoint(event.location))
        }
    }

    // MARK: - Blank Area Click Dismissal Handler
    private func handleBlankAreaTap() {
        if appManager.inlineRenamingGroupID != nil || appManager.inlineRenamingFolderAppID != nil {
            appManager.inlineRenamingGroupID = nil
            appManager.inlineRenamingFolderAppID = nil
        } else if appManager.openedFolderID != nil {
            withAnimation(.easeInOut(duration: 0.28)) {
                appManager.openedFolderID = nil
            }
        } else if appManager.isUninstallJiggleMode {
            withAnimation(.spring(response: 0.24, dampingFraction: 0.78)) {
                appManager.isUninstallJiggleMode = false
            }
        } else if !appManager.selectedGroupIDs.isEmpty {
            appManager.selectedGroupIDs.removeAll()
        } else if AuxiliaryWindowPolicy.shouldDismissLaunchpadOnBlankTap(
            hasVisibleAuxiliaryWindow: LaunchpadWindowController.shared.hasVisibleAuxiliaryWindow
        ) {
            LaunchpadWindowController.shared.hide()
        }
    }

    // MARK: - Edge-to-Edge Background Layer
    /// Hosts `BackgroundViewController` replicating LaunchOS 2.5.1 (`0x10002ea84`–`0x100033508`).
    @ViewBuilder
    private func backgroundLayer(size: CGSize) -> some View {
        BackgroundViewControllerRepresentable(controller: backgroundViewController)
            .frame(width: size.width, height: size.height)
            .ignoresSafeArea(.all)
    }

    // MARK: - Top Bar Replicating `LaunchpadContentView` (`0x1001021a8`–`0x100102348`)
    /// - In `.fullScreen` mode: `searchView` has top offset `16.0` inside `safeFrame`, width `240.0`, height `40.0` (total top header `88.0`).
    /// - In `.window` mode: `searchView` has top offset `0.0`, height `56.0` across `safeFrame.width`, followed by `14.0` gap before row 0 (`70.0` total).
    private func topBarView(metrics: LaunchpadScreenLayoutMetrics) -> some View {
        let isFullScreen = (metrics.displayMode == .fullScreen)
        let horizontalMargin = max(22.0, metrics.horizontalMargin)
        return ZStack(alignment: .top) {
            // Blank space in top bar dismisses LaunchOS
            Color.white.opacity(0.001)
                .contentShape(Rectangle())
                .overlay(blankPointerSurface)

            VStack(spacing: 0) {
                Spacer()
                    .frame(height: metrics.searchBarTopOffset)

                ZStack {
                    // Center: Search Input Box (`240x40` capsule in `.fullScreen`, or centered in `56pt` header in `.window`)
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .foregroundColor(.white.opacity(0.75))
                            .font(.system(size: 13, weight: .medium))

                        TextField("搜索应用", text: $appManager.currentSearchQuery)
                            .textFieldStyle(.plain)
                            .font(.system(size: 13))
                            .foregroundColor(.white)
                            .focused($isSearchFocused)
                            .onSubmit {
                                appManager.launchSelectedSearchApp()
                            }

                        if !appManager.currentSearchQuery.isEmpty {
                            Button {
                                appManager.currentSearchQuery = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundColor(.white.opacity(0.7))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 14)
                    .frame(width: 240, height: isFullScreen ? 40 : 36)
                    .background(
                        Capsule()
                            .fill(Color.white.opacity(0.14))
                            .overlay(
                                Capsule()
                                    .stroke(Color.white.opacity(0.22), lineWidth: 0.8)
                            )
                    )

                    // Left & Right symmetric action bar aligned with grid margins
                    HStack(spacing: 10) {
                        // Left: Page / App count badge for visual balance
                        HStack(spacing: 6) {
                            Image(systemName: "square.grid.3x3.fill")
                                .font(.system(size: 12, weight: .semibold))
                            Text("\(appManager.allGroups.reduce(0) { $0 + $1.apps.count }) 个应用")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .foregroundColor(.white.opacity(0.72))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(Color.white.opacity(0.10)))

                        Spacer()
                            .allowsHitTesting(false)

                        // Right: Quick Action Buttons
                        HStack(spacing: 10) {
                            Button {
                                withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                                    state.browsingStyle = (state.browsingStyle == .paged) ? .scroll : .paged
                                }
                            } label: {
                                Image(systemName: state.browsingStyle == .paged ? "rectangle.grid.3x2" : "scroll")
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundColor(.white.opacity(0.88))
                                    .frame(width: 30, height: 30)
                                    .background(Circle().fill(Color.white.opacity(0.12)))
                            }
                            .buttonStyle(.plain)
                            .help("切换分页 / 垂直滚动模式")

                            Button {
                                state.displayMode = (state.displayMode == .fullScreen) ? .window : .fullScreen
                                LaunchpadWindowController.shared.reconfigureWindowMode()
                            } label: {
                                Image(systemName: state.displayMode == .fullScreen ? "macwindow" : "arrow.up.left.and.arrow.down.right")
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundColor(.white.opacity(0.88))
                                    .frame(width: 30, height: 30)
                                    .background(Circle().fill(Color.white.opacity(0.12)))
                            }
                            .buttonStyle(.plain)
                            .help("切换全屏 / 悬浮窗口模式")

                            Button {
                                ReorganizeLayoutWindowController.shared.showWindow()
                            } label: {
                                Image(systemName: "wand.and.stars")
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundColor(.white.opacity(0.88))
                                    .frame(width: 30, height: 30)
                                    .background(Circle().fill(Color.white.opacity(0.12)))
                            }
                            .buttonStyle(.plain)
                            .help("智能整理布局")

                            Button {
                                PreferencesWindowController.shared.showWindow()
                            } label: {
                                Image(systemName: "gearshape")
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundColor(.white.opacity(0.88))
                                    .frame(width: 30, height: 30)
                                    .background(Circle().fill(Color.white.opacity(0.12)))
                            }
                            .buttonStyle(.plain)
                            .help("打开 LaunchPad 偏好设置")
                        }
                    }
                    .padding(.horizontal, horizontalMargin)
                }
                .frame(width: metrics.safeFrame.width, height: metrics.searchBarSize.height)
                .overlay(alignment: .bottom) {
                    if !isFullScreen {
                        Rectangle()
                            .fill(Color.white.opacity(0.10))
                            .frame(height: 0.5)
                    }
                }

                Spacer(minLength: 0)
            }
        }
    }

    // MARK: - Multi-Select Action Bar
    private var multiSelectToolbar: some View {
        HStack(spacing: 14) {
            Label("已选中 \(appManager.selectedGroupIDs.count) 项", systemImage: "checkmark.circle.fill")
                .font(.subheadline.weight(.medium))
                .foregroundColor(.white)

            Button("合并新建文件夹") {
                appManager.createFolder(withGroupIDs: appManager.selectedGroupIDs)
            }
            .buttonStyle(.borderedProminent)
            .disabled(appManager.selectedGroupIDs.count < 2)

            Button("取消选择") {
                appManager.selectedGroupIDs.removeAll()
            }
            .buttonStyle(.bordered)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
        .background(Capsule().fill(Color.black.opacity(0.45)))
    }

    // MARK: - Empty Search State
    private var emptySearchPlaceholder: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "magnifyingglass")
                .font(.system(size: 44, weight: .light))
                .foregroundColor(.white.opacity(0.40))
            Text("暂无结果")
                .font(.system(size: 20, weight: .medium))
                .foregroundColor(.white.opacity(0.85))
            Text("未找到与“\(appManager.currentSearchQuery)”匹配的应用程序")
                .font(.system(size: 13, weight: .regular))
                .foregroundColor(.white.opacity(0.55))
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .overlay(blankPointerSurface)
    }

    // MARK: - Animated Horizontal Sliding Pager with Symmetric Fixed Matrix
    private func animatedPagedGridContent(
        metrics: LaunchpadScreenLayoutMetrics,
        cols: Int,
        rows: Int,
        pageCount: Int,
        containerWidth: CGFloat,
        gridHeight: CGFloat
    ) -> some View {
        let safePage = min(max(0, state.currentPage), pageCount - 1)
        let horizontalMargin = metrics.horizontalMargin
        let cellWidth = metrics.columnSize.width
        let cellHeight = metrics.columnSize.height
        let itemSide = metrics.itemSide

        // Keep blank-space input outside the animated page strip. A press on a
        // moving page/cell can lose its gesture as the spring settles underneath it.
        return ZStack(alignment: .leading) {
            Color.white.opacity(0.001)
                .contentShape(Rectangle())
                .overlay(blankPointerSurface)

            HStack(spacing: 0) {
                ForEach(0..<pageCount, id: \.self) { pageIndex in
                    let pageGroups = appManager.groups(forPage: pageIndex)
                    symmetricPageMatrix(
                        pageGroups: pageGroups,
                        cols: cols,
                        rows: rows,
                        cellWidth: cellWidth,
                        cellHeight: cellHeight,
                        itemSide: itemSide,
                        horizontalMargin: horizontalMargin
                    )
                    .frame(width: containerWidth, height: gridHeight)
                }
            }
            .frame(width: containerWidth * CGFloat(pageCount), height: gridHeight, alignment: .leading)
            .offset(x: -CGFloat(safePage) * containerWidth + pager.dragOffset)
            .animation(
                pager.isDragging
                    ? .interactiveSpring(response: 0.15, dampingFraction: 0.95)
                    : .spring(response: 0.38, dampingFraction: 0.86),
                value: safePage
            )
            .animation(
                pager.isDragging ? nil : .spring(response: 0.35, dampingFraction: 0.88),
                value: pager.dragOffset
            )
        }
        .frame(width: containerWidth, height: gridHeight, alignment: .leading)
        .clipped()
    }

    /// Renders an exact `rows × cols` matrix where every slot has identical `(cellWidth, cellHeight)`.
    /// Keying `ForEach` by stable `group.id` and positioning each cell at its mathematical `(centerX, centerY)`
    /// replicates `LaunchpadContentView.layout(animated: true)` (`0.36s` `.easeInEaseOut` at `0x10010d830`),
    /// so sibling icons smoothly glide in 2D space (horizontally within a row and diagonally across row boundaries).
    @ViewBuilder
    private func symmetricPageMatrix(
        pageGroups: [LaunchpadGroup],
        cols: Int,
        rows: Int,
        cellWidth: CGFloat,
        cellHeight: CGFloat,
        itemSide: CGFloat,
        horizontalMargin: CGFloat
    ) -> some View {
        let gridWidth = cellWidth * CGFloat(cols)
        let gridHeight = cellHeight * CGFloat(rows)
        let visibleGroups = Array(pageGroups.prefix(rows * cols))

        // Only icons participate in hit testing here; blank space falls through
        // to the stationary pager background, including cell labels and margins.
        ZStack(alignment: .topLeading) {
            ForEach(Array(visibleGroups.enumerated()), id: \.element.id) { idx, group in
                let r = idx / cols
                let c = idx % cols
                let centerX = (CGFloat(c) + 0.5) * cellWidth
                let centerY = (CGFloat(r) + 0.5) * cellHeight

                gridCell(
                    for: group,
                    itemSide: itemSide,
                    cellSize: CGSize(width: cellWidth, height: cellHeight)
                )
                .frame(width: cellWidth, height: cellHeight)
                .position(x: centerX, y: centerY)
                .animation(.easeInOut(duration: 0.36), value: idx)
            }
        }
        .frame(width: gridWidth, height: gridHeight)
        .padding(.horizontal, horizontalMargin)
    }

    // MARK: - Search Results Dedicated Grid View (Native LaunchOS Symmetrical Layout)
    private func searchResultsGridContent(
        metrics: LaunchpadScreenLayoutMetrics,
        cols: Int,
        rows: Int,
        containerWidth: CGFloat,
        gridHeight: CGFloat
    ) -> some View {
        let horizontalMargin = metrics.horizontalMargin
        let cellWidth = metrics.columnSize.width
        let cellHeight = metrics.columnSize.height
        let itemSide = metrics.itemSide
        let allItems = appManager.filteredGroups
        let totalRows = Int(ceil(Double(allItems.count) / Double(cols)))
        let needsScroll = totalRows > rows

        return ScrollView(.vertical, showsIndicators: false) {
            ZStack(alignment: .top) {
                Color.white.opacity(0.001)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        handleBlankAreaTap()
                    }

                VStack(spacing: 0) {
                    ForEach(0..<totalRows, id: \.self) { r in
                        HStack(spacing: 0) {
                            ForEach(0..<cols, id: \.self) { c in
                                let idx = r * cols + c
                                ZStack(alignment: .center) {
                                    Color.white.opacity(0.001)
                                        .frame(width: cellWidth, height: cellHeight)
                                        .contentShape(Rectangle())
                                        .onTapGesture {
                                            handleBlankAreaTap()
                                        }

                                    if idx < allItems.count {
                                        gridCell(
                                            for: allItems[idx],
                                            itemSide: itemSide,
                                            cellSize: CGSize(width: cellWidth, height: cellHeight)
                                        )
                                    }
                                }
                                .frame(width: cellWidth, height: cellHeight)
                            }
                        }
                        .frame(height: cellHeight)
                    }
                }
                .padding(.horizontal, horizontalMargin)
            }
            .frame(minHeight: gridHeight, alignment: .top)
        }
        .frame(width: containerWidth, height: gridHeight)
        .disabled(!needsScroll)
    }

    // MARK: - Vertical Scroll Grid Content (Symmetrical Margins)
    private func verticalScrollGridContent(
        metrics: LaunchpadScreenLayoutMetrics,
        cols: Int,
        rows: Int,
        containerWidth: CGFloat,
        gridHeight: CGFloat
    ) -> some View {
        let horizontalMargin = metrics.horizontalMargin
        let usableWidth = metrics.gridTotalWidth
        let cellWidth = metrics.columnSize.width
        let cellHeight = metrics.columnSize.height
        let itemSide = metrics.itemSide
        let allItems = appManager.filteredGroups
        let totalRows = max(1, Int(ceil(Double(allItems.count) / Double(cols))))
        let contentHeight = CGFloat(totalRows) * cellHeight

        return ScrollView(.vertical, showsIndicators: true) {
            ZStack {
                Color.white.opacity(0.001)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        handleBlankAreaTap()
                    }

                ZStack(alignment: .topLeading) {
                    ForEach(Array(allItems.enumerated()), id: \.element.id) { idx, group in
                        let r = idx / cols
                        let c = idx % cols
                        let centerX = (CGFloat(c) + 0.5) * cellWidth
                        let centerY = (CGFloat(r) + 0.5) * cellHeight

                        ZStack(alignment: .center) {
                            Color.white.opacity(0.001)
                                .frame(width: cellWidth, height: cellHeight)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    handleBlankAreaTap()
                                }

                            gridCell(
                                for: group,
                                itemSide: itemSide,
                                cellSize: CGSize(width: cellWidth, height: cellHeight)
                            )
                        }
                        .frame(width: cellWidth, height: cellHeight)
                        .position(x: centerX, y: centerY)
                        .animation(.easeInOut(duration: 0.36), value: idx)
                    }
                }
                .frame(width: usableWidth, height: contentHeight)
                .padding(.horizontal, horizontalMargin)
                .padding(.vertical, 12)
            }
            .frame(minHeight: gridHeight, alignment: .top)
        }
        .frame(width: containerWidth, height: gridHeight)
    }

    // MARK: - Individual Grid Cell (Single App Group or Folder Group)
    @ViewBuilder
    private func gridCell(for group: LaunchpadGroup, itemSide: CGFloat, cellSize: CGSize) -> some View {
        Group {
            if group.isFolder {
                LaunchpadFolderCellView(
                    group: group,
                    iconDimension: itemSide,
                    cellSize: cellSize,
                    isMergeTarget: dragSession.mergeTargetGroupID == group.id,
                    incomingDropApp: dragSession.mergeTargetGroupID == group.id ? dragSession.incomingDropApp : nil
                )
            } else if let app = group.primaryApp {
                LaunchpadAppCellView(
                    group: group,
                    app: app,
                    iconDimension: itemSide,
                    cellSize: cellSize,
                    isMergeTarget: dragSession.mergeTargetGroupID == group.id
                )
            }
        }
        .opacity(dragSession.isGroupHiddenAsPlaceholder(group.id) ? 0.0 : 1.0)
        .contentShape(.interaction, LaunchpadIconHitShape(
            iconDimension: itemSide,
            includesDeleteButton: appManager.isUninstallJiggleMode && !group.isFolder,
            isRenaming: appManager.inlineRenamingGroupID == group.id
        ))
        .background(
            GeometryReader { cellGeo in
                Color.clear
                    .onAppear {
                        let rect = cellGeo.frame(in: .named("LaunchpadRootSpace"))
                        dragSession.cellFrames[group.id] = rect
                        if group.isFolder {
                            dragSession.folderIconFrames[group.id] = rect
                        }
                    }
                    .onChange(of: cellGeo.frame(in: .named("LaunchpadRootSpace"))) { _, newRect in
                        dragSession.cellFrames[group.id] = newRect
                        if group.isFolder {
                            dragSession.folderIconFrames[group.id] = newRect
                        }
                    }
            }
        )
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .named("LaunchpadRootSpace"))
                .onChanged { value in
                    let dist = hypot(value.location.x - value.startLocation.x, value.location.y - value.startLocation.y)
                    if dist <= 4.0 && !dragSession.isDragging {
                        dragSession.beginPress(
                            itemID: group.id,
                            group: group,
                            startLocation: value.startLocation
                        )
                    } else {
                        dragSession.updateMainGridDrag(for: group, locationInRoot: value.location)
                    }
                }
                .onEnded { value in
                    let dist = hypot(value.location.x - value.startLocation.x, value.location.y - value.startLocation.y)
                    if dragSession.isDragging {
                        dragSession.endMainGridDrag()
                    } else {
                        dragSession.cancelPress()
                        if dist <= 4.0 && dragSession.consumePressClick() {
                            handleCellClick(group: group)
                        }
                    }
                }
        )
    }

    private func handleCellClick(group: LaunchpadGroup) {
        if appManager.inlineRenamingGroupID != nil && appManager.inlineRenamingGroupID != group.id {
            appManager.inlineRenamingGroupID = nil
        }
        if NSEvent.modifierFlags.contains(.command) {
            if appManager.selectedGroupIDs.contains(group.id) {
                appManager.selectedGroupIDs.remove(group.id)
            } else {
                appManager.selectedGroupIDs.insert(group.id)
            }
            return
        }
        if group.isFolder {
            dragSession.lastOpenedFolderSourceRect = dragSession.folderIconFrames[group.id] ?? dragSession.cellFrames[group.id]
            withAnimation(.easeInOut(duration: 0.28)) {
                appManager.openedFolderID = group.id
            }
        } else if let app = group.primaryApp {
            if !appManager.isUninstallJiggleMode {
                LaunchpadWindowController.shared.hide()
                appManager.launchApp(app)
            }
        }
    }

    // MARK: - Bottom Page Indicator Dots (`0x1001023c8`: `safeFrame.minY + 16.0`, height `24.0`, centered at `safeFrame.midX`)
    @ViewBuilder
    private func bottomBarView(pageCount: Int, isFullScreen: Bool) -> some View {
        ZStack(alignment: .bottom) {
            // Blank space in bottom bar dismisses LaunchOS
            Color.white.opacity(0.001)
                .contentShape(Rectangle())
                .overlay(blankPointerSurface)

            if state.browsingStyle == .paged && appManager.currentSearchQuery.isEmpty && pageCount > 1 {
                HStack(spacing: 10) {
                    ForEach(0..<pageCount, id: \.self) { index in
                        Circle()
                            .fill(index == state.currentPage ? Color.white : Color.white.opacity(0.32))
                            .frame(width: 8, height: 8)
                            .scaleEffect(index == state.currentPage ? 1.18 : 1.0)
                            .animation(.spring(response: 0.28, dampingFraction: 0.8), value: state.currentPage)
                            .contentShape(Rectangle().inset(by: -6))
                            .onHover { hovering in
                                guard hovering, dragSession.isDragging, index != state.currentPage else { return }
                                withAnimation(.spring(response: 0.36, dampingFraction: 0.86)) {
                                    state.currentPage = index
                                }
                                dragSession.handlePageSwitchDuringDrag(to: index)
                            }
                            .onTapGesture {
                                guard index != state.currentPage else { return }
                                withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) {
                                    state.currentPage = index
                                }
                                dragSession.handlePageSwitchDuringDrag(to: index)
                            }
                    }
                }
                .padding(.horizontal, 16)
                .frame(height: 24)
                .background(Capsule().fill(Color.black.opacity(0.22)))
                .padding(.bottom, isFullScreen ? 16.0 : 10.0)
            }
        }
    }
}

/// Replicates `LaunchpadAppView` (`0x1000f6c34`–`0x1000fc600`) & `LaunchpadGroupView` (`0x1001599c4`–`0x10015f64c`):
/// - `layout` (`0x1000f6c5c`): `minSide = 96`, `d1 = trunc(minSide * 0.80) = 76`, `d2 = round(max(4.0, d1 * 0.26)) = 20`,
///   `mergeView` cornerRadius = `round((minSide - d1) * 0.5 + d2) = 30`.
/// - `mergeView` (`0x1000f92b0`): Glass merge indicator (`merge.opacity.in` / `merge.opacity.out`) when `isMergeTarget == true`.
/// - `uninstallButton` (`0x1000f9a18`): Size `d9 = min(24.0, max(12.0, floor(minSide * 0.24))) = 23`, top-left spring scale `0.72 <-> 1.0`.
/// - Jiggle animation (`0x10015bbc8`): Rotation `±1.72°` (`0.03 rad`, `0.115s`) + vertical bounce `±1.1px` (`0.13s`).
/// - In-place rename editor (`titleEditorView` at `0x1000f8848`) & full context menu (`0x1000f6f30` / `0x100142c5c`).
public struct LaunchpadAppCellView: View {
    public let group: LaunchpadGroup
    public let app: LaunchpadApp
    public var iconDimension: CGFloat = 96.0
    public var cellSize: CGSize = CGSize(width: 140.0, height: 136.0)
    public var isMergeTarget: Bool = false

    @ObservedObject var state = AppState.shared
    @ObservedObject var appManager = ApplicationManager.shared
    @ObservedObject var dragSession = LaunchpadDragSession.shared
    @LocalState private var isHovered: Bool = false
    @LocalState private var editedTitle: String = ""
    @FocusState private var isTitleFocused: Bool

    private var isSelected: Bool {
        appManager.selectedGroupIDs.contains(group.id)
    }

    private var isPressed: Bool {
        dragSession.pressedItemID == group.id
    }

    private var isSearchSelected: Bool {
        !appManager.currentSearchQuery.isEmpty && appManager.selectedSearchAppID == app.id
    }

    private var isRenamingInline: Bool {
        appManager.inlineRenamingGroupID == group.id
    }

    /// Observed at `0x1000f6c5c`: `folderSide = trunc(minSide * 0.81)`, `baseRadius = round(max(4.0, folderSide * 0.26))`,
    /// `mergeRingCornerRadius = round((minSide - folderSide) * 0.5 + baseRadius)`
    private var mergeCornerRadius: CGFloat {
        let folderSide = trunc(iconDimension * 0.81)
        let baseRadius = round(max(4.0, folderSide * 0.26))
        return round((iconDimension - folderSide) * 0.5 + baseRadius)
    }

    /// Observed at `0x1000f9a18`: `d9 = min(24.0, max(12.0, floor(minSide * 0.24)))`
    private var uninstallButtonSize: CGFloat {
        min(24.0, max(12.0, floor(iconDimension * 0.24)))
    }

    /// Observed at `0x10015b42c` (`LaunchpadGroupView.layout`): `titleWidth = max(0.0, bounds.width - 12.0)`
    private var titleLabelWidth: CGFloat {
        max(iconDimension + 6.0, cellSize.width - 12.0)
    }

    public var body: some View {
        VStack(spacing: 4) {
            ZStack(alignment: .topLeading) {
                // `mergeView` (`0x1000f92b0`: `merge.opacity.in` / `merge.opacity.out` when hovering center merge zone)
                RoundedRectangle(cornerRadius: mergeCornerRadius, style: .continuous)
                    .fill(Color.white.opacity(isMergeTarget ? 0.26 : 0.0))
                    .overlay(
                        RoundedRectangle(cornerRadius: mergeCornerRadius, style: .continuous)
                            .stroke(Color.white.opacity(isMergeTarget ? 0.42 : 0.0), lineWidth: 1.2)
                    )
                    .frame(width: iconDimension, height: iconDimension)
                    .scaleEffect(isMergeTarget ? 1.08 : 0.92)
                    .animation(.easeInOut(duration: 0.18), value: isMergeTarget)

                // Selection highlight layer (`highlightLayer`, `#0x150`)
                if isSelected {
                    RoundedRectangle(cornerRadius: mergeCornerRadius, style: .continuous)
                        .fill(Color.white.opacity(0.18))
                        .overlay(
                            RoundedRectangle(cornerRadius: mergeCornerRadius, style: .continuous)
                                .stroke(Color.accentColor.opacity(0.9), lineWidth: 2.2)
                        )
                        .frame(width: iconDimension, height: iconDimension)
                }

                Image(nsImage: AppIconRepository.shared.icon(for: app))
                    .resizable()
                    .interpolation(.high)
                    .frame(width: iconDimension, height: iconDimension)
                    .opacity(isPressed ? 0.80 : 1.0)
                    .scaleEffect(isSearchSelected ? 1.05 : (isMergeTarget ? 1.08 : (isHovered && !dragSession.isDragging ? 1.05 : 1.0)))
                    .shadow(
                        color: isSearchSelected ? Color.accentColor.opacity(0.45) : .black.opacity(0.35),
                        radius: isSearchSelected ? 10 : (isHovered ? 8 : 5),
                        x: 0,
                        y: 4
                    )

                // `uninstallButton` (`0x1000f9a18`–`0x1000fa66c`: `uninstallButton.bouncy.scale` spring `0.72 <-> 1.0`)
                if appManager.isUninstallJiggleMode {
                    Button {
                        UninstallWindowController.shared.present(for: app)
                    } label: {
                        ZStack {
                            Circle()
                                .fill(Color.white.opacity(0.92))
                                .frame(width: uninstallButtonSize, height: uninstallButtonSize)
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: uninstallButtonSize))
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(.white, .red)
                        }
                        .shadow(color: .black.opacity(0.32), radius: 3, x: 0, y: 1)
                    }
                    .buttonStyle(.plain)
                    .offset(x: 0, y: -0.2 * uninstallButtonSize)
                    .transition(.scale(scale: 0.72).combined(with: .opacity))
                }
            }
            // Observed at `0x10015bbc8`: `launchos.uninstall.jiggle.rotation` (`±0.03 rad` = `±1.72°`) + `launchos.uninstall.jiggle.bounce` (`±1.1px`)
            .modifier(UninstallJiggleModifier(isEnabled: appManager.isUninstallJiggleMode && !dragSession.isDragging, identity: group.id))

            if !state.hideNames || isRenamingInline {
                if isRenamingInline {
                    TextField("应用名称", text: $editedTitle)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13.0, weight: .medium))
                        .foregroundColor(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Color.black.opacity(0.65))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .stroke(Color.accentColor.opacity(0.85), lineWidth: 1)
                                )
                        )
                        .frame(width: titleLabelWidth, height: 20)
                        .focused($isTitleFocused)
                        .onSubmit {
                            commitInlineRename()
                        }
                        .onAppear {
                            editedTitle = app.displayName
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                                isTitleFocused = true
                            }
                        }
                } else {
                    Text(app.displayName)
                        .font(.system(size: 13.0, weight: isSearchSelected ? .semibold : .medium))
                        .foregroundColor(.white)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.horizontal, isSearchSelected ? 10 : 0)
                        .padding(.vertical, isSearchSelected ? 2 : 0)
                        .background(
                            Group {
                                if isSearchSelected {
                                    Capsule()
                                        .fill(Color.black.opacity(0.60))
                                        .overlay(
                                            Capsule()
                                                .stroke(Color.white.opacity(0.28), lineWidth: 0.8)
                                        )
                                }
                            }
                        )
                        .shadow(color: isSearchSelected ? .clear : .black.opacity(0.65), radius: 2, x: 0, y: 1)
                        .frame(width: titleLabelWidth, height: 20, alignment: .center)
                }
            }
        }
        .frame(width: titleLabelWidth)
        .contentShape(.interaction, LaunchpadIconHitShape(
            iconDimension: iconDimension,
            includesDeleteButton: appManager.isUninstallJiggleMode,
            isRenaming: isRenamingInline
        ))
        .onContinuousHover { phase in
            let hovering: Bool
            switch phase {
            case .active(let location):
                hovering = LaunchpadIconHitShape(iconDimension: iconDimension)
                    .path(in: CGRect(x: 0, y: 0, width: titleLabelWidth, height: iconDimension))
                    .contains(location)
            case .ended:
                hovering = false
            }
            withAnimation(.easeOut(duration: 0.15)) {
                isHovered = hovering
                if hovering && !appManager.currentSearchQuery.isEmpty {
                    appManager.selectedSearchAppID = app.id
                }
            }
        }
        .contextMenu {
            appContextMenuContent
        }
    }

    private func commitInlineRename() {
        let trimmed = editedTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            appManager.renameGroup(groupID: group.id, newName: trimmed)
        }
        appManager.inlineRenamingGroupID = nil
        isTitleFocused = false
    }

    @ViewBuilder
    private var appContextMenuContent: some View {
        // Multi-Select Context Menu (`LaunchpadContentView+MultiDrag.contextMenuForItem:` at `0x100142c5c`)
        if isSelected && appManager.selectedGroupIDs.count > 1 {
            let selectedIDs = Array(appManager.selectedGroupIDs)
            Text("已选中 \(selectedIDs.count) 项")

            Button("打开") {
                LaunchpadWindowController.shared.hide()
                let apps = appManager.allGroups.filter { appManager.selectedGroupIDs.contains($0.id) }.flatMap { $0.apps }
                for item in apps {
                    appManager.launchApp(item)
                }
            }

            Button("合并为新文件夹") {
                withAnimation(.easeInOut(duration: 0.28)) {
                    appManager.createFolder(withGroupIDs: appManager.selectedGroupIDs)
                }
            }

            Menu("移动到") {
                ForEach(0..<appManager.totalPages, id: \.self) { p in
                    Button("第 \(p + 1) 页") {
                        withAnimation(.easeInOut(duration: 0.28)) {
                            appManager.moveItemsToPage(groupIDs: selectedIDs, targetPage: p)
                        }
                    }
                    let foldersOnPage = appManager.groups(forPage: p).filter { $0.isFolder && !appManager.selectedGroupIDs.contains($0.id) }
                    ForEach(foldersOnPage) { folder in
                        Button("    ↳ \(folder.name)") {
                            withAnimation(.easeInOut(duration: 0.28)) {
                                appManager.moveAppsToFolder(groupIDs: selectedIDs, targetFolderID: folder.id)
                            }
                        }
                    }
                }
                Divider()
                Button("新建页面") {
                    withAnimation(.easeInOut(duration: 0.28)) {
                        appManager.moveItemsToPage(groupIDs: selectedIDs, targetPage: appManager.totalPages)
                    }
                }
            }

            Divider()

            Button("隐藏") {
                withAnimation(.easeInOut(duration: 0.24)) {
                    appManager.hideApps(inGroupIDs: appManager.selectedGroupIDs)
                }
            }
        } else {
            // Single App Context Menu (`LaunchpadAppView.menu(for:)` at `0x1000f6f30`)
            Button {
                LaunchpadWindowController.shared.hide()
                appManager.launchApp(app)
            } label: {
                Label("打开", systemImage: "arrow.up.forward.app")
            }

            Button {
                appManager.revealInFinder(app)
            } label: {
                Label("在访达中显示", systemImage: "folder")
            }

            Button {
                appManager.addAppToDock(app)
            } label: {
                Label("添加到程序坞", systemImage: "dock.rectangle")
            }

            Divider()

            // `Move to` submenu (`0x1000f74d8`–`0x1000f7bc8`: Pages + indented `"    ↳ "` folders + `New Page`)
            Menu("移动到") {
                if state.browsingStyle == .paged {
                    ForEach(0..<appManager.totalPages, id: \.self) { p in
                        Button("第 \(p + 1) 页") {
                            withAnimation(.easeInOut(duration: 0.28)) {
                                appManager.moveGroupToPage(group.id, targetPage: p)
                            }
                        }
                        let foldersOnPage = appManager.groups(forPage: p).filter { $0.isFolder }
                        ForEach(foldersOnPage) { targetFolder in
                            Button("    ↳ \(targetFolder.name)") {
                                withAnimation(.easeInOut(duration: 0.28)) {
                                    appManager.mergeGroups(draggedIDs: [group.id], intoTargetID: targetFolder.id)
                                }
                            }
                        }
                    }
                    Divider()
                    Button("新建页面") {
                        withAnimation(.easeInOut(duration: 0.28)) {
                            appManager.moveGroupToPage(group.id, targetPage: appManager.totalPages)
                        }
                    }
                } else {
                    let folders = appManager.allGroups.filter(\.isFolder)
                    ForEach(folders) { targetFolder in
                        Button(targetFolder.name) {
                            withAnimation(.easeInOut(duration: 0.28)) {
                                appManager.mergeGroups(draggedIDs: [group.id], intoTargetID: targetFolder.id)
                            }
                        }
                    }
                }
            }

            Button {
                withAnimation(.easeInOut(duration: 0.24)) {
                    appManager.hideApp(app)
                }
            } label: {
                Label("隐藏", systemImage: "eye.slash")
            }

            Button {
                editedTitle = app.displayName
                appManager.inlineRenamingGroupID = group.id
            } label: {
                Label("重命名", systemImage: "pencil")
            }

            Button {
                appManager.showFinderGetInfo(app)
            } label: {
                Label("显示简介", systemImage: "info.circle")
            }

            Divider()

            Button(role: .destructive) {
                UninstallWindowController.shared.present(for: app)
            } label: {
                Label("卸载...", systemImage: "trash")
            }
        }
    }
}

/// Replicates `LaunchpadFolderView` (`0x100153b98`–`0x1001599c0`) & `LaunchpadGroupView`:
/// - `layout` (`0x100154454`): `minSide = min(bounds.width, bounds.height)` (`iconDimension`), `d0 = trunc(minSide * 0.81)`, `d2 = round(max(4.0, d0 * 0.26))`.
/// - `FolderPreviewGridView.layout` (`0x100154630`, vector constant `(0.24, 0.024)` at `0x1002eedd0`):
///   `miniSize = boxSize * 0.24`, `miniSpacing = boxSize * 0.024`, `gridSide = miniSize * 3 + miniSpacing * 2`, centered at `(boxSize - gridSide) * 0.5`.
/// - `folderMergeScale` (`0x100153cac`–`0x100153f80`): Scales `glassView` to `1.24x` (`0x3ff3d70a3d70a3d7`) over `0.18s` when `isMergeTarget == true`.
/// - Live 3x3 Preview Grid (`0x100154630`–`0x100154ad4`): Displays up to 9 icons; when `incomingDropApp` is non-nil (`incomingDropAppID` at `0x100154860`),
///   previews the incoming app icon live in the 9th slot of the 3x3 grid!
/// - Context Menu (`0x100156808`): `Open`, `Rename` (in-place editor), `Move to` (`Page N` / `New Page`), `Ungroup` (`0x1001429c0`).
public struct LaunchpadFolderCellView: View {
    public let group: LaunchpadGroup
    public var iconDimension: CGFloat = 96.0
    public var cellSize: CGSize = CGSize(width: 140.0, height: 136.0)
    public var isMergeTarget: Bool = false
    public var incomingDropApp: LaunchpadApp? = nil

    @ObservedObject var state = AppState.shared
    @ObservedObject var appManager = ApplicationManager.shared
    @ObservedObject var dragSession = LaunchpadDragSession.shared
    @LocalState private var isHovered: Bool = false
    @LocalState private var editedTitle: String = ""
    @FocusState private var isTitleFocused: Bool

    /// Observed at `0x100154454`: `d0 = trunc(minSide * 0.81)`
    private var folderBoxDimension: CGFloat { trunc(iconDimension * 0.81) }

    /// Observed at `0x10015b42c`: `titleWidth = max(iconDimension + 6.0, cellSize.width - 12.0)`
    private var titleLabelWidth: CGFloat {
        max(iconDimension + 6.0, cellSize.width - 12.0)
    }

    private var isSelected: Bool {
        appManager.selectedGroupIDs.contains(group.id)
    }

    private var isPressed: Bool {
        dragSession.pressedItemID == group.id
    }

    private var isRenamingInline: Bool {
        appManager.inlineRenamingGroupID == group.id
    }

    /// Combines the folder's existing apps with `incomingDropApp` in the 3x3 preview (up to 9 slots, `0x100154860`)
    private var previewApps: [LaunchpadApp] {
        var list = Array(group.apps.prefix(9))
        if let incoming = incomingDropApp, !list.contains(where: { $0.id == incoming.id }) {
            if list.count >= 9 {
                list[8] = incoming
            } else {
                list.append(incoming)
            }
        }
        return list
    }

    public var body: some View {
        let boxSize = folderBoxDimension
        let boxCornerRadius = round(max(4.0, boxSize * 0.26))
        VStack(spacing: 4) {
            ZStack {
                if isSelected {
                    RoundedRectangle(cornerRadius: boxCornerRadius + 4, style: .continuous)
                        .fill(Color.white.opacity(0.18))
                        .overlay(
                            RoundedRectangle(cornerRadius: boxCornerRadius + 4, style: .continuous)
                                .stroke(Color.accentColor.opacity(0.9), lineWidth: 2.2)
                        )
                        .frame(width: boxSize + 8, height: boxSize + 8)
                }

                // `glassView` (`#0x168`): scales to `1.24x` over `0.18s` (`folderMergeScale` at `0x100153cac`) when `isMergeTarget == true`
                RoundedRectangle(cornerRadius: boxCornerRadius, style: .continuous)
                    .fill(Color.white.opacity(isMergeTarget ? 0.34 : 0.20))
                    .overlay(
                        RoundedRectangle(cornerRadius: boxCornerRadius, style: .continuous)
                            .stroke(Color.white.opacity(isMergeTarget ? 0.52 : 0.32), lineWidth: 1)
                    )
                    .frame(width: boxSize, height: boxSize)
                    .scaleEffect(isMergeTarget ? 1.24 : 1.0)
                    .animation(.easeInOut(duration: 0.18), value: isMergeTarget)
                    .shadow(color: .black.opacity(0.28), radius: isHovered ? 10 : 5, x: 0, y: 4)

                // `contentView` (`FolderPreviewGridView`, `#0x170`): 3x3 icon preview grid (`0x100154630`, `(0.24, 0.024)` at `0x1002eedd0`)
                let currentPreviewApps = previewApps
                let miniSize = boxSize * 0.24
                let miniSpacing = boxSize * 0.024
                LazyVGrid(
                    columns: Array(repeating: GridItem(.fixed(miniSize), spacing: miniSpacing), count: 3),
                    alignment: .leading,
                    spacing: miniSpacing
                ) {
                    ForEach(currentPreviewApps) { app in
                        Image(nsImage: AppIconRepository.shared.icon(for: app, pointSize: 48))
                            .resizable()
                            .interpolation(.high)
                            .frame(width: miniSize, height: miniSize)
                            .transition(.scale.combined(with: .opacity))
                    }
                }
                .frame(
                    width: miniSize * 3 + miniSpacing * 2,
                    height: miniSize * 3 + miniSpacing * 2,
                    alignment: .topLeading
                )
                .animation(.easeInOut(duration: 0.18), value: currentPreviewApps.map { $0.id })
            }
            .frame(width: iconDimension, height: iconDimension)
            .opacity(isPressed ? 0.80 : 1.0)
            .scaleEffect(isHovered && !dragSession.isDragging && !isMergeTarget ? 1.05 : 1.0)
            .modifier(UninstallJiggleModifier(isEnabled: appManager.isUninstallJiggleMode && !dragSession.isDragging, identity: group.id))

            if !state.hideNames {
                if isRenamingInline {
                    TextField("未命名文件夹", text: $editedTitle)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13.0, weight: .medium))
                        .foregroundColor(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Color.black.opacity(0.65))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .stroke(Color.accentColor.opacity(0.85), lineWidth: 1)
                                )
                        )
                        .frame(width: titleLabelWidth, height: 22)
                        .focused($isTitleFocused)
                        .onSubmit {
                            commitInlineRename()
                        }
                        .onAppear {
                            editedTitle = group.name
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                                isTitleFocused = true
                            }
                        }
                } else {
                    Text(group.name)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundColor(.white)
                        .shadow(color: .black.opacity(0.65), radius: 2, x: 0, y: 1)
                        .lineLimit(1)
                        .frame(width: titleLabelWidth, height: 18, alignment: .center)
                }
            }
        }
        .frame(width: titleLabelWidth)
        .contentShape(.interaction, LaunchpadIconHitShape(
            iconDimension: iconDimension,
            includesDeleteButton: false,
            isRenaming: isRenamingInline
        ))
        .onContinuousHover { phase in
            let hovering: Bool
            switch phase {
            case .active(let location):
                hovering = LaunchpadIconHitShape(iconDimension: iconDimension)
                    .path(in: CGRect(x: 0, y: 0, width: titleLabelWidth, height: iconDimension))
                    .contains(location)
            case .ended:
                hovering = false
            }
            withAnimation(.easeOut(duration: 0.15)) {
                isHovered = hovering
            }
        }
        .contextMenu {
            // `LaunchpadFolderView.menu(for:)` (`0x100156808`)
            Button {
                dragSession.lastOpenedFolderSourceRect = dragSession.folderIconFrames[group.id] ?? dragSession.cellFrames[group.id]
                withAnimation(.easeInOut(duration: 0.28)) {
                    appManager.openedFolderID = group.id
                }
            } label: {
                Label("打开", systemImage: "folder")
            }

            Button {
                editedTitle = group.name
                appManager.inlineRenamingGroupID = group.id
            } label: {
                Label("重命名", systemImage: "pencil")
            }

            if state.browsingStyle == .paged {
                Menu("移动到") {
                    ForEach(0..<appManager.totalPages, id: \.self) { p in
                        Button("第 \(p + 1) 页") {
                            withAnimation(.easeInOut(duration: 0.28)) {
                                appManager.moveGroupToPage(group.id, targetPage: p)
                            }
                        }
                    }
                    Divider()
                    Button("新建页面") {
                        withAnimation(.easeInOut(duration: 0.28)) {
                            appManager.moveGroupToPage(group.id, targetPage: appManager.totalPages)
                        }
                    }
                }
            }

            Divider()

            Button(role: .destructive) {
                withAnimation(.easeInOut(duration: 0.28)) {
                    appManager.ungroupFolder(groupID: group.id)
                }
            } label: {
                Label("解散文件夹", systemImage: "folder.badge.minus")
            }
        }
    }

    private func commitInlineRename() {
        let trimmed = editedTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            appManager.renameGroup(groupID: group.id, newName: trimmed)
        }
        appManager.inlineRenamingGroupID = nil
        isTitleFocused = false
    }
}

/// Replicates `LaunchOS.OpenedFolderGlassView` (`0x10011e584`–`0x10011e920` & `0x10011cc70`):
/// Wraps `NSGlassEffectView` on macOS 26+ with `_variant` (1/3/2), `_adaptiveAppearance = 1`, `FolderTint`, and `cornerRadius`.
public struct OpenedFolderGlassRepresentable: NSViewRepresentable {
    public let cornerRadius: CGFloat
    public let material: GlassMaterialLevel

    public func makeNSView(context: Context) -> NSView {
        if let glassClass = NSClassFromString("NSGlassEffectView") as? NSView.Type {
            let glassView = glassClass.init(frame: .zero)
            glassView.wantsLayer = true
            configureGlassView(glassView)
            return glassView
        } else {
            let effectView = NSVisualEffectView(frame: .zero)
            effectView.wantsLayer = true
            effectView.blendingMode = .withinWindow
            effectView.state = .active
            effectView.material = material.nsMaterial
            effectView.layer?.cornerRadius = cornerRadius
            effectView.layer?.masksToBounds = true
            return effectView
        }
    }

    public func updateNSView(_ nsView: NSView, context: Context) {
        if NSStringFromClass(type(of: nsView)).contains("GlassEffectView") {
            configureGlassView(nsView)
        } else if let effectView = nsView as? NSVisualEffectView {
            effectView.material = material.nsMaterial
            effectView.layer?.cornerRadius = cornerRadius
        }
    }

    private func configureGlassView(_ view: NSView) {
        view.wantsLayer = true
        // `0x10011cc70`: GlassMaterial 0 (.regular) -> 1, 1 (.clear/ultraThin/thin) -> 3, 2 (.thick/ultraThick) -> 2
        let variant: Int
        switch material {
        case .regular: variant = 1
        case .ultraThin, .thin: variant = 3
        case .thick, .ultraThick: variant = 2
        }
        view.setValue(NSNumber(value: variant), forKey: "_variant")
        view.setValue(NSNumber(value: 1), forKey: "_adaptiveAppearance")

        // `0x10011e638`: FolderTint from Assets.car (P3 0.0667, 0.0667, 0.0667, 0.05 in Aqua; 0,0,0,0 in DarkAqua)
        let isDark = view.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let folderTint = isDark
            ? NSColor.clear
            : NSColor(displayP3Red: 0.0667, green: 0.0667, blue: 0.0667, alpha: 0.05)
        view.setValue(folderTint, forKey: "tintColor")
        view.setValue(NSNumber(value: Double(cornerRadius)), forKey: "cornerRadius")
        view.layer?.cornerRadius = cornerRadius
        view.layer?.masksToBounds = true
    }
}

/// Replicates `LaunchpadContentView+Folder.swift` (`0x10011c578`–`0x100128488`):
/// - `openedFolderBackdropView` (`#0x9c8`): full-screen clickable backdrop (`black.opacity(0.20)` in full-screen, `.clear` in window mode)
/// - `openedFolderTitleLabel` (`#0x9e8`): placed **28.0 pt ABOVE** the folder glass card (`15.0 pt` in window mode), centered horizontally, `.largeTitle` (`26pt .regular`), click-to-edit in-place via `openedFolderTitleEditorView` (`#0x9f8`)
/// - `openedFolderBackButton` (`#0x9f0`): `32×32` button with `"chevron.left"` (`17pt .regular`) at `cardMinX + 16`, visible in window mode
/// - `openedFolderClipView` / `openedFolderBlurView` (`#0x9d0` / `#0x9d8`):
///   - Full-screen mode (`0x100120de8`, `0x10011f56c`, `0x10011f6d4`): `NSGlassEffectView` card sized to `cols * cellWidth` wide and `visibleRows * cellHeight + 2 * vPad` tall (`visibleRows = max(1, min(totalRows, maxRows))`), cornerRadius `max(16.0, min(cellWidth, cellHeight) * 0.24)`
///   - Window mode (`0x100120b58` & `0x10011f4a4`): `cardWidth = max(200.0, safeFrame.width - 8.0)`, `cardHeight = max(200.0, safeFrame.height - 56.0 - 4.0)`, cornerRadius `30.0`
/// - `0.28s` `.easeInEaseOut` hero morph (`0x10011e950`–`0x100126a14`) from/to the clicked folder cell's exact frame (`sourceFolderRect`)
public struct OpenedFolderOverlayView: View {
    public let group: LaunchpadGroup
    public let metrics: LaunchpadScreenLayoutMetrics
    public var sourceFolderRect: CGRect? = nil

    @ObservedObject var state = AppState.shared
    @ObservedObject var appManager = ApplicationManager.shared
    @ObservedObject var dragSession = LaunchpadDragSession.shared
    // Keep local values across parent redraws (including window show/hide).
    // LocalState owns an ObservedObject and recreates it on every view init.
    @InteractionState private var folderName: String = ""
    @InteractionState private var isEditingTitle: Bool = false
    @InteractionState private var morphProgress: CGFloat = 0.0
    @FocusState private var isTitleFieldFocused: Bool

    public var body: some View {
        let isWindowMode = (metrics.displayMode == .window)
        let containerSize = metrics.surfaceSize
        let safeFrame = metrics.safeFrame
        let cols = metrics.columns
        let maxRows = metrics.rows
        let cellWidth = metrics.columnSize.width
        let cellHeight = metrics.columnSize.height
        let itemSide = metrics.itemSide

        // `0x10012013c` & `0x1001202a4`: totalRows and visibleRows
        let totalRows = max(1, Int(ceil(Double(group.apps.count) / Double(cols))))
        let visibleRows = isWindowMode ? maxRows : max(1, min(totalRows, maxRows))

        // `0x100121860`: vPad = min(6.0, round(cellHeight * 0.12))
        let vPad = min(6.0, round(cellHeight * 0.12))

        // `0x100120b58`–`0x100121998`: Folder card dimensions
        let cardWidth: CGFloat = isWindowMode
            ? max(200.0, safeFrame.width - 8.0)
            : (cellWidth * CGFloat(cols))
        let cardHeight: CGFloat = isWindowMode
            ? max(200.0, safeFrame.height - 56.0 - 4.0)
            : (cellHeight * CGFloat(visibleRows) + vPad * 2.0)
        let scrollHeight: CGFloat = isWindowMode
            ? max(100.0, cardHeight - vPad * 2.0)
            : (cellHeight * CGFloat(visibleRows))

        // `0x10011f4a4` & `0x10011f6d4`: cornerRadius = isWindowMode ? 30.0 : max(16.0, min(cellWidth, cellHeight) * 0.24)
        let cardCornerRadius: CGFloat = isWindowMode
            ? 30.0
            : max(16.0, min(cellWidth, cellHeight) * 0.24)

        // `0x100128444`: Title sits 28.0 pt above card in full-screen (15.0 pt in window mode)
        let titleBottomGap: CGFloat = isWindowMode ? 15.0 : 28.0
        let titleFontSize: CGFloat = isWindowMode ? 17.0 : 26.0
        let titleHeight: CGFloat = isWindowMode ? 24.0 : 34.0
        let displayTitle = group.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "未命名文件夹"
            : group.name

        // Hero morph interpolation (`0x10011e950`–`0x100126a14`: `0.28s` `.easeInEaseOut` from folder icon rect)
        let defaultBoxSide = trunc(itemSide * 0.81)
        let srcRect = sourceFolderRect ?? CGRect(
            x: containerSize.width * 0.5 - defaultBoxSide * 0.5,
            y: containerSize.height * 0.5 - defaultBoxSide * 0.5,
            width: defaultBoxSide,
            height: defaultBoxSide
        )
        let startOffsetX = srcRect.midX - containerSize.width * 0.5
        let startOffsetY = srcRect.midY - containerSize.height * 0.5
        let startScale = max(0.12, min(0.35, srcRect.width / max(1.0, cardWidth)))
        let currentScale = startScale + (1.0 - startScale) * morphProgress
        let currentOffsetX = startOffsetX * (1.0 - morphProgress)
        let currentOffsetY = startOffsetY * (1.0 - morphProgress) + (isWindowMode ? 0 : -4.0) * morphProgress

        ZStack {
            // 1. `openedFolderBackdropView` (`#0x9c8`, `0x100122360`–`0x100122470`)
            (isWindowMode ? Color.clear : Color.black.opacity(0.20 * Double(morphProgress)))
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture {
                    if isEditingTitle {
                        commitRename()
                    } else if appManager.inlineRenamingFolderAppID != nil {
                        appManager.inlineRenamingFolderAppID = nil
                    } else {
                        closeFolder()
                    }
                }

            // 2. Centered `[Title Above + Gap + Folder Glass Card]` Assembly
            VStack(spacing: titleBottomGap) {
                // Header Row: Back Button (in Windowed Mode) + Centered Title / In-Place Editor (`#0x9e8`, `#0x9f0`, `#0x9f8`)
                ZStack {
                    if isWindowMode {
                        HStack {
                            Button {
                                commitRename()
                                closeFolder()
                            } label: {
                                Image(systemName: "chevron.left")
                                    .font(.system(size: 17, weight: .regular))
                                    .foregroundColor(.white)
                                    .frame(width: 32, height: 32)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .padding(.leading, 16)
                            Spacer()
                        }
                    }

                    if isEditingTitle {
                        TextField("未命名文件夹", text: $folderName)
                            .textFieldStyle(.plain)
                            .font(.system(size: titleFontSize, weight: isWindowMode ? .medium : .regular))
                            .foregroundColor(.white)
                            .multilineTextAlignment(.center)
                            .frame(width: max(120, cardWidth - 12.0), height: titleHeight + 8.0)
                            .focused($isTitleFieldFocused)
                            .onSubmit {
                                commitRename()
                            }
                    } else {
                        Text(displayTitle)
                            .font(.system(size: titleFontSize, weight: isWindowMode ? .medium : .regular))
                            .foregroundColor(.white)
                            .shadow(
                                color: isWindowMode ? .clear : .black.opacity(0.26),
                                radius: 2.0,
                                x: 0,
                                y: 1
                            )
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .padding(.horizontal, 8)
                            .frame(height: titleHeight)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                folderName = group.name
                                isEditingTitle = true
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                                    isTitleFieldFocused = true
                                }
                            }
                    }
                }
                .frame(width: cardWidth, height: titleHeight)
                .opacity(Double(morphProgress))

                // 3. `openedFolderClipView` + `openedFolderBlurView` (`NSGlassEffectView`) + `openedFolderScrollView`
                ZStack {
                    OpenedFolderGlassRepresentable(
                        cornerRadius: cardCornerRadius,
                        material: state.glassMaterial
                    )
                    .frame(width: cardWidth, height: cardHeight)
                    .clipShape(RoundedRectangle(cornerRadius: cardCornerRadius, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: cardCornerRadius, style: .continuous)
                            .stroke(Color.white.opacity(0.18), lineWidth: 0.8)
                    )
                    .shadow(color: .black.opacity(0.32), radius: 26, x: 0, y: 12)
                    .contentShape(RoundedRectangle(cornerRadius: cardCornerRadius, style: .continuous))
                    .onTapGesture {
                        // `0x1001205c4`: Clicking inside the folder card while editing title commits rename without closing folder;
                        // clicking empty space inside the card otherwise does not dismiss the folder (`0x100120634`).
                        if isEditingTitle {
                            commitRename()
                        } else if appManager.inlineRenamingFolderAppID != nil {
                            appManager.inlineRenamingFolderAppID = nil
                        }
                    }

                    // `openedFolderScrollView` (`#0xa00`) & `openedFolderContentView` (`#0xa08`)
                    ScrollView(.vertical, showsIndicators: totalRows > visibleRows) {
                        let contentGridHeight = CGFloat(totalRows) * cellHeight
                        let verticalCenterOffset = max(0.0, (scrollHeight - contentGridHeight) * 0.5)
                        let gridContentWidth = cellWidth * CGFloat(cols)
                        let horizontalGridOffset = max(0.0, (cardWidth - gridContentWidth) * 0.5)

                        ZStack(alignment: .topLeading) {
                            Color.white.opacity(0.001)
                                .frame(width: cardWidth, height: max(scrollHeight, contentGridHeight))
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    if isEditingTitle {
                                        commitRename()
                                    } else if appManager.inlineRenamingFolderAppID != nil {
                                        appManager.inlineRenamingFolderAppID = nil
                                    } else {
                                        closeFolder()
                                    }
                                }

                            ForEach(Array(group.apps.enumerated()), id: \.element.id) { idx, app in
                                let r = idx / cols
                                let c = idx % cols
                                let centerX = horizontalGridOffset + (CGFloat(c) + 0.5) * cellWidth
                                let centerY = verticalCenterOffset + (CGFloat(r) + 0.5) * cellHeight

                                ZStack(alignment: .center) {
                                    Color.white.opacity(0.001)
                                        .frame(width: cellWidth, height: cellHeight)
                                        .contentShape(Rectangle())
                                        .onTapGesture {
                                            if isEditingTitle {
                                                commitRename()
                                            } else if appManager.inlineRenamingFolderAppID != nil {
                                                appManager.inlineRenamingFolderAppID = nil
                                            } else {
                                                closeFolder()
                                            }
                                        }

                                    LaunchpadFolderInnerAppCellView(
                                        folderGroup: group,
                                        app: app,
                                        iconDimension: itemSide,
                                        cellSize: metrics.columnSize
                                    )
                                }
                                .frame(width: cellWidth, height: cellHeight)
                                .position(x: centerX, y: centerY)
                                .animation(.easeInOut(duration: 0.36), value: idx)
                            }
                        }
                        .frame(width: cardWidth, height: max(scrollHeight, contentGridHeight), alignment: .topLeading)
                    }
                    .frame(width: cardWidth, height: scrollHeight)
                }
                .frame(width: cardWidth, height: cardHeight)
                .background(
                    GeometryReader { cardGeo in
                        Color.clear
                            .onAppear {
                                dragSession.openedFolderCardFrame = cardGeo.frame(in: .named("LaunchpadRootSpace"))
                            }
                            .onChange(of: cardGeo.frame(in: .named("LaunchpadRootSpace"))) { _, newRect in
                                dragSession.openedFolderCardFrame = newRect
                            }
                    }
                )
            }
            .scaleEffect(currentScale)
            .opacity(Double(max(0.15, morphProgress)))
            .offset(x: currentOffsetX, y: currentOffsetY)
        }
        .frame(width: containerSize.width, height: containerSize.height)
        .onAppear {
            folderName = group.name
            withAnimation(.easeInOut(duration: 0.28)) {
                morphProgress = 1.0
            }
        }
    }

    private func closeFolder() {
        commitRename()
        withAnimation(.easeInOut(duration: 0.28)) {
            morphProgress = 0.0
            appManager.openedFolderID = nil
        }
    }

    private func commitRename() {
        let trimmed = folderName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty && trimmed != group.name {
            appManager.renameGroup(groupID: group.id, newName: trimmed)
        } else {
            folderName = group.name
        }
        isEditingTitle = false
        isTitleFieldFocused = false
    }
}

/// App cell inside an opened folder (`openedFolderAppViews`, `0x100121cb8`–`0x100121d54`),
/// supporting live drag-reordering inside the folder (`0.36s`), dragging outside the folder card to detach onto the main grid (`0x10011abdc`),
/// `0.55s` long-press uninstall jiggle mode (`±1.72°` rotation + `±1.1px` bounce), in-place renaming, and full context menu.
private struct FolderCellImage: View {
    let app: LaunchpadApp
    @InteractionState private var loaded: NSImage?

    var body: some View {
        let repository = AppIconRepository.shared
        Group {
            if let image = loaded ?? repository.cachedIcon(for: app, pointSize: 128)
                ?? repository.cachedIcon(for: app, pointSize: 48) {
                Image(nsImage: image).resizable().interpolation(.high)
            } else {
                Color.clear
            }
        }
        .task {
            let image = await repository.folderIcon(for: app)
            if !Task.isCancelled { loaded = image }
        }
    }
}

public struct LaunchpadFolderInnerAppCellView: View {
    public let folderGroup: LaunchpadGroup
    public let app: LaunchpadApp
    public var iconDimension: CGFloat = 96.0
    public var cellSize: CGSize = CGSize(width: 140.0, height: 136.0)

    @ObservedObject var state = AppState.shared
    @ObservedObject var appManager = ApplicationManager.shared
    @ObservedObject var dragSession = LaunchpadDragSession.shared
    @LocalState private var isHovered: Bool = false
    @LocalState private var editedTitle: String = ""
    @FocusState private var isTitleFocused: Bool

    private var isPressed: Bool {
        dragSession.pressedItemID == app.id
    }

    private var isRenamingInline: Bool {
        appManager.inlineRenamingFolderAppID == app.id
    }

    /// Observed at `0x1000f9a18`: `uninstallButtonSize = min(24.0, max(12.0, floor(iconDimension * 0.24)))`
    private var uninstallButtonSize: CGFloat {
        min(24.0, max(12.0, floor(iconDimension * 0.24)))
    }

    /// Observed at `0x10015b42c`: `titleWidth = max(iconDimension + 6.0, cellSize.width - 12.0)`
    private var titleLabelWidth: CGFloat {
        max(iconDimension + 6.0, cellSize.width - 12.0)
    }

    public var body: some View {
        VStack(spacing: 4) {
            ZStack(alignment: .topLeading) {
                FolderCellImage(app: app)
                    .id(app.url)
                    .frame(width: iconDimension, height: iconDimension)
                    .opacity(isPressed ? 0.80 : 1.0)
                    .scaleEffect(isHovered && !dragSession.isDragging ? 1.05 : 1.0)
                    .shadow(color: .black.opacity(0.35), radius: isHovered ? 10 : 5, x: 0, y: 4)

                if appManager.isUninstallJiggleMode {
                    Button {
                        UninstallWindowController.shared.present(for: app)
                    } label: {
                        ZStack {
                            Circle()
                                .fill(Color.white.opacity(0.92))
                                .frame(width: uninstallButtonSize, height: uninstallButtonSize)
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: uninstallButtonSize))
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(.white, .red)
                        }
                        .shadow(color: .black.opacity(0.32), radius: 3, x: 0, y: 1)
                    }
                    .buttonStyle(.plain)
                    .offset(x: 0, y: -0.2 * uninstallButtonSize)
                    .transition(.scale(scale: 0.72).combined(with: .opacity))
                }
            }
            .modifier(UninstallJiggleModifier(isEnabled: appManager.isUninstallJiggleMode && !dragSession.isDragging, identity: app.id))

            if !state.hideNames {
                if isRenamingInline {
                    TextField("应用名称", text: $editedTitle)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13.0, weight: .medium))
                        .foregroundColor(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Color.black.opacity(0.65))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .stroke(Color.accentColor.opacity(0.85), lineWidth: 1)
                                )
                        )
                        .frame(width: titleLabelWidth, height: 22)
                        .focused($isTitleFocused)
                        .onSubmit {
                            commitInlineRename()
                        }
                        .onAppear {
                            editedTitle = app.displayName
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                                isTitleFocused = true
                            }
                        }
                } else {
                    Text(app.displayName)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundColor(.white)
                        .shadow(color: .black.opacity(0.65), radius: 2, x: 0, y: 1)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(width: titleLabelWidth, height: 18, alignment: .center)
                }
            }
        }
        .frame(width: titleLabelWidth)
        .opacity(dragSession.isFolderAppHiddenAsPlaceholder(app.id) ? 0.0 : 1.0)
        .contentShape(.interaction, LaunchpadIconHitShape(
            iconDimension: iconDimension,
            includesDeleteButton: appManager.isUninstallJiggleMode,
            isRenaming: isRenamingInline
        ))
        .background(
            GeometryReader { cellGeo in
                Color.clear
                    .onAppear {
                        dragSession.openedFolderAppFrames[app.id] = cellGeo.frame(in: .named("LaunchpadRootSpace"))
                    }
                    .onChange(of: cellGeo.frame(in: .named("LaunchpadRootSpace"))) { _, newRect in
                        dragSession.openedFolderAppFrames[app.id] = newRect
                    }
            }
        )
        .onContinuousHover { phase in
            let hovering: Bool
            switch phase {
            case .active(let location):
                hovering = LaunchpadIconHitShape(iconDimension: iconDimension)
                    .path(in: CGRect(x: 0, y: 0, width: titleLabelWidth, height: iconDimension))
                    .contains(location)
            case .ended:
                hovering = false
            }
            withAnimation(.easeOut(duration: 0.15)) {
                isHovered = hovering
            }
        }
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .named("LaunchpadRootSpace"))
                .onChanged { value in
                    let dist = hypot(value.location.x - value.startLocation.x, value.location.y - value.startLocation.y)
                    if dist <= 4.0 && !dragSession.isDragging {
                        dragSession.beginPress(
                            itemID: app.id,
                            folder: folderGroup,
                            folderApp: app,
                            startLocation: value.startLocation
                        )
                    } else {
                        dragSession.updateFolderAppDrag(folder: folderGroup, app: app, locationInRoot: value.location)
                    }
                }
                .onEnded { value in
                    let dist = hypot(value.location.x - value.startLocation.x, value.location.y - value.startLocation.y)
                    if dragSession.isDragging {
                        dragSession.endFolderAppDrag()
                    } else {
                        dragSession.cancelPress()
                        if dist <= 4.0 && dragSession.consumePressClick() {
                            if appManager.inlineRenamingFolderAppID != nil && appManager.inlineRenamingFolderAppID != app.id {
                                appManager.inlineRenamingFolderAppID = nil
                            }
                            if !appManager.isUninstallJiggleMode {
                                LaunchpadWindowController.shared.hide()
                                appManager.launchApp(app)
                            }
                        }
                    }
                }
        )
        .contextMenu {
            Button {
                LaunchpadWindowController.shared.hide()
                appManager.launchApp(app)
            } label: {
                Label("打开", systemImage: "arrow.up.forward.app")
            }

            Button {
                appManager.revealInFinder(app)
            } label: {
                Label("在访达中显示", systemImage: "folder")
            }

            Button {
                appManager.addAppToDock(app)
            } label: {
                Label("添加到程序坞", systemImage: "dock.rectangle")
            }

            Divider()

            Menu("移动到") {
                ForEach(0..<appManager.totalPages, id: \.self) { p in
                    Button("第 \(p + 1) 页") {
                        withAnimation(.easeInOut(duration: 0.28)) {
                            appManager.moveFolderAppToPage(appID: app.id, folderID: folderGroup.id, targetPage: p)
                        }
                    }
                    let foldersOnPage = appManager.groups(forPage: p).filter { $0.isFolder && $0.id != folderGroup.id }
                    ForEach(foldersOnPage) { targetFolder in
                        Button("    ↳ \(targetFolder.name)") {
                            withAnimation(.easeInOut(duration: 0.28)) {
                                appManager.moveFolderAppToAnotherFolder(
                                    appID: app.id,
                                    sourceFolderID: folderGroup.id,
                                    targetFolderID: targetFolder.id
                                )
                            }
                        }
                    }
                }
                Divider()
                Button("新建页面") {
                    withAnimation(.easeInOut(duration: 0.28)) {
                        appManager.moveFolderAppToPage(appID: app.id, folderID: folderGroup.id, targetPage: appManager.totalPages)
                    }
                }
            }

            Button {
                withAnimation(.easeInOut(duration: 0.28)) {
                    appManager.removeAppFromFolder(appID: app.id, folderID: folderGroup.id)
                }
            } label: {
                Label("移出文件夹", systemImage: "folder.badge.minus")
            }

            Button {
                withAnimation(.easeInOut(duration: 0.24)) {
                    appManager.hideApp(app)
                }
            } label: {
                Label("隐藏", systemImage: "eye.slash")
            }

            Button {
                editedTitle = app.displayName
                appManager.inlineRenamingFolderAppID = app.id
            } label: {
                Label("重命名", systemImage: "pencil")
            }

            Button {
                appManager.showFinderGetInfo(app)
            } label: {
                Label("显示简介", systemImage: "info.circle")
            }

            Divider()

            Button(role: .destructive) {
                UninstallWindowController.shared.present(for: app)
            } label: {
                Label("卸载...", systemImage: "trash")
            }
        }
    }

    private func commitInlineRename() {
        let trimmed = editedTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            appManager.renameAppInFolder(folderID: folderGroup.id, appID: app.id, newName: trimmed)
        }
        appManager.inlineRenamingFolderAppID = nil
        isTitleFocused = false
    }
}
