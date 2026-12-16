#!/usr/bin/env python3
"""Exercise the real SwiftUI wrappers across parent redraw and window reuse.
Uses synthetic state only; does not launch LaunchPad or read its database.
"""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
controller = (root / 'Sources/LaunchOS/LaunchpadWindowController.swift').read_text()
folder = controller.split('public struct OpenedFolderOverlayView: View {', 1)[1].split('public var body:', 1)[0]
assert '@InteractionState private var morphProgress' in folder
assert '@InteractionState private var folderName' in folder
assert '@InteractionState private var isEditingTitle' in folder
wrapper = (root / 'Sources/LaunchOS/AppState.swift').read_text().split('@propertyWrapper\npublic struct LocalState', 1)[1]
wrapper = '@propertyWrapper\npublic struct LocalState' + wrapper
alias = next(line for line in (root / 'Sources/LaunchOS/UninstallJiggleModifier.swift').read_text().splitlines()
             if line.startswith('typealias InteractionState'))
source = 'import AppKit\nimport SwiftUI\n' + wrapper + '\n' + alias + r'''
final class Driver: ObservableObject {
    @Published var revision = 0
    var oldValues: [Double] = []
    var fixedValues: [Double] = []
    var oldAppearances = 0
    var fixedAppearances = 0
}
struct OldFolder: View {
    let driver: Driver
    let revision: Int
    @LocalState var progress: Double = 0
    var body: some View {
        Text("old \(progress)")
            .onAppear { driver.oldAppearances += 1; progress = 1 }
            .onChange(of: revision) { _, _ in driver.oldValues.append(progress) }
    }
}
struct FixedFolder: View {
    let driver: Driver
    let revision: Int
    @InteractionState var progress: Double = 0
    var body: some View {
        Text("fixed \(progress)")
            .onAppear { driver.fixedAppearances += 1; progress = 1 }
            .onChange(of: revision) { _, _ in driver.fixedValues.append(progress) }
    }
}
struct Root: View {
    @ObservedObject var driver: Driver
    var body: some View {
        VStack {
            OldFolder(driver: driver, revision: driver.revision)
            FixedFolder(driver: driver, revision: driver.revision)
        }
    }
}
@main struct Runner {
    static func pump() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
    }
    static func main() {
        _ = NSApplication.shared
        let driver = Driver()
        let host = NSHostingView(rootView: Root(driver: driver))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.alphaValue = 0
        window.contentView = host
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        pump()
        for revision in 1...3 {
            window.orderOut(nil)
            pump()
            driver.revision = revision
            window.orderFront(nil)
            host.layoutSubtreeIfNeeded()
            pump()
        }
        window.orderOut(nil)
        print("old:", driver.oldValues, "fixed:", driver.fixedValues)
        print("appearances:", driver.oldAppearances, driver.fixedAppearances)
        precondition(driver.oldValues == [0, 0, 0], "Did not reproduce old state reset")
        precondition(driver.fixedValues == [1, 1, 1], "Folder state did not survive window reuse")
        precondition(driver.oldAppearances == 1 && driver.fixedAppearances == 1,
                     "Probe remounted; expected stable folder identity")
        print("PASS: old wrapper reproduces collapse; State preserves expanded progress over 3 hide/reveal cycles")
    }
}
'''
out = Path(tempfile.mkdtemp(prefix='launchos-folder-state-'))
(out / 'Probe.swift').write_text(source)
subprocess.run(['swiftc', '-swift-version', '5', '-parse-as-library',
                '-module-cache-path', '/tmp/launchos-review-module-cache',
                str(out / 'Probe.swift'), '-o', str(out / 'probe')], check=True)
subprocess.run([str(out / 'probe')], check=True)
