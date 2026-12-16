import XCTest
import AppKit
import CoreGraphics
@testable import LaunchOS

final class WallpaperPipeline251Tests: XCTestCase {
    func testDownsamplePlanMatches251Thresholds() {
        // Default radius 30 on 2x Retina (3024px / 1512pt): 30 * (1/3) = 10 >= 4 -> scale = (1/3)/2 = 1/6, sigma = 10
        let p30 = WallpaperPipeline251.computeDownsamplePlan(
            imageWidth: 3024,
            imageHeight: 1964,
            isBlur: true,
            blurRadius: 30.0,
            screenPointsWidth: 1512.0
        )
        XCTAssertEqual(p30.effectiveRadius, 30.0)
        XCTAssertEqual(p30.pixelPerPoint, 2.0)
        XCTAssertTrue(abs(p30.downsampleScale - (1.0 / 6.0)) < 1e-9)
        XCTAssertEqual(p30.targetWidth, 504.0)
        XCTAssertEqual(p30.targetHeight, 327.0)
        XCTAssertTrue(abs(p30.sigma - 10.0) < 1e-9)

        // Radius 10 on 2x Retina: 10*(1/3)=3.33 < 4, 10*0.5=5.0 >= 4 -> scale = 0.5/2 = 0.25, sigma = 5.0
        let p10 = WallpaperPipeline251.computeDownsamplePlan(
            imageWidth: 3024,
            imageHeight: 1964,
            isBlur: true,
            blurRadius: 10.0,
            screenPointsWidth: 1512.0
        )
        XCTAssertEqual(p10.downsampleScale, 0.25)
        XCTAssertEqual(p10.targetWidth, 756.0)
        XCTAssertEqual(p10.sigma, 5.0)

        // Radius 7 on 2x Retina: 7*0.5=3.5 < 4, 7*(2/3)=4.666 >= 4 -> scale = (2/3)/2 = 1/3
        let p7 = WallpaperPipeline251.computeDownsamplePlan(
            imageWidth: 3000,
            imageHeight: 1800,
            isBlur: true,
            blurRadius: 7.0,
            screenPointsWidth: 1500.0
        )
        XCTAssertTrue(abs(p7.downsampleScale - (1.0 / 3.0)) < 1e-9)
        XCTAssertEqual(p7.targetWidth, 1000.0)

        // Unblurred (`isBlur == false`): effectiveRadius = 0, downsampleScale = 1.0, sigma = 0
        let unblurred = WallpaperPipeline251.computeDownsamplePlan(
            imageWidth: 3024,
            imageHeight: 1964,
            isBlur: false,
            blurRadius: 30.0,
            screenPointsWidth: 1512.0
        )
        XCTAssertEqual(unblurred.effectiveRadius, 0.0)
        XCTAssertEqual(unblurred.downsampleScale, 1.0)
        XCTAssertEqual(unblurred.targetWidth, 3024.0)
        XCTAssertEqual(unblurred.targetHeight, 1964.0)
        XCTAssertEqual(unblurred.sigma, 0.0)
    }

    func testWindowScoringMatches251Formula() {
        let screenBounds = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let fullBounds = screenBounds.dictionaryRepresentation
        let smallBounds = CGRect(x: 0, y: 0, width: 1360, height: 982).dictionaryRepresentation // 0.89947 <= 0.9

        let windows: [[String: Any]] = [
            // Fullscreen app/panel window without Wallpaper prefix or negative layer -> score = 1.0
            [
                kCGWindowNumber as String: UInt32(101),
                kCGWindowBounds as String: fullBounds,
                kCGWindowName as String: "LaunchOS",
                kCGWindowLayer as String: 27
            ],
            // Window below 0.90 coverage threshold -> ignored even with Wallpaper name & negative layer
            [
                kCGWindowNumber as String: UInt32(102),
                kCGWindowBounds as String: smallBounds,
                kCGWindowName as String: "Wallpaper-Small",
                kCGWindowLayer as String: -2147483623
            ],
            // macOS Wallpaper window -> score = 1.0 + 2.0 + 1.0 = 4.0
            [
                kCGWindowNumber as String: UInt32(103),
                kCGWindowBounds as String: fullBounds,
                kCGWindowName as String: "Wallpaper-Main",
                kCGWindowLayer as String: -2147483623
            ],
            // Equal-score tie -> first max (103) must win (`<=` at 0x100032eb8)
            [
                kCGWindowNumber as String: UInt32(104),
                kCGWindowBounds as String: fullBounds,
                kCGWindowName as String: "Wallpaper-Second",
                kCGWindowLayer as String: -2147483623
            ]
        ]

        let selected = WallpaperPipeline251.selectBestWallpaperWindowID(from: windows, screenBounds: screenBounds)
        XCTAssertEqual(selected, 103)
    }

    func testCoreImageBlurAndColorMatrixDimensionsAndBrightness() {
        let width = 240
        let height = 160
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            preconditionFailure("Failed to create synthetic CGContext")
        }
        ctx.setFillColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let inputImage = ctx.makeImage() else {
            preconditionFailure("Failed to create synthetic CGImage")
        }

        // Blurred at radius 30 on 2x (240px / 120pt) -> 1/6 scale = 40x27, matrix brightness 0.7 (255 * 0.7 ≈ 178..179)
        let blurred = WallpaperPipeline251.processWallpaperImage(
            inputImage,
            isBlur: true,
            blurRadius: 30.0,
            screenPointsWidth: 120.0
        )
        XCTAssertEqual(blurred.width, 40)
        XCTAssertEqual(blurred.height, 27)
        let blurredSample = sampleCenterPixelR(blurred)
        XCTAssertTrue((175...182).contains(Int(blurredSample)))

        // Unblurred -> 1.0 scale = 240x160, matrix brightness 0.8 (255 * 0.8 = 204)
        let unblurred = WallpaperPipeline251.processWallpaperImage(
            inputImage,
            isBlur: false,
            blurRadius: 0.0,
            screenPointsWidth: 120.0
        )
        XCTAssertEqual(unblurred.width, 240)
        XCTAssertEqual(unblurred.height, 160)
        let unblurredSample = sampleCenterPixelR(unblurred)
        XCTAssertTrue((201...207).contains(Int(unblurredSample)))
    }

    func testGlassMaterialTableMatches251Lookup() {
        // DAT_10028a610 = [13 (.hudWindow), 15 (.fullScreenUI), 6 (.popover), 5 (.menu), 21 (.underWindowBackground)]
        let materials = GlassMaterialLevel.allCases.map { $0.nsMaterial.rawValue }
        XCTAssertEqual(materials, [13, 15, 6, 5, 21])
    }

    private func sampleCenterPixelR(_ image: CGImage) -> UInt8 {
        var pixel = [UInt8](repeating: 0, count: 4)
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: &pixel,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return 0
        }
        ctx.draw(
            image,
            in: CGRect(
                x: -CGFloat(image.width / 2),
                y: -CGFloat(image.height / 2),
                width: CGFloat(image.width),
                height: CGFloat(image.height)
            )
        )
        return pixel[0]
    }
}
