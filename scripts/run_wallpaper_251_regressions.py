#!/usr/bin/env python3
"""Run LaunchOS 2.5.1 wallpaper pipeline & material table regression tests with CLT."""
from pathlib import Path
import re
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
out = Path(tempfile.mkdtemp(prefix="launchos-wallpaper-251-"))

shim = """import Foundation
import AppKit
import CoreGraphics
class XCTestCase {}
func XCTAssertEqual<T: Equatable>(_ a: T, _ b: T) { precondition(a == b, "Values differ: \\(a) != \\(b)") }
func XCTAssertTrue(_ value: Bool) { precondition(value, "Expected true") }
func XCTAssertFalse(_ value: Bool) { precondition(!value, "Expected false") }
"""

test_src = (root / "Tests/LaunchOSTests/WallpaperPipeline251Tests.swift").read_text()
cleaned = (
    test_src
    .replace("import XCTest\n", "")
    .replace("@testable import LaunchOS\n", "")
)
methods = re.findall(r"func (test\w+)\(\)", cleaned)
runner = shim + cleaned + "\n@main struct Runner { static func main() {\n"
for m in methods:
    runner += f'    WallpaperPipeline251Tests().{m}()\n    print("PASS {m}")\n'
runner += "}}\n"

(out / "Runner.swift").write_text(runner)

src_files = [
    str(p) for p in sorted((root / "Sources/LaunchOS").glob("*.swift"))
    if p.name != "main.swift"
]

cmd = [
    "swiftc",
    "-swift-version", "5",
    "-parse-as-library",
    "-module-cache-path", "/tmp/launchos-review-module-cache",
    *src_files,
    str(out / "Runner.swift"),
    "-framework", "AppKit",
    "-framework", "SwiftUI",
    "-framework", "Combine",
    "-framework", "CoreData",
    "-framework", "Carbon",
    "-framework", "QuartzCore",
    "-framework", "ServiceManagement",
    "-framework", "UniformTypeIdentifiers",
    "-lsqlite3",
    "-o", str(out / "run"),
]
subprocess.run(cmd, check=True)
subprocess.run([str(out / "run")], check=True)
print(f"{len(methods)} wallpaper 2.5.1 regression methods passed")
