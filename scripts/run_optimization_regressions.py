#!/usr/bin/env python3
"""CLT fallback: compile production helpers with test-derived assertions, no app launch."""
from pathlib import Path
import re
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
out = Path(tempfile.mkdtemp(prefix='launchos-optimization-'))
source = (root / 'Tests/LaunchOSTests/OptimizationRegressionTests.swift').read_text()
source = source.replace('import XCTest', '').replace('@testable import LaunchOS', '')
shim = '''import Foundation
class XCTestCase {}
func XCTAssertEqual<T: Equatable>(_ a: @autoclosure () throws -> T, _ b: @autoclosure () throws -> T) {
    do { precondition(try a() == b(), "Values differ") } catch { fatalError("Unexpected error: \\(error)") }
}
func XCTAssertTrue(_ value: @autoclosure () -> Bool) { precondition(value()) }
func XCTAssertThrowsError<T>(_ value: @autoclosure () throws -> T) {
    do { _ = try value() } catch { return }; fatalError("Expected error")
}
'''
# precondition's autoclosure cannot throw, evaluate values first.
shim = shim.replace('precondition(try a() == b(), "Values differ")', 'let lhs = try a(); let rhs = try b(); precondition(lhs == rhs, "Values differ")')
calls = []
for name, sig in re.findall(r'func (test\w+)\(\)([^\{]*)\{', source):
    calls.append(('try ' if 'throws' in sig else '') + ('await ' if 'async' in sig else '') + f'tests.{name}(); print("PASS {name}")')
runner = '\n@main struct Runner { @MainActor static func main() async throws { let tests = OptimizationRegressionTests();\n' + '\n'.join(calls) + '\n}}'
(out / 'Tests.swift').write_text(shim + source + runner)
state = (root / 'Sources/LaunchOS/AppState.swift').read_text()
(out / 'BrowsingStyle.swift').write_text(state[state.index('public enum BrowsingStyle:'):state.index('public enum DisplayMode:')])
names = ['Persistence', 'AppSearchIndex', 'SearchQueryScheduler', 'BackupCodec', 'BackupValidation',
         'OriginalDatabaseImporter', 'LayoutStore', 'BackgroundImportJob', 'ReversibleSession']
cmd = ['swiftc', '-swift-version', '5', '-parse-as-library', '-module-cache-path', '/tmp/launchos-review-module-cache']
cmd += [str(root / f'Sources/LaunchOS/{n}.swift') for n in names]
cmd += [str(out / 'BrowsingStyle.swift'), str(out / 'Tests.swift'), '-o', str(out / 'run'), '-lsqlite3']
subprocess.run(cmd, cwd=root, check=True)
subprocess.run([str(out / 'run')], check=True)
print(f'{len(calls)} regression methods passed; harness: {out}')
