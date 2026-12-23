import XCTest
import AppKit
@testable import LaunchOS

final class AuxiliaryWindowPolicyTests: XCTestCase {
    func testPreferencesWindowLevelFloatsAboveLaunchpadWhenVisible() {
        let windowModeLevel = NSWindow.Level.floating
        let fullScreenShowDockLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) - 1)
        let fullScreenHideDockLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 3)

        let overWindow = AuxiliaryWindowPolicy.preferencesWindowLevel(
            launchpadVisible: true,
            launchpadLevel: windowModeLevel
        )
        XCTAssertTrue(overWindow.rawValue > windowModeLevel.rawValue)

        let overFullScreenShowDock = AuxiliaryWindowPolicy.preferencesWindowLevel(
            launchpadVisible: true,
            launchpadLevel: fullScreenShowDockLevel
        )
        XCTAssertEqual(overFullScreenShowDock.rawValue, fullScreenShowDockLevel.rawValue + 1)
        XCTAssertTrue(overFullScreenShowDock.rawValue < Int(CGWindowLevelForKey(.popUpMenuWindow)))

        let overFullScreenHideDock = AuxiliaryWindowPolicy.preferencesWindowLevel(
            launchpadVisible: true,
            launchpadLevel: fullScreenHideDockLevel
        )
        XCTAssertEqual(overFullScreenHideDock.rawValue, fullScreenHideDockLevel.rawValue + 1)
        XCTAssertTrue(overFullScreenHideDock.rawValue < Int(CGWindowLevelForKey(.popUpMenuWindow)))
    }

    func testPreferencesWindowLevelReturnsToFloatingWhenLaunchpadHidden() {
        let fullScreenHideDockLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 3)
        let hiddenLevel = AuxiliaryWindowPolicy.preferencesWindowLevel(
            launchpadVisible: false,
            launchpadLevel: fullScreenHideDockLevel
        )
        XCTAssertEqual(hiddenLevel, .floating)
    }

    func testReorganizeWindowLevelStaysAboveBothLaunchpadAndPreferences() {
        let launchpadLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 3)
        let prefsLevel = AuxiliaryWindowPolicy.preferencesWindowLevel(
            launchpadVisible: true,
            launchpadLevel: launchpadLevel
        )
        let reorgLevel = AuxiliaryWindowPolicy.reorganizeWindowLevel(
            launchpadVisible: true,
            launchpadLevel: launchpadLevel,
            preferencesVisible: true,
            preferencesLevel: prefsLevel
        )
        XCTAssertTrue(reorgLevel.rawValue > prefsLevel.rawValue)
        XCTAssertTrue(reorgLevel.rawValue > launchpadLevel.rawValue)
        XCTAssertTrue(reorgLevel.rawValue < Int(CGWindowLevelForKey(.popUpMenuWindow)))

        let standaloneLevel = AuxiliaryWindowPolicy.reorganizeWindowLevel(
            launchpadVisible: false,
            launchpadLevel: launchpadLevel,
            preferencesVisible: false,
            preferencesLevel: .floating
        )
        XCTAssertEqual(standaloneLevel, .normal)
    }

    func testCollectionBehaviorSupportsActiveAndFullScreenSpacesWithoutConflictingFlags() {
        let behavior = AuxiliaryWindowPolicy.collectionBehavior
        XCTAssertTrue(behavior.contains(.moveToActiveSpace))
        XCTAssertTrue(behavior.contains(.fullScreenAuxiliary))
        XCTAssertFalse(behavior.contains(.canJoinAllSpaces))
    }

    func testLocalEventRoutingOnlyTargetsLaunchpadWhenLaunchpadIsFocused() {
        let launchpad = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
            styleMask: [.borderless],
            backing: .buffered,
            defer: true
        )
        let prefs = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 430, height: 340),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: true
        )

        XCTAssertTrue(AuxiliaryWindowPolicy.shouldRouteLocalLaunchpadEvent(
            launchpadVisible: true,
            eventWindow: launchpad,
            keyWindow: launchpad,
            launchpadPanel: launchpad
        ))
        XCTAssertFalse(AuxiliaryWindowPolicy.shouldRouteLocalLaunchpadEvent(
            launchpadVisible: true,
            eventWindow: prefs,
            keyWindow: prefs,
            launchpadPanel: launchpad
        ))
        XCTAssertFalse(AuxiliaryWindowPolicy.shouldRouteLocalLaunchpadEvent(
            launchpadVisible: true,
            eventWindow: nil,
            keyWindow: prefs,
            launchpadPanel: launchpad
        ))
        XCTAssertFalse(AuxiliaryWindowPolicy.shouldRouteLocalLaunchpadEvent(
            launchpadVisible: false,
            eventWindow: launchpad,
            keyWindow: launchpad,
            launchpadPanel: launchpad
        ))
    }

    func testCommandWClosesAuxiliaryWindowInsteadOfHidingLaunchpad() {
        let launchpad = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
            styleMask: [.borderless],
            backing: .buffered,
            defer: true
        )
        let prefs = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 430, height: 340),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: true
        )

        XCTAssertTrue(AuxiliaryWindowPolicy.shouldCloseKeyWindowOnCommandW(
            keyWindow: prefs,
            launchpadPanel: launchpad
        ))
        XCTAssertFalse(AuxiliaryWindowPolicy.shouldCloseKeyWindowOnCommandW(
            keyWindow: launchpad,
            launchpadPanel: launchpad
        ))
        XCTAssertFalse(AuxiliaryWindowPolicy.shouldCloseKeyWindowOnCommandW(
            keyWindow: nil,
            launchpadPanel: launchpad
        ))
    }

    func testBlankTapDismissalSuppressedWhileAuxiliaryWindowVisible() {
        XCTAssertFalse(AuxiliaryWindowPolicy.shouldDismissLaunchpadOnBlankTap(hasVisibleAuxiliaryWindow: true))
        XCTAssertTrue(AuxiliaryWindowPolicy.shouldDismissLaunchpadOnBlankTap(hasVisibleAuxiliaryWindow: false))
    }

    func testCenteredOriginClampsInsideVisibleFrame() {
        let visibleFrame = CGRect(x: 100, y: 50, width: 1200, height: 800)
        let centered = AuxiliaryWindowPolicy.centeredOrigin(
            windowSize: CGSize(width: 430, height: 340),
            visibleFrame: visibleFrame
        )
        XCTAssertEqual(centered, CGPoint(x: 485, y: 280))

        let oversized = AuxiliaryWindowPolicy.centeredOrigin(
            windowSize: CGSize(width: 1500, height: 950),
            visibleFrame: visibleFrame
        )
        XCTAssertEqual(oversized, CGPoint(x: 100, y: 50))
    }

    func testTopAnchoredFrameKeepsTopEdgeInvariantAndClampsToScreenBottom() {
        let visibleFrame = CGRect(x: 0, y: 65, width: 1512, height: 880)
        let currentFrame = CGRect(x: 541, y: 315, width: 430, height: 500) // maxY = 815

        // Switching from short General tab to tall Interface tab keeps maxY = 815 exact.
        let tallFrame = AuxiliaryWindowPolicy.topAnchoredFrame(
            currentFrame: currentFrame,
            targetWidth: 430,
            targetContentHeight: 620,
            chromeHeight: 91,
            visibleFrame: visibleFrame
        )
        XCTAssertEqual(tallFrame.maxY, currentFrame.maxY)
        XCTAssertEqual(tallFrame.height, 711)
        XCTAssertTrue(tallFrame.minY >= visibleFrame.minY)

        // Switching back to short About tab keeps maxY = 815 exact.
        let shortFrame = AuxiliaryWindowPolicy.topAnchoredFrame(
            currentFrame: tallFrame,
            targetWidth: 430,
            targetContentHeight: 320,
            chromeHeight: 91,
            visibleFrame: visibleFrame
        )
        XCTAssertEqual(shortFrame.maxY, currentFrame.maxY)
        XCTAssertEqual(shortFrame.height, 411)

        // Even when user dragged window near bottom of screen, top edge still never moves upward.
        let lowFrame = CGRect(x: 541, y: 120, width: 430, height: 380) // maxY = 500
        let clampedTall = AuxiliaryWindowPolicy.topAnchoredFrame(
            currentFrame: lowFrame,
            targetWidth: 430,
            targetContentHeight: 620,
            chromeHeight: 91,
            visibleFrame: visibleFrame
        )
        XCTAssertEqual(clampedTall.maxY, lowFrame.maxY)
        XCTAssertTrue(clampedTall.minY >= visibleFrame.minY)
    }

    func testInitialPreferencesOriginLeavesHeadroomForTallTabs() {
        let visibleFrame = CGRect(x: 0, y: 65, width: 1512, height: 880)
        let initialSize = CGSize(width: 430, height: 472)
        let origin = AuxiliaryWindowPolicy.initialPreferencesOrigin(
            windowSize: initialSize,
            referenceMaxHeight: 680,
            visibleFrame: visibleFrame
        )
        let initialTopY = origin.y + initialSize.height
        XCTAssertTrue(initialTopY - 680 >= visibleFrame.minY)
        XCTAssertTrue(initialTopY <= visibleFrame.maxY)
    }

    func testTabSlideDirectionMatchesHorizontalTabOrder() {
        XCTAssertEqual(AuxiliaryWindowPolicy.tabSlideDirection(from: 0, to: 2), 1.0)
        XCTAssertEqual(AuxiliaryWindowPolicy.tabSlideDirection(from: 3, to: 1), -1.0)
        XCTAssertEqual(AuxiliaryWindowPolicy.tabSlideDirection(from: 2, to: 2), 0.0)
    }
}
