import Foundation
import AppKit
import SwiftUI

/// Replicates `LaunchOSApplication` from LaunchOS binary (`LaunchOSApplication.swift`)
public final class LaunchOSApplication: NSApplication {
    public override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown {
            // Standard Cmd+Q / Cmd+W / Cmd+, / Cmd+R shortcuts inside borderless NSPanel
            if event.modifierFlags.contains(.command) {
                switch event.charactersIgnoringModifiers?.lowercased() {
                case ",":
                    PreferencesWindowController.shared.showWindow()
                    return
                case "w":
                    if AuxiliaryWindowPolicy.shouldCloseKeyWindowOnCommandW(
                        keyWindow: NSApp.keyWindow,
                        launchpadPanel: LaunchpadWindowController.shared.panel
                    ) {
                        NSApp.keyWindow?.performClose(nil)
                        return
                    }
                    if LaunchpadWindowController.shared.isVisible {
                        LaunchpadWindowController.shared.hide()
                        return
                    }
                case "r":
                    ApplicationManager.shared.scanApplications()
                    return
                default:
                    break
                }
            }
        }
        super.sendEvent(event)
    }
}

/// Replicates `AppDelegate` from LaunchOS binary (`AppDelegate.swift`)
public final class AppDelegate: NSObject, NSApplicationDelegate {
    private let launchDate = Date()
    private var showObserver: NSObjectProtocol?

    public func applicationDidFinishLaunching(_ notification: Notification) {
        let startupDecision = LaunchStartupPolicy.evaluate(
            arguments: CommandLine.arguments,
            currentAppleEvent: NSAppleEventManager.shared().currentAppleEvent,
            notificationUserInfo: notification.userInfo
        )

        let bundleID = Bundle.main.bundleIdentifier ?? "app.launchos.replica"
        let myPID = ProcessInfo.processInfo.processIdentifier
        let existingInstances = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.processIdentifier != myPID && !$0.isTerminated }
        if let existing = existingInstances.first {
            if !startupDecision.shouldStaySilent {
                DistributedNotificationCenter.default().postNotificationName(
                    Notification.Name("app.launchos.replica.show"),
                    object: nil,
                    userInfo: nil,
                    deliverImmediately: true
                )
                existing.activate(options: .activateIgnoringOtherApps)
            } else {
                NSLog("[LaunchPad] Duplicate silent launch (%@); terminating quietly without revealing Launchpad.", startupDecision.silentReason?.rawValue ?? "unknown")
            }
            NSApp.terminate(nil)
            return
        }

        showObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("app.launchos.replica.show"),
            object: nil,
            queue: .main
        ) { _ in
            LaunchpadWindowController.shared.show()
        }
        if let iconURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns") ?? Bundle.main.url(forResource: "Launchpad-Light", withExtension: "icns"),
           let image = NSImage(contentsOf: iconURL) {
            NSApp.applicationIconImage = image
        }

        AppState.shared.applyActivationPolicy()
        MenuBarManager.shared.updateStatusItemVisibility()

        // Initialize application list & import existing LaunchOS database on first launch
        _ = ApplicationManager.shared

        // Start global monitors (Hot Corners, Carbon Shortcut, F4, Trackpad Pinch, Finder Watcher)
        HotCornersMonitor.shared.start()
        InputEventMonitor.shared.start()
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { _ in
                ApplicationManager.shared.scanApplications()
            }
        }

        // Only show Launchpad if manually opened by user; remain silent in background on login auto-start
        if CommandLine.arguments.contains("--preferences") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                PreferencesWindowController.shared.showWindow()
            }
        } else if !startupDecision.shouldStaySilent {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                LaunchpadWindowController.shared.show()
            }
        } else {
            NSLog("[LaunchPad] Auto-started silently (%@); remaining quietly in background.", startupDecision.silentReason?.rawValue ?? "unknown")
        }
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard Date().timeIntervalSince(launchDate) > 0.8 else {
            return true
        }
        // Reopening the app is an explicit request to bring the launcher forward.
        // A panel on another Space must not turn this request into a hide.
        LaunchpadWindowController.shared.show()
        return true
    }

    public func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            if url.scheme == "launchos" {
                handleCustomURLScheme(url)
            } else if url.pathExtension.lowercased() == "launchos" {
                do {
                    try ApplicationManager.shared.importBackup(from: url)
                    LaunchpadWindowController.shared.show()
                } catch {
                    let alert = NSAlert(error: error)
                    alert.runModal()
                }
            }
        }
    }

    private func handleCustomURLScheme(_ url: URL) {
        switch url.host?.lowercased() {
        case "export-backup":
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "LaunchOS-Backup.launchos"
            if panel.runModal() == .OK, let targetURL = panel.url {
                try? ApplicationManager.shared.exportBackup(to: targetURL)
            }
        case "preferences":
            PreferencesWindowController.shared.showWindow()
        case "reorganize":
            ReorganizeLayoutWindowController.shared.showWindow()
        case "page":
            if let pageStr = url.pathComponents.last, let p = Int(pageStr) {
                LaunchpadWindowController.shared.show()
                withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) {
                    AppState.shared.currentPage = max(0, min(ApplicationManager.shared.totalPages - 1, p))
                }
            }
        default:
            LaunchpadWindowController.shared.show()
        }
    }
}

// Entry point
let app = LaunchOSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
