import Foundation
import AppKit

/// Presentation, window-level, and event-routing policy for auxiliary windows
/// (`PreferencesWindowController`, `ReorganizeLayoutWindowController`) when Launchpad stays open.
public enum AuxiliaryWindowPolicy {
    /// Allows auxiliary panels to appear over the active Desktop or full-screen app Space
    /// without triggering a macOS Space switch away from Launchpad.
    public static let collectionBehavior: NSWindow.CollectionBehavior = [
        .moveToActiveSpace,
        .fullScreenAuxiliary
    ]

    /// Keeps the Preferences panel strictly above Launchpad while Launchpad is visible
    /// (mirroring LaunchOS 2.5.1 build 546 placing Preferences 1 level above the launcher),
    /// and returns it to normal `.floating` level when Launchpad is hidden.
    public static func preferencesWindowLevel(
        launchpadVisible: Bool,
        launchpadLevel: NSWindow.Level
    ) -> NSWindow.Level {
        guard launchpadVisible else { return .floating }
        return NSWindow.Level(rawValue: max(NSWindow.Level.floating.rawValue, launchpadLevel.rawValue + 1))
    }

    /// Keeps the Reorganize Layout window above both Launchpad and Preferences when opened over them.
    public static func reorganizeWindowLevel(
        launchpadVisible: Bool,
        launchpadLevel: NSWindow.Level,
        preferencesVisible: Bool,
        preferencesLevel: NSWindow.Level
    ) -> NSWindow.Level {
        var targetRaw = NSWindow.Level.normal.rawValue
        if launchpadVisible {
            targetRaw = max(targetRaw, max(NSWindow.Level.floating.rawValue, launchpadLevel.rawValue + 1))
        }
        if preferencesVisible {
            targetRaw = max(targetRaw, preferencesLevel.rawValue + 1)
        }
        return NSWindow.Level(rawValue: targetRaw)
    }

    /// Routes local Launchpad shortcuts (`Escape`, arrows, `Tab`, `Return`, `Option` jiggle)
    /// only when the Launchpad panel itself is the event/key window.
    public static func shouldRouteLocalLaunchpadEvent(
        launchpadVisible: Bool,
        eventWindow: NSWindow?,
        keyWindow: NSWindow?,
        launchpadPanel: NSWindow?
    ) -> Bool {
        guard launchpadVisible, let launchpadPanel else { return false }
        if let eventWindow {
            return eventWindow === launchpadPanel
        }
        return keyWindow === launchpadPanel
    }

    /// Ensures `Cmd+W` closes a focused auxiliary window (e.g., Preferences) instead of dismissing Launchpad.
    public static func shouldCloseKeyWindowOnCommandW(
        keyWindow: NSWindow?,
        launchpadPanel: NSWindow?
    ) -> Bool {
        guard let keyWindow, keyWindow !== launchpadPanel else { return false }
        return keyWindow.styleMask.contains(.closable)
    }

    /// Avoids dismissing Launchpad via blank-area taps while an auxiliary window is open above it.
    public static func shouldDismissLaunchpadOnBlankTap(hasVisibleAuxiliaryWindow: Bool) -> Bool {
        !hasVisibleAuxiliaryWindow
    }

    /// Centers a window within `visibleFrame`, clamped so the window stays inside the visible screen area.
    public static func centeredOrigin(windowSize: CGSize, visibleFrame: CGRect) -> CGPoint {
        let rawX = visibleFrame.midX - windowSize.width / 2.0
        let rawY = visibleFrame.midY - windowSize.height / 2.0
        let minX = visibleFrame.minX
        let maxX = max(minX, visibleFrame.maxX - windowSize.width)
        let minY = visibleFrame.minY
        let maxY = max(minY, visibleFrame.maxY - windowSize.height)
        return CGPoint(
            x: min(max(rawX, minX), maxX).rounded(),
            y: min(max(rawY, minY), maxY).rounded()
        )
    }

    /// Computes initial Preferences origin using a tall reference height so switching from a short tab
    /// to a tall tab never hits the bottom of `visibleFrame` and forces the top toolbar upward.
    public static func initialPreferencesOrigin(
        windowSize: CGSize,
        referenceMaxHeight: CGFloat,
        visibleFrame: CGRect
    ) -> CGPoint {
        let clampedRefHeight = min(max(windowSize.height, referenceMaxHeight), max(windowSize.height, visibleFrame.height - 48.0))
        let desiredTopY = min(visibleFrame.maxY - 24.0, (visibleFrame.midY + clampedRefHeight / 2.0).rounded())
        let rawY = desiredTopY - windowSize.height
        let minX = visibleFrame.minX
        let maxX = max(minX, visibleFrame.maxX - windowSize.width)
        let rawX = visibleFrame.midX - windowSize.width / 2.0
        let minY = visibleFrame.minY + 8.0
        let maxYOrigin = max(minY, visibleFrame.maxY - windowSize.height)
        return CGPoint(
            x: min(max(rawX, minX), maxX).rounded(),
            y: min(max(rawY, minY), maxYOrigin).rounded()
        )
    }

    /// Computes a resized window frame whose top edge (`maxY`) stays strictly invariant
    /// while clamping downward growth so macOS never shoves the top toolbar upward.
    public static func topAnchoredFrame(
        currentFrame: CGRect,
        targetWidth: CGFloat,
        targetContentHeight: CGFloat,
        chromeHeight: CGFloat,
        visibleFrame: CGRect?,
        minContentHeight: CGFloat = 200.0
    ) -> CGRect {
        let fixedTopY = currentFrame.maxY
        var totalHeight = (chromeHeight + max(minContentHeight, targetContentHeight)).rounded()
        if let visibleFrame {
            let maxHeightAboveBottom = max(chromeHeight + minContentHeight, (fixedTopY - visibleFrame.minY - 8.0).rounded(.down))
            totalHeight = min(totalHeight, maxHeightAboveBottom)
        }
        return CGRect(
            x: currentFrame.origin.x,
            y: fixedTopY - totalHeight,
            width: targetWidth,
            height: totalHeight
        )
    }

    /// Horizontal slide direction for tab transitions (`+1` when moving right, `-1` when moving left, `0` if unchanged).
    public static func tabSlideDirection(from oldIndex: Int, to newIndex: Int) -> CGFloat {
        if newIndex > oldIndex { return 1.0 }
        if newIndex < oldIndex { return -1.0 }
        return 0.0
    }
}
