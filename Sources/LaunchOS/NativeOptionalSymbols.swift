import AppKit
import Darwin

/// Private APIs are optional. Keep successful library handles alive for the lifetime
/// of their function pointers; missing symbols fall back to public functionality.
enum NativeOptionalSymbols {
    private static let skyLight = dlopen(
        "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY | RTLD_LOCAL)
    private static let hiServices = dlopen(
        "/System/Library/Frameworks/ApplicationServices.framework/Frameworks/HIServices.framework/HIServices",
        RTLD_LAZY | RTLD_LOCAL)

    private static func symbol(_ name: String, library: UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer? {
        let defaultScope = UnsafeMutableRawPointer(bitPattern: -2) // Darwin RTLD_DEFAULT
        return dlsym(defaultScope, name) ?? library.flatMap { dlsym($0, name) }
    }

    typealias MainConnection = @convention(c) () -> UInt32
    typealias CaptureWindow = @convention(c) (UInt32, UnsafePointer<UInt32>, Int32, UInt32) -> Unmanaged<CFArray>?
    typealias DockNotification = @convention(c) (CFString, UnsafeMutableRawPointer?) -> Void

    static let mainConnection: MainConnection? = symbol("CGSMainConnectionID", library: skyLight)
        .map { unsafeBitCast($0, to: MainConnection.self) }
    static let captureWindow: CaptureWindow? = symbol("CGSHWCaptureWindowList", library: skyLight)
        .map { unsafeBitCast($0, to: CaptureWindow.self) }
    static let dockNotification: DockNotification? = symbol("CoreDockSendNotification", library: hiServices)
        .map { unsafeBitCast($0, to: DockNotification.self) }
}
