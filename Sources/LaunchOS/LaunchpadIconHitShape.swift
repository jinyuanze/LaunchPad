import SwiftUI

/// Keep labels and cell padding available to the background mouse gesture.
/// The 82% inset follows the visible icon body, not the image's transparent border.
struct LaunchpadIconHitShape: Shape {
    var iconDimension: CGFloat
    var includesDeleteButton = false
    var isRenaming = false

    func path(in rect: CGRect) -> Path {
        if isRenaming { return Path(rect) }
        let side = iconDimension * 0.82
        let icon = CGRect(x: rect.midX - side / 2,
                          y: rect.minY + (iconDimension - side) / 2,
                          width: side, height: side)
        var path = Path(roundedRect: icon, cornerRadius: side * 0.2)
        if includesDeleteButton {
            let size = min(24, max(12, floor(iconDimension * 0.24)))
            path.addEllipse(in: CGRect(x: rect.midX - iconDimension / 2,
                                       y: rect.minY - size * 0.2,
                                       width: size, height: size))
        }
        return path
    }
}
