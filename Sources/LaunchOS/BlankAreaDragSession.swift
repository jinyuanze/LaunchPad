import Foundation
import CoreGraphics

/// LaunchOS 2.4.1 (505), arm64: 0x100138e94 / 0x100139188 / 0x100137194.
/// Vertical locking and maximum-travel tap suppression are replica safeguards.
struct BlankAreaDragSession {
    enum Mode { case pending, paging, marquee, ignored }
    private(set) var mode: Mode = .pending
    private(set) var maximumDistance: CGFloat = 0
    let initialPage: Int
    let pageCount: Int
    let width: CGFloat
    let allowsPaging: Bool
    let selects: Bool

    mutating func update(_ translation: CGSize) {
        maximumDistance = max(maximumDistance, hypot(translation.width, translation.height))
        guard mode == .pending, maximumDistance >= 4 else { return }
        if selects {
            mode = .marquee
        } else if allowsPaging && abs(translation.width) > abs(translation.height) {
            mode = .paging
        } else {
            mode = .ignored
        }
    }

    var isTap: Bool { mode == .pending && maximumDistance < 4 }

    func offset(for translation: CGFloat) -> CGFloat {
        guard mode == .paging else { return 0 }
        let bounded = min(max(translation, -width), width)
        let atEdge = (initialPage == 0 && bounded > 0) || (initialPage >= pageCount - 1 && bounded < 0)
        guard atEdge else { return bounded }
        let limit = min(72, max(48, width * 0.08))
        let excess = max(0, abs(bounded) - limit)
        let magnitude = min(abs(bounded), limit) + excess * 180 / (excess + 180)
        return bounded < 0 ? -magnitude : magnitude
    }

    func targetPage(translation: CGFloat) -> Int {
        guard mode == .paging else { return initialPage }
        // Original mouse release uses distance, without inertial prediction.
        let delta = translation < -50 ? 1 : (translation > 50 ? -1 : 0)
        return min(max(0, initialPage + delta), max(0, pageCount - 1))
    }
}
