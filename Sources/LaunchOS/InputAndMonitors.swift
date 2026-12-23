import Foundation
import AppKit
import SwiftUI
import Carbon
import os.log

private let inputLogger = Logger(subsystem: "app.remixdesign.LaunchOS", category: "Input")

/// Replicates `HotCornersMonitor` from LaunchOS binary (`HotCornersMonitor.swift`)
public final class HotCornersMonitor {
    public static let shared = HotCornersMonitor()

    private var globalMouseMonitor: Any?
    private var localMouseMonitor: Any?
    private var lastTriggerTime: Date = .distantPast
    private let cornerThreshold: CGFloat = 6.0
    private let cooldownInterval: TimeInterval = 0.75
    private var workspaceObservers: [NSObjectProtocol] = []
    private var wakeWorkItem: DispatchWorkItem?

    private init() {
        let wsCenter = NSWorkspace.shared.notificationCenter
        for name in [
            NSWorkspace.didWakeNotification,
            NSWorkspace.screensDidWakeNotification,
            NSWorkspace.sessionDidBecomeActiveNotification
        ] {
            let obs = wsCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.scheduleWakeRefresh()
            }
            workspaceObservers.append(obs)
        }
    }

    deinit {
        let wsCenter = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers {
            wsCenter.removeObserver(obs)
        }
        workspaceObservers.removeAll()
        wakeWorkItem?.cancel()
        stop()
    }

    private func scheduleWakeRefresh() {
        wakeWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.wakeWorkItem = nil
            self?.start()
        }
        wakeWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: item)
    }

    public func start() {
        stop()
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] _ in
            self?.evaluateMouseLocation()
        }
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self] event in
            self?.evaluateMouseLocation()
            return event
        }
    }

    public func stop() {
        if let globalMouseMonitor {
            NSEvent.removeMonitor(globalMouseMonitor)
            self.globalMouseMonitor = nil
        }
        if let localMouseMonitor {
            NSEvent.removeMonitor(localMouseMonitor)
            self.localMouseMonitor = nil
        }
    }

    private func evaluateMouseLocation() {
        let corner = AppState.shared.hotCorner
        guard corner != .off else { return }

        let mouseLoc = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(mouseLoc, $0.frame, false) }) ?? NSScreen.main else {
            return
        }

        let frame = screen.frame
        let inTop = mouseLoc.y >= frame.maxY - cornerThreshold
        let inBottom = mouseLoc.y <= frame.minY + cornerThreshold
        let inLeft = mouseLoc.x <= frame.minX + cornerThreshold
        let inRight = mouseLoc.x >= frame.maxX - cornerThreshold

        let matched: Bool
        switch corner {
        case .off:
            matched = false
        case .topLeft:
            matched = inTop && inLeft
        case .topRight:
            matched = inTop && inRight
        case .bottomLeft:
            matched = inBottom && inLeft
        case .bottomRight:
            matched = inBottom && inRight
        }

        if matched && Date().timeIntervalSince(lastTriggerTime) > cooldownInterval {
            lastTriggerTime = Date()
            DispatchQueue.main.async {
                LaunchpadWindowController.shared.toggle()
            }
        }
    }
}

/// Replicates `InputEventMonitor` from LaunchOS binary (`InputEventMonitor.swift`)
public final class InputEventMonitor {
    public static let shared = InputEventMonitor()

    private var optionSpaceHotKeyRef: EventHotKeyRef?
    private var f4HotKeyRef: EventHotKeyRef?
    private var launchpadKeyHotKeyRef: EventHotKeyRef?
    private var f4CarbonRegistered: Bool = false
    private var launchpadKeyCarbonRegistered: Bool = false
    private var lastShortcutToggleUptime: TimeInterval = -.infinity
    private var eventHandlerRef: EventHandlerRef?
    private var globalGestureMonitor: Any?
    private var localKeyMonitor: Any?
    private var accumulatedMagnification: CGFloat = 0
    private var workspaceObservers: [NSObjectProtocol] = []
    private var wakeWorkItem: DispatchWorkItem?

