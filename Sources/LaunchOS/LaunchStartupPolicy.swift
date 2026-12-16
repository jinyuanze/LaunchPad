import Foundation
import AppKit

public enum LaunchSilentReason: String, Equatable {
    case cliArgument
    case loginItemAppleEvent
    case serviceItemAppleEvent
    case openDocumentOrURLAppleEvent
    case nonDefaultLaunch
}

public struct LaunchStartupDecision: Equatable {
    public let silentReason: LaunchSilentReason?

    public init(silentReason: LaunchSilentReason?) {
        self.silentReason = silentReason
    }

    public var shouldStaySilent: Bool {
        silentReason != nil
    }
}

/// Evaluates whether the app was auto-launched at login/system boot or otherwise should remain silent in background.
public enum LaunchStartupPolicy {
    public static let eventClassCore: AEEventClass = 0x61657674          // 'aevt' (kCoreEventClass)
    public static let eventClassInternet: AEEventClass = 0x4755524c      // 'GURL' (kInternetEventClass)
    public static let eventIDOpenApplication: AEEventID = 0x6f617070     // 'oapp' (kAEOpenApplication)
    public static let eventIDOpenDocuments: AEEventID = 0x6f646f63       // 'odoc' (kAEOpenDocuments)
    public static let keywordPropData: AEKeyword = 0x70726474            // 'prdt' (keyAEPropData)
    public static let enumLaunchedAsLogInItem: OSType = 0x6c676974       // 'lgit' (keyAELaunchedAsLogInItem)
    public static let enumLaunchedAsServiceItem: OSType = 0x73766974     // 'svit' (keyAELaunchedAsServiceItem)

    public static let silentArguments: Set<String> = [
        "--login",
        "--login-item",
        "--background",
        "-background",
        "--hidden",
        "-hidden",
    ]

    public static func evaluate(
        arguments: [String] = CommandLine.arguments,
        currentAppleEvent: NSAppleEventDescriptor? = NSAppleEventManager.shared().currentAppleEvent,
        notificationUserInfo: [AnyHashable: Any]? = nil
    ) -> LaunchStartupDecision {
        // 1. Check command line arguments passed by system or launch agents
        if arguments.contains(where: { silentArguments.contains($0) }) {
            return LaunchStartupDecision(silentReason: .cliArgument)
        }

        // 2. Check AppleEvent open-application property data (matches macOS loginwindow / original LaunchOS)
        if let event = currentAppleEvent {
            if event.eventID == eventIDOpenApplication {
                if let propData = event.paramDescriptor(forKeyword: keywordPropData) {
                    let enumCode = propData.enumCodeValue
                    if enumCode == enumLaunchedAsLogInItem {
                        return LaunchStartupDecision(silentReason: .loginItemAppleEvent)
                    }
                    if enumCode == enumLaunchedAsServiceItem {
                        return LaunchStartupDecision(silentReason: .serviceItemAppleEvent)
                    }
                }
            } else if event.eventID == eventIDOpenDocuments || event.eventClass == eventClassInternet {
                return LaunchStartupDecision(silentReason: .openDocumentOrURLAppleEvent)
            }
        }

        // 3. Check AppKit default-launch flag (false for state restoration / non-default background launches)
        if let isDefault = (notificationUserInfo?[NSApplication.launchIsDefaultUserInfoKey] as? NSNumber)?.boolValue,
           !isDefault {
            return LaunchStartupDecision(silentReason: .nonDefaultLaunch)
        }

        return LaunchStartupDecision(silentReason: nil)
    }
}
