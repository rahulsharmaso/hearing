import SwiftUI

enum Theme {
    /// Mint: the colour of the cleaned voice.
    static let accent = Color(red: 0.37, green: 0.90, blue: 0.78)
    static let accentDeep = Color(red: 0.18, green: 0.62, blue: 0.58)
    static let background = LinearGradient(
        colors: [Color(red: 0.05, green: 0.06, blue: 0.08), Color(red: 0.09, green: 0.11, blue: 0.14)],
        startPoint: .top, endPoint: .bottom)
    static let surface = Color.white.opacity(0.06)
    static let hairline = Color.white.opacity(0.08)

    static func rounded(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .rounded)
    }
}
