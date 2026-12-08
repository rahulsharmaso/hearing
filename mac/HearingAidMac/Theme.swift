import SwiftUI

/// Monochrome, hairline, type-led: black canvas, white ink, one grey scale.
enum Theme {
    static let canvas = Color.black
    static let surface = Color(white: 0.04)
    static let raised = Color(white: 0.12)
    static let border = Color(white: 0.15)
    static let ink = Color(white: 0.93)
    static let muted = Color(white: 0.63)
    static let faint = Color(white: 0.40)
    static let warning = Color(red: 0.96, green: 0.65, blue: 0.14)

    static func sans(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight)
    }

    static func mono(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }
}
