import UIKit

enum Metrics {
    static let saveWidth: CGFloat = 120
    static let saveHeight: CGFloat = 44
    static let saveFullWidth = false
    static let tileHeight: CGFloat = 96
    static let gap: CGFloat = 8
}

extension UIColor {
    convenience init(hex: UInt32) {
        self.init(
            red: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: 1
        )
    }
}
