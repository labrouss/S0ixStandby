import AppKit
import SwiftUI

/// The few colors of our own, each with a light and a dark shade. Everything
/// else uses the system's semantic colors, so dark mode follows macOS.
enum Theme {
    private static func dynamic(_ light: (CGFloat, CGFloat, CGFloat),
                                _ dark: (CGFloat, CGFloat, CGFloat)) -> Color {
        Color(nsColor: NSColor(name: nil, dynamicProvider: { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .vibrantDark]) != nil
            let c = isDark ? dark : light
            return NSColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: 1)
        }))
    }

    static let good = dynamic((0.12, 0.54, 0.23), (0.35, 0.82, 0.47))
    static let warn = dynamic((0.70, 0.42, 0.00), (1.00, 0.74, 0.30))
    static let bad = dynamic((0.78, 0.16, 0.16), (1.00, 0.45, 0.45))
    static let s0i2 = dynamic((0.30, 0.68, 0.78), (0.50, 0.86, 0.94))   // distinct from s0i3 in dark mode too
    static let s0i3 = dynamic((0.12, 0.44, 0.82), (0.38, 0.64, 1.00))
    // History chart: power source
    static let onAC = s0i3
    static let onBattery = dynamic((0.80, 0.42, 0.06), (1.00, 0.62, 0.25))

    static func color(for level: SleepSummary.Level) -> Color {
        switch level {
        case .deep: return good
        case .pc10: return warn
        case .shallow: return bad
        case .none: return .secondary
        }
    }
}