    private init() {
        let wsCenter = NSWorkspace.shared.notificationCenter
        for name in [
            NSWorkspace.didWakeNotification,
            NSWorkspace.screensDidWakeNotification,
            NSWorkspace.sessionDidBecomeActiveNotification
        ] {
            let obs = wsCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.scheduleWakeRefresh()
            }
            workspaceObservers.append(obs)
        }
    }

    deinit {
        let wsCenter = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers {
            wsCenter.removeObserver(obs)
        }
        workspaceObservers.removeAll()
        wakeWorkItem?.cancel()
        stop()
    }

    private func scheduleWakeRefresh() {
        wakeWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.wakeWorkItem = nil
            self.reregisterHotKey()
            self.registerGestureMonitors()
            inputLogger.info("InputEventMonitor refreshed hotkeys and monitors after wake/session active.")
        }
        wakeWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: item)
    }

    public func start() {
        reregisterHotKey()
        registerGestureMonitors()
        TrackpadGestureMonitor.shared.start()
    }

    public func stop() {
        wakeWorkItem?.cancel()
        wakeWorkItem = nil
        TrackpadGestureMonitor.shared.stop()
        unregisterCarbonHotKeys()
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }
        removeGestureMonitors()
    }

    public func reregisterHotKey() {
        unregisterCarbonHotKeys()
        registerCarbonHotKey()
    }

    private func unregisterCarbonHotKeys() {
        if let ref = optionSpaceHotKeyRef {
            UnregisterEventHotKey(ref)
            optionSpaceHotKeyRef = nil
        }
        if let ref = f4HotKeyRef {
            UnregisterEventHotKey(ref)
            f4HotKeyRef = nil
        }
        if let ref = launchpadKeyHotKeyRef {
            UnregisterEventHotKey(ref)
            launchpadKeyHotKeyRef = nil
        }
        f4CarbonRegistered = false
        launchpadKeyCarbonRegistered = false
    }

    private func triggerShortcutToggle() {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastShortcutToggleUptime > 0.18 else { return }
        lastShortcutToggleUptime = now
        LaunchpadWindowController.shared.toggle()
    }

    private func registerCarbonHotKey() {
        guard AppState.shared.enableF4Shortcut else { return }

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        if eventHandlerRef == nil {
            let callback: EventHandlerUPP = { _, _, _ -> OSStatus in
                DispatchQueue.main.async {
                    InputEventMonitor.shared.triggerShortcutToggle()
                }
                return noErr
            }
            let handlerStatus = InstallEventHandler(
                GetApplicationEventTarget(),
                callback,
                1,
                &eventType,
                nil,
                &eventHandlerRef
            )
            if handlerStatus != noErr {
                inputLogger.error("InstallEventHandler failed with OSStatus \(handlerStatus).")
            }
        }

        // Default shortcut: Option + Space (keyCode 49, optionKey)
        let optionSpaceID = EventHotKeyID(signature: OSType(0x4C4F5331), id: 1) // 'LOS1'
        let optionSpaceStatus = RegisterEventHotKey(
            UInt32(kVK_Space),
            UInt32(optionKey),
            optionSpaceID,
            GetApplicationEventTarget(),
            0,
            &optionSpaceHotKeyRef
        )
        if optionSpaceStatus != noErr {
            inputLogger.warning("RegisterEventHotKey(Option+Space) failed with OSStatus \(optionSpaceStatus).")
        }

        // F4 function key (keyCode 118, no modifiers)
        let f4ID = EventHotKeyID(signature: OSType(0x4C4F5331), id: 2)
        let f4Status = RegisterEventHotKey(
            UInt32(kVK_F4),
            0,
            f4ID,
            GetApplicationEventTarget(),
            0,
            &f4HotKeyRef
        )
        f4CarbonRegistered = (f4Status == noErr)
        if !f4CarbonRegistered {
            inputLogger.warning("RegisterEventHotKey(F4) failed with OSStatus \(f4Status).")
        }

        // Apple Launchpad hardware key (keyCode 131, no modifiers)
        let launchpadID = EventHotKeyID(signature: OSType(0x4C4F5331), id: 3)
        let launchpadStatus = RegisterEventHotKey(
            UInt32(131),
            0,
            launchpadID,
            GetApplicationEventTarget(),
            0,
            &launchpadKeyHotKeyRef
        )
        launchpadKeyCarbonRegistered = (launchpadStatus == noErr)
        if !launchpadKeyCarbonRegistered {
            inputLogger.info("RegisterEventHotKey(keyCode 131) unavailable (OSStatus \(launchpadStatus)); NSEvent fallback active.")
        }
    }

    private func removeGestureMonitors() {
        if let globalGestureMonitor {
            NSEvent.removeMonitor(globalGestureMonitor)
            self.globalGestureMonitor = nil
        }
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
            self.localKeyMonitor = nil
        }
    }

    private func registerGestureMonitors() {
        removeGestureMonitors()
        globalGestureMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.magnify, .keyDown]) { [weak self] event in
            self?.handleGlobalEvent(event)
        }

        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged, .magnify]) { [weak self] event in
            if let self = self, self.handleLocalEvent(event) {
                return nil
            }
            return event
        }
    }

    private func handleGlobalEvent(_ event: NSEvent) {
        if event.type == .magnify {
            let gesturePref = AppState.shared.trackpadGesture
            guard gesturePref != .off else { return }
            if event.phase == .began {
                accumulatedMagnification = 0
            }
            accumulatedMagnification += event.magnification
            if accumulatedMagnification < -0.35 {
                accumulatedMagnification = 0
                DispatchQueue.main.async {
                    LaunchpadWindowController.shared.show()
                }
            }
        } else if event.type == .keyDown {
            // F4 Launchpad hardware key (keyCode 131 or 118) fallback when Carbon registration is unavailable
            guard AppState.shared.enableF4Shortcut else { return }
            if (event.keyCode == 118 && !f4CarbonRegistered) || (event.keyCode == 131 && !launchpadKeyCarbonRegistered) {
                DispatchQueue.main.async {
                    self.triggerShortcutToggle()
                }
            }
        }
    }

    private func handleLocalEvent(_ event: NSEvent) -> Bool {
        if event.type == .flagsChanged {
            let optionHeld = event.modifierFlags.contains(.option)
            if AppState.shared.enableOptionUninstallMode && LaunchpadWindowController.shared.isVisible {
                let isLaunchpadFocused = AuxiliaryWindowPolicy.shouldRouteLocalLaunchpadEvent(
                    launchpadVisible: true,
                    eventWindow: event.window,
                    keyWindow: NSApp.keyWindow,
                    launchpadPanel: LaunchpadWindowController.shared.panel
                )
                if isLaunchpadFocused || !optionHeld {
                    DispatchQueue.main.async {
                        ApplicationManager.shared.isUninstallJiggleMode = isLaunchpadFocused && optionHeld
                    }
                }
            }
            return false
        }

        if event.type == .keyDown && AuxiliaryWindowPolicy.shouldRouteLocalLaunchpadEvent(
            launchpadVisible: LaunchpadWindowController.shared.isVisible,
            eventWindow: event.window,
            keyWindow: NSApp.keyWindow,
            launchpadPanel: LaunchpadWindowController.shared.panel
        ) {
            let appMgr = ApplicationManager.shared
            let cols = max(4, AppState.shared.columnsPerPage)

            switch event.keyCode {
            case 53: // Escape
                if PagerInteractionState.shared.blankAreaDrag != nil {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.88)) {
                        PagerInteractionState.shared.cancelBlankAreaDrag()
                    }
                    return true
                }
                if LaunchpadDragSession.shared.isDragging || LaunchpadDragSession.shared.pressedItemID != nil {
                    LaunchpadDragSession.shared.cancelDrag()
                    return true
                }
                DispatchQueue.main.async {
                    if appMgr.openedFolderID != nil {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                            appMgr.openedFolderID = nil
                        }
                    } else if appMgr.isUninstallJiggleMode {
                        appMgr.isUninstallJiggleMode = false
                    } else if !appMgr.currentSearchQuery.isEmpty {
                        appMgr.currentSearchQuery = ""
                    } else {
                        LaunchpadWindowController.shared.hide()
                    }
                }
                return true
            case 36, 76: // Enter / Return
                if !appMgr.currentSearchQuery.isEmpty {
                    DispatchQueue.main.async {
                        appMgr.launchSelectedSearchApp()
                    }
                    return true
                }
            case 125: // Down Arrow
                if !appMgr.currentSearchQuery.isEmpty {
                    DispatchQueue.main.async {
                        withAnimation(.easeOut(duration: 0.12)) {
                            appMgr.moveSearchSelection(deltaRow: 1, deltaCol: 0, cols: cols)
                        }
                    }
                    return true
                }
            case 126: // Up Arrow
                if !appMgr.currentSearchQuery.isEmpty {
                    DispatchQueue.main.async {
                        withAnimation(.easeOut(duration: 0.12)) {
                            appMgr.moveSearchSelection(deltaRow: -1, deltaCol: 0, cols: cols)
                        }
                    }
                    return true
                }
            case 124: // Right Arrow
                if !appMgr.currentSearchQuery.isEmpty {
                    DispatchQueue.main.async {
                        withAnimation(.easeOut(duration: 0.12)) {
                            appMgr.moveSearchSelection(deltaRow: 0, deltaCol: 1, cols: cols)
                        }
                    }
                    return true
                } else if appMgr.openedFolderID == nil {
                    DispatchQueue.main.async {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                            AppState.shared.currentPage = min(appMgr.totalPages - 1, AppState.shared.currentPage + 1)
                        }
                    }
                    return true
                }
            case 123: // Left Arrow
                if !appMgr.currentSearchQuery.isEmpty {
                    DispatchQueue.main.async {
                        withAnimation(.easeOut(duration: 0.12)) {
                            appMgr.moveSearchSelection(deltaRow: 0, deltaCol: -1, cols: cols)
                        }
                    }
                    return true
                } else if appMgr.openedFolderID == nil {
                    DispatchQueue.main.async {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                            AppState.shared.currentPage = max(0, AppState.shared.currentPage - 1)
                        }
                    }
                    return true
                }
            case 48: // Tab
                if !appMgr.currentSearchQuery.isEmpty {
                    let isShift = event.modifierFlags.contains(.shift)
                    DispatchQueue.main.async {
                        withAnimation(.easeOut(duration: 0.12)) {
                            appMgr.cycleSearchSelection(forward: !isShift)
                        }
                    }
                    return true
                }
            default:
                break
            }
        }
        return false
    }
}

