import XCTest
import AppKit
import Carbon
@testable import LaunchOS

final class LaunchStartupPolicyTests: XCTestCase {
    func testConstantsMatchAppleEventsSDK() {
        XCTAssertEqual(LaunchStartupPolicy.eventClassCore, AEEventClass(kCoreEventClass))
        XCTAssertEqual(LaunchStartupPolicy.eventClassInternet, AEEventClass(kInternetEventClass))
        XCTAssertEqual(LaunchStartupPolicy.eventIDOpenApplication, AEEventID(kAEOpenApplication))
        XCTAssertEqual(LaunchStartupPolicy.eventIDOpenDocuments, AEEventID(kAEOpenDocuments))
        XCTAssertEqual(LaunchStartupPolicy.keywordPropData, AEKeyword(keyAEPropData))
        XCTAssertEqual(LaunchStartupPolicy.enumLaunchedAsLogInItem, OSType(keyAELaunchedAsLogInItem))
        XCTAssertEqual(LaunchStartupPolicy.enumLaunchedAsServiceItem, OSType(keyAELaunchedAsServiceItem))
    }

    func testLoginItemAppleEventStaysSilent() {
        let event = NSAppleEventDescriptor(
            eventClass: AEEventClass(kCoreEventClass),
            eventID: AEEventID(kAEOpenApplication),
            targetDescriptor: nil,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        event.setParam(
            NSAppleEventDescriptor(enumCode: OSType(keyAELaunchedAsLogInItem)),
            forKeyword: AEKeyword(keyAEPropData)
        )

        // Verify why the legacy check failed: loginwindow passes 'lgit' in 'prdt' parameter, not as an attribute.
        XCTAssertTrue(event.attributeDescriptor(forKeyword: AEKeyword(keyAELaunchedAsLogInItem)) == nil)

        let decision = LaunchStartupPolicy.evaluate(
            arguments: ["/Applications/LaunchPad.app/Contents/MacOS/LaunchOS"],
            currentAppleEvent: event,
            notificationUserInfo: [NSApplication.launchIsDefaultUserInfoKey: true]
        )
        XCTAssertEqual(decision, LaunchStartupDecision(silentReason: .loginItemAppleEvent))
        XCTAssertTrue(decision.shouldStaySilent)
    }

    func testServiceItemAppleEventStaysSilent() {
        let event = NSAppleEventDescriptor(
            eventClass: AEEventClass(kCoreEventClass),
            eventID: AEEventID(kAEOpenApplication),
            targetDescriptor: nil,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        event.setParam(
            NSAppleEventDescriptor(enumCode: OSType(keyAELaunchedAsServiceItem)),
            forKeyword: AEKeyword(keyAEPropData)
        )

        let decision = LaunchStartupPolicy.evaluate(
            arguments: ["/Applications/LaunchPad.app/Contents/MacOS/LaunchOS"],
            currentAppleEvent: event,
            notificationUserInfo: nil
        )
        XCTAssertEqual(decision, LaunchStartupDecision(silentReason: .serviceItemAppleEvent))
        XCTAssertTrue(decision.shouldStaySilent)
    }

    func testManualOpenApplicationShowsLaunchpad() {
        let event = NSAppleEventDescriptor(
            eventClass: AEEventClass(kCoreEventClass),
            eventID: AEEventID(kAEOpenApplication),
            targetDescriptor: nil,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )

        let decision = LaunchStartupPolicy.evaluate(
            arguments: ["/Applications/LaunchPad.app/Contents/MacOS/LaunchOS"],
            currentAppleEvent: event,
            notificationUserInfo: [NSApplication.launchIsDefaultUserInfoKey: true]
        )
        XCTAssertEqual(decision, LaunchStartupDecision(silentReason: nil))
        XCTAssertFalse(decision.shouldStaySilent)
    }

    func testNilAppleEventDefaultLaunchShowsLaunchpad() {
        let decision = LaunchStartupPolicy.evaluate(
            arguments: ["/Applications/LaunchPad.app/Contents/MacOS/LaunchOS"],
            currentAppleEvent: nil,
            notificationUserInfo: [NSApplication.launchIsDefaultUserInfoKey: true]
        )
        XCTAssertEqual(decision, LaunchStartupDecision(silentReason: nil))
        XCTAssertFalse(decision.shouldStaySilent)
    }

    func testNonDefaultLaunchUserInfoStaysSilent() {
        let decision = LaunchStartupPolicy.evaluate(
            arguments: ["/Applications/LaunchPad.app/Contents/MacOS/LaunchOS"],
            currentAppleEvent: nil,
            notificationUserInfo: [NSApplication.launchIsDefaultUserInfoKey: false]
        )
        XCTAssertEqual(decision, LaunchStartupDecision(silentReason: .nonDefaultLaunch))
        XCTAssertTrue(decision.shouldStaySilent)
    }

    func testCLIArgumentsStaySilent() {
        for flag in ["--login", "--login-item", "--background", "-background", "--hidden", "-hidden"] {
            let decision = LaunchStartupPolicy.evaluate(
                arguments: ["/Applications/LaunchPad.app/Contents/MacOS/LaunchOS", flag],
                currentAppleEvent: nil,
                notificationUserInfo: [NSApplication.launchIsDefaultUserInfoKey: true]
            )
            XCTAssertEqual(decision, LaunchStartupDecision(silentReason: .cliArgument))
            XCTAssertTrue(decision.shouldStaySilent)
        }
    }

    func testOpenDocumentAndURLAppleEventsStaySilent() {
        let odoc = NSAppleEventDescriptor(
            eventClass: AEEventClass(kCoreEventClass),
            eventID: AEEventID(kAEOpenDocuments),
            targetDescriptor: nil,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        let odocDecision = LaunchStartupPolicy.evaluate(
            arguments: ["/Applications/LaunchPad.app/Contents/MacOS/LaunchOS"],
            currentAppleEvent: odoc,
            notificationUserInfo: nil
        )
        XCTAssertEqual(odocDecision, LaunchStartupDecision(silentReason: .openDocumentOrURLAppleEvent))
        XCTAssertTrue(odocDecision.shouldStaySilent)

        let gurl = NSAppleEventDescriptor(
            eventClass: AEEventClass(kInternetEventClass),
            eventID: AEEventID(kAEGetURL),
            targetDescriptor: nil,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        let gurlDecision = LaunchStartupPolicy.evaluate(
            arguments: ["/Applications/LaunchPad.app/Contents/MacOS/LaunchOS"],
            currentAppleEvent: gurl,
            notificationUserInfo: nil
        )
        XCTAssertEqual(gurlDecision, LaunchStartupDecision(silentReason: .openDocumentOrURLAppleEvent))
        XCTAssertTrue(gurlDecision.shouldStaySilent)
    }
}
