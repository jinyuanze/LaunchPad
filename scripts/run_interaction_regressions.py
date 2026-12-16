#!/usr/bin/env python3
"""Run interaction state tests with CLT, without launching apps or deleting files."""
from pathlib import Path
import re
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
out = Path(tempfile.mkdtemp(prefix="launchos-interaction-"))
shim = """import Foundation
class XCTestCase {}
func XCTAssertEqual<T: Equatable>(_ a: T, _ b: T) { precondition(a == b, "Values differ") }
func XCTAssertTrue(_ value: Bool) { precondition(value) }
func XCTAssertFalse(_ value: Bool) { precondition(!value) }
"""
source = shim
calls = []
for cls in ["BlankAreaDragSessionTests", "PressActivationStateTests", "BlankAreaPointerSurfaceTests"]:
    part = (root / f"Tests/LaunchOSTests/{cls}.swift").read_text()
    source += part.replace("import XCTest", "").replace("@testable import LaunchOS", "")
    for name in re.findall(r"func (test\w+)\(\)", part):
        calls.append(f'{cls}().{name}(); print("PASS {name}")')
source += "\n@main struct Runner { static func main() {\n" + "\n".join(calls) + "\n}}"
(out / "Tests.swift").write_text(source)
command = ["swiftc", "-swift-version", "5", "-parse-as-library", "-module-cache-path", "/tmp/launchos-review-module-cache"]
command += [str(root / f"Sources/LaunchOS/{name}.swift") for name in ["BlankAreaDragSession", "PressActivationState", "BlankAreaPointerSurface"]]
command += [str(out / "Tests.swift"), "-o", str(out / "run")]
subprocess.run(command, check=True)
subprocess.run([str(out / "run")], check=True)
print(f"{len(calls)} interaction regression methods passed")