/// Replicates `MenuBarManager` from LaunchOS binary (`MenuBarManager.swift`)
public final class MenuBarManager: NSObject {
    public static let shared = MenuBarManager()

    private var statusItem: NSStatusItem?

    private override init() {
        super.init()
        NotificationCenter.default.addObserver(
            forName: .preferencesChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.updateStatusItemVisibility()
        }
    }

    public func updateStatusItemVisibility() {
        if AppState.shared.showMenubarIcon {
            if statusItem == nil {
                let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
                if let button = item.button {
                    let img = NSImage(systemSymbolName: "square.grid.3x3.fill", accessibilityDescription: "LaunchPad")
                    img?.isTemplate = true
                    button.image = img
                    button.toolTip = "LaunchPad"
                }
                item.menu = buildMenu()
                statusItem = item
            } else {
                statusItem?.menu = buildMenu()
            }
        } else {
            if let statusItem {
                NSStatusBar.system.removeStatusItem(statusItem)
                self.statusItem = nil
            }
        }
    }

    public func buildMenu() -> NSMenu {
        let menu = NSMenu(title: "LaunchPad")

        let openItem = NSMenuItem(title: "打开 LaunchPad (⌥Space)", action: #selector(openLaunchpad), keyEquivalent: "")
        openItem.target = self
        menu.addItem(openItem)

        menu.addItem(.separator())

        // Display mode submenu
        let modeMenu = NSMenu(title: "显示模式")
        for mode in DisplayMode.allCases {
            let item = NSMenuItem(title: mode.title, action: #selector(selectDisplayMode(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            item.state = (AppState.shared.displayMode == mode) ? .on : .off
            modeMenu.addItem(item)
        }
        let modeRoot = NSMenuItem(title: "显示模式", action: nil, keyEquivalent: "")
        modeRoot.submenu = modeMenu
        menu.addItem(modeRoot)

        // Browsing style submenu
        let styleMenu = NSMenu(title: "浏览样式")
        for style in BrowsingStyle.allCases {
            let item = NSMenuItem(title: style.title, action: #selector(selectBrowsingStyle(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = style.rawValue
            item.state = (AppState.shared.browsingStyle == style) ? .on : .off
            styleMenu.addItem(item)
        }
        let styleRoot = NSMenuItem(title: "浏览样式", action: nil, keyEquivalent: "")
        styleRoot.submenu = styleMenu
        menu.addItem(styleRoot)

        menu.addItem(.separator())

        let reorgItem = NSMenuItem(title: "整理布局...", action: #selector(openReorganizeLayout), keyEquivalent: "")
        reorgItem.target = self
        menu.addItem(reorgItem)

        let rescanItem = NSMenuItem(title: "重新扫描应用程序", action: #selector(rescanApplications), keyEquivalent: "r")
        rescanItem.target = self
        menu.addItem(rescanItem)

        let prefsItem = NSMenuItem(title: "偏好设置...", action: #selector(openPreferences), keyEquivalent: ",")
        prefsItem.target = self
        menu.addItem(prefsItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "退出 LaunchPad", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        return menu
    }

    @objc private func openLaunchpad() {
        LaunchpadWindowController.shared.toggle()
    }

    @objc private func selectDisplayMode(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String, let mode = DisplayMode(rawValue: raw) {
            AppState.shared.displayMode = mode
            updateStatusItemVisibility()
            if LaunchpadWindowController.shared.isVisible {
                LaunchpadWindowController.shared.reconfigureWindowMode()
            }
        }
    }

    @objc private func selectBrowsingStyle(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String, let style = BrowsingStyle(rawValue: raw) {
            AppState.shared.browsingStyle = style
            updateStatusItemVisibility()
        }
    }

    @objc private func openReorganizeLayout() {
        ReorganizeLayoutWindowController.shared.showWindow()
    }

    @objc private func rescanApplications() {
        ApplicationManager.shared.scanApplications()
    }

    @objc private func openPreferences() {
        PreferencesWindowController.shared.showWindow()
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}
