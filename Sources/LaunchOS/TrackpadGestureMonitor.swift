import Cocoa
import CoreGraphics
import os.log

private let gestureLogger = Logger(subsystem: "app.remixdesign.LaunchOS", category: "Gesture")

public enum TrackpadGestureState: Int {
    case idle = 0
    case began = 1
    case tracking = 2
    case completed = 3
    case cancelled = 4
}

/// Replicates trackpad multi-touch gesture monitor (`TrackpadGesture`, `GestureConfig`, `TouchSnapshot`)
/// Uses private MultitouchSupport framework direct hardware hooks + CGEventTap session listener (mask 1 << 29).
public final class TrackpadGestureMonitor {
    public static let shared = TrackpadGestureMonitor()

    public static func restoreDesktopIfNeeded() {
        let notificationName: CFString
        if #available(macOS 14.0, *) {
            notificationName = "com.apple.showdesktop.set" as CFString
        } else {
            notificationName = "com.apple.showdesktop.awake" as CFString
        }
        NativeOptionalSymbols.dockNotification?(notificationName, nil)
    }

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var mtDevice: UnsafeMutableRawPointer?
    private var mtCallback: MTContactCallback?
    private var mtCreateDefaultFunc: (@convention(c) () -> UnsafeMutableRawPointer?)?
    private var mtRegisterFunc: (@convention(c) (UnsafeMutableRawPointer, MTContactCallback) -> Void)?
    private var mtUnregisterFunc: (@convention(c) (UnsafeMutableRawPointer, MTContactCallback) -> Void)?
    private var mtStopFunc: (@convention(c) (UnsafeMutableRawPointer) -> Void)?
    private var mtReleaseFunc: (@convention(c) (UnsafeMutableRawPointer) -> Void)?

    private var recognizer = GestureMotionRecognizer()
    private var activePreference: TrackpadGestureType?
    private var isRunning = false
    private var isSuspendedForSystem = false
    private var wakeWorkItem: DispatchWorkItem?
    private static let hardwareFrames = GestureFrameSession()
    private static let hardwareClockLock = NSLock()
    private static var lastHardwareFrameUptime: TimeInterval = 0
    private static var hardwareStartedUptime: TimeInterval = 0
    private var multitouchHandle: UnsafeMutableRawPointer?
    private var mtStartFunc: (@convention(c) (UnsafeMutableRawPointer, Int32) -> Void)?
    // One framework handle is reused across preference changes.
    // Keeping the private framework loaded avoids invalidating function pointers.
    private var prefObserver: NSObjectProtocol?
    private var activationObserver: NSObjectProtocol?
    private var workspaceObservers: [NSObjectProtocol] = []

    private init() {
        prefObserver = NotificationCenter.default.addObserver(
            forName: .preferencesChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.start()
        }

        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.ensureEventTapHealthy()
        }

        let wsCenter = NSWorkspace.shared.notificationCenter
        for name in [
            NSWorkspace.willSleepNotification,
            NSWorkspace.screensDidSleepNotification,
            NSWorkspace.sessionDidResignActiveNotification
        ] {
            let obs = wsCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.suspendForSystemSleep()
            }
            workspaceObservers.append(obs)
        }

        for name in [
            NSWorkspace.didWakeNotification,
            NSWorkspace.screensDidWakeNotification,
            NSWorkspace.sessionDidBecomeActiveNotification
        ] {
            let obs = wsCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.scheduleWakeRecovery()
            }
            workspaceObservers.append(obs)
        }
    }

    deinit {
        if let observer = prefObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = activationObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        let wsCenter = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers {
            wsCenter.removeObserver(observer)
        }
        workspaceObservers.removeAll()
        wakeWorkItem?.cancel()
        stop()
    }

    public func start() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.start() }
            return
        }
        let pref = AppState.shared.trackpadGesture
        // Unrelated preference notifications must not tear down the hardware listener.
        guard activePreference != pref || (pref != .off && !isRunning) else { return }
        stop()
        activePreference = pref
        guard pref != .off else { return }
        isSuspendedForSystem = false
        isRunning = true
        gestureLogger.info("Trackpad listeners starting. mode: \(pref.rawValue, privacy: .public)")
        startMultitouchSupport()
        startEventTap()
    }

    public func stop() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.stop() }
            return
        }
        wakeWorkItem?.cancel()
        wakeWorkItem = nil
        isSuspendedForSystem = false
        isRunning = false
        Self.hardwareFrames.end()
        stopEventTap()
        stopMultitouchSupport()
        resetTouchState()
    }

    private func suspendForSystemSleep() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.suspendForSystemSleep() }
            return
        }
        wakeWorkItem?.cancel()
        wakeWorkItem = nil
        guard isRunning || isSuspendedForSystem else { return }
        isSuspendedForSystem = true
        isRunning = false
        Self.hardwareFrames.end()
        stopEventTap()
        stopMultitouchSupport()
        resetTouchState()
        gestureLogger.info("Trackpad listeners suspended for system sleep/session resign.")
    }

    private func scheduleWakeRecovery() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.scheduleWakeRecovery() }
            return
        }
        wakeWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.resumeAfterSystemWake()
        }
        wakeWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: item)
    }

    private func resumeAfterSystemWake() {
        dispatchPrecondition(condition: .onQueue(.main))
        wakeWorkItem = nil
        let pref = AppState.shared.trackpadGesture
        guard pref != .off, (isRunning || isSuspendedForSystem) else { return }
        activePreference = pref
        isSuspendedForSystem = false
        isRunning = true
        gestureLogger.info("Trackpad listeners recovering after wake/session active.")
        rebuildMultitouchSupport()
        ensureEventTapHealthy()
    }

    private func ensureEventTapHealthy() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard isRunning, activePreference != .off, AXIsProcessTrusted() else { return }
        if let tap = eventTap {
            if !CFMachPortIsValid(tap) || !CGEvent.tapIsEnabled(tap: tap) {
                gestureLogger.warning("Gesture CGEventTap invalid or disabled; recreating.")
                stopEventTap()
                startEventTap()
            }
        } else {
            startEventTap()
        }
    }

    private static func recordHardwareStart(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        hardwareClockLock.lock()
        hardwareStartedUptime = now
        hardwareClockLock.unlock()
    }

    private static func recordHardwareFrame(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        hardwareClockLock.lock()
        lastHardwareFrameUptime = now
        hardwareClockLock.unlock()
    }

    private func shouldPreferHardwareStream(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard mtDevice != nil else { return false }
        Self.hardwareClockLock.lock()
        let lastFrame = Self.lastHardwareFrameUptime
        let started = Self.hardwareStartedUptime
        Self.hardwareClockLock.unlock()
        return (now - lastFrame) < 1.0 || (now - started) < 5.0
    }

    // MARK: - Event Tap (CGEventType.gesture / 1 << 29)

    private func startEventTap() {
        guard isRunning, activePreference != .off, eventTap == nil else { return }
        // Silently check if process is trusted; never pop up intrusive system prompts on launch.
        guard AXIsProcessTrusted() else {
            gestureLogger.info("Accessibility permission not enabled; CGEventTap skipped. MultitouchSupport will handle gestures without prompts.")
            return
        }

        // Mask: (1 << 29) kCGEventGesture, (1 << 30) kCGEventMagnify
        let mask: CGEventMask = (1 << 29) | (1 << 30)
        let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: { (proxy, type, event, refcon) -> Unmanaged<CGEvent>? in
                if type.rawValue == 0xFFFFFFFE || type.rawValue == 0xFFFFFFFF {
                    // Tap disabled by timeout / user input: re-enable
                    if TrackpadGestureMonitor.shared.isRunning, let tapPort = TrackpadGestureMonitor.shared.eventTap {
                        CGEvent.tapEnable(tap: tapPort, enable: true)
                    }
                    return Unmanaged.passUnretained(event)
                }

                // Prefer hardware snapshots when the hardware stream is active or freshly started;
                // if mtDevice stalls after sleep/wake, allow CGEventTap fallback to handle gestures.
                guard !TrackpadGestureMonitor.shared.shouldPreferHardwareStream() else {
                    return Unmanaged.passUnretained(event)
                }
                if type.rawValue == 29 || type.rawValue == 30 {
                    if let nsEvent = NSEvent(cgEvent: event) {
                        let touches = nsEvent.touches(matching: [.began, .moved, .stationary], in: nil)
                        if !touches.isEmpty {
                            var sumX: CGFloat = 0
                            var sumY: CGFloat = 0
                            for t in touches {
                                sumX += t.normalizedPosition.x
                                sumY += t.normalizedPosition.y
                            }
                            let count = CGFloat(touches.count)
                            let cx = sumX / count
                            let cy = sumY / count
                            var sumDist: CGFloat = 0
                            for t in touches {
                                let dx = t.normalizedPosition.x - cx
                                let dy = t.normalizedPosition.y - cy
                                sumDist += hypot(dx, dy)
                            }
                            let avgDist = sumDist / count
                            TrackpadGestureMonitor.shared.processTouchFrame(
                                fingerCount: touches.count,
                                averageDistance: avgDist
                            )
                        } else if nsEvent.phase == .ended || nsEvent.phase == .cancelled {
                            TrackpadGestureMonitor.shared.resetTouchState()
                        }
                    }
                }
                return Unmanaged.passUnretained(event)
            },
            userInfo: nil
        )

        guard let tap = tap else {
            gestureLogger.error("Gesture tap create failed.")
            return
        }

        self.eventTap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        self.runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        gestureLogger.info("CGEventTap gesture listener started.")
    }

    private func stopEventTap() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            self.eventTap = nil
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            self.runLoopSource = nil
        }
    }

    // MARK: - MultitouchSupport (Hardware Trackpad Driver Callback)

    private typealias MTContactCallback = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, Int32, Double, Int32) -> Int32

    private func startMultitouchSupport() {
        if let device = mtDevice, let start = mtStartFunc {
            Self.recordHardwareStart()
            Self.hardwareFrames.begin()
            start(device, 0)
            return
        }
        guard let handle = multitouchHandle ?? dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_NOW) else {
            gestureLogger.warning("MultitouchSupport.framework could not be opened.")
            return
        }
        multitouchHandle = handle

        typealias MTDeviceCreateDefaultFunc = @convention(c) () -> UnsafeMutableRawPointer?
        typealias MTRegisterCallbackFunc = @convention(c) (UnsafeMutableRawPointer, MTContactCallback) -> Void
        typealias MTUnregisterCallbackFunc = @convention(c) (UnsafeMutableRawPointer, MTContactCallback) -> Void
        typealias MTDeviceStartFunc = @convention(c) (UnsafeMutableRawPointer, Int32) -> Void
        typealias MTDeviceStopFunc = @convention(c) (UnsafeMutableRawPointer) -> Void
        typealias MTDeviceReleaseFunc = @convention(c) (UnsafeMutableRawPointer) -> Void

        guard let createSym = dlsym(handle, "MTDeviceCreateDefault"),
              let regSym = dlsym(handle, "MTRegisterContactFrameCallback"),
              let startSym = dlsym(handle, "MTDeviceStart"),
              let stopSym = dlsym(handle, "MTDeviceStop") else {
            gestureLogger.warning("Failed to resolve MultitouchSupport symbols.")
            return
        }

        let createDefault = unsafeBitCast(createSym, to: MTDeviceCreateDefaultFunc.self)
        let registerCallback = unsafeBitCast(regSym, to: MTRegisterCallbackFunc.self)
        let deviceStart = unsafeBitCast(startSym, to: MTDeviceStartFunc.self)
        self.mtCreateDefaultFunc = createDefault
        self.mtRegisterFunc = registerCallback
        if let unregSym = dlsym(handle, "MTUnregisterContactFrameCallback") {
            self.mtUnregisterFunc = unsafeBitCast(unregSym, to: MTUnregisterCallbackFunc.self)
        }
        self.mtStopFunc = unsafeBitCast(stopSym, to: MTDeviceStopFunc.self)
        if let releaseSym = dlsym(handle, "MTDeviceRelease") {
            self.mtReleaseFunc = unsafeBitCast(releaseSym, to: MTDeviceReleaseFunc.self)
        }
        self.mtStartFunc = deviceStart

        guard let dev = createDefault() else {
            gestureLogger.warning("MTDeviceCreateDefault returned nil.")
            return
        }
        self.mtDevice = dev

        let cb: MTContactCallback = { dev, touchesPtr, count, timestamp, frame in
            guard let token = TrackpadGestureMonitor.hardwareFrames.token() else { return 0 }
            TrackpadGestureMonitor.recordHardwareFrame()
            guard let touchesPtr = touchesPtr, count >= 3, count <= 16 else {
                TrackpadGestureMonitor.enqueueHardwareFrame(fingerCount: 0, averageDistance: 0, token: token)
                return 0
            }

            var activeCount = 0
            var sumX: Float = 0
            var sumY: Float = 0
            var points: [(Float, Float)] = []

            for i in 0..<Int(count) {
                let offset = i * 96
                let stateVal = touchesPtr.load(fromByteOffset: offset + 20, as: Int32.self)
                // Active touching states: began (1), moving (3), stationary (4)
                if stateVal == 1 || stateVal == 3 || stateVal == 4 {
                    let x = touchesPtr.load(fromByteOffset: offset + 32, as: Float.self)
                    let y = touchesPtr.load(fromByteOffset: offset + 36, as: Float.self)
                    guard x.isFinite, y.isFinite, (0...1).contains(x), (0...1).contains(y) else { continue }
                    sumX += x
                    sumY += y
                    points.append((x, y))
                    activeCount += 1
                }
            }

            if activeCount >= 3 {
                let cx = sumX / Float(activeCount)
                let cy = sumY / Float(activeCount)
                var sumDist: Float = 0
                for pt in points {
                    let dx = pt.0 - cx
                    let dy = pt.1 - cy
                    sumDist += sqrtf(dx * dx + dy * dy)
                }
                let avgDist = CGFloat(sumDist / Float(activeCount))
                TrackpadGestureMonitor.enqueueHardwareFrame(
                    fingerCount: activeCount, averageDistance: avgDist, token: token
                )
            } else {
                TrackpadGestureMonitor.enqueueHardwareFrame(fingerCount: 0, averageDistance: 0, token: token)
            }
            return 0
        }

        self.mtCallback = cb
        Self.recordHardwareStart()
        Self.hardwareFrames.begin()
        registerCallback(dev, cb)
        deviceStart(dev, 0)
        gestureLogger.info("MultitouchSupport hardware trackpad listener started.")
    }

    private func stopMultitouchSupport() {
        if let dev = mtDevice, let stop = mtStopFunc {
            stop(dev)
        }
    }

    private func rebuildMultitouchSupport() {
        Self.hardwareFrames.end()
        if let dev = mtDevice {
            mtStopFunc?(dev)
            if let cb = mtCallback {
                mtUnregisterFunc?(dev, cb)
            }
            mtReleaseFunc?(dev)
            mtDevice = nil
        }
        startMultitouchSupport()
    }

    // MARK: - Gesture Processing Engine

    private static func enqueueHardwareFrame(fingerCount: Int, averageDistance: CGFloat, token: UInt64) {
        // The driver-owned touch buffer is never captured beyond its callback.
        DispatchQueue.main.async {
            guard hardwareFrames.accepts(token) else { return }
            shared.processTouchFrame(fingerCount: fingerCount, averageDistance: averageDistance)
        }
    }

    private func processTouchFrame(fingerCount: Int, averageDistance: CGFloat) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard isRunning, let preference = activePreference else { return }
        let action = recognizer.process(
            fingerCount: fingerCount, averageDistance: averageDistance,
            preference: preference, isVisible: LaunchpadWindowController.shared.isVisible,
            now: ProcessInfo.processInfo.systemUptime
        )
        switch action {
        case .show:
            Self.restoreDesktopIfNeeded()
            LaunchpadWindowController.shared.show()
        case .hide:
            LaunchpadWindowController.shared.hide()
        case nil:
            break
        }
    }

    private func resetTouchState() {
        recognizer.reset()
    }
}
