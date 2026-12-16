#!/usr/bin/env python3
"""Run LaunchStartupPolicy regression tests with CommandLineTools swiftc."""
from pathlib import Path
import re
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
out = Path(tempfile.mkdtemp(prefix="launchos-startup-policy-"))

shim = """import Foundation
import AppKit
import Carbon
class XCTestCase {}
func XCTAssertEqual<T: Equatable>(_ a: T, _ b: T) { precondition(a == b, "Values differ: \\(a) != \\(b)") }
func XCTAssertTrue(_ value: Bool) { precondition(value, "Expected true") }
func XCTAssertFalse(_ value: Bool) { precondition(!value, "Expected false") }
"""

test_src = (root / "Tests/LaunchOSTests/LaunchStartupPolicyTests.swift").read_text()
cleaned = (
    test_src
    .replace("import XCTest\n", "")
    .replace("import AppKit\n", "")
    .replace("import Carbon\n", "")
    .replace("@testable import LaunchOS\n", "")
)
methods = re.findall(r"func (test\w+)\(\)", cleaned)
runner = shim + cleaned + "\n@main struct Runner { static func main() {\n"
for m in methods:
    runner += f'    LaunchStartupPolicyTests().{m}()\n    print("PASS {m}")\n'
runner += "}}\n"

(out / "Runner.swift").write_text(runner)

cmd = [
    "swiftc",
    "-swift-version", "5",
    "-parse-as-library",
    "-module-cache-path", "/tmp/launchos-review-module-cache",
    str(root / "Sources/LaunchOS/LaunchStartupPolicy.swift"),
    str(out / "Runner.swift"),
    "-framework", "AppKit",
    "-framework", "Carbon",
    "-o", str(out / "run"),
]
subprocess.run(cmd, check=True)
subprocess.run([str(out / "run")], check=True)
print(f"{len(methods)} startup policy regression methods passed")
