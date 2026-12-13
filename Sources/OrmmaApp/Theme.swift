import AppKit
import SwiftUI

enum OrmmaTheme {
    private static func dynamicColor(light: NSColor, dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let match = appearance.bestMatch(from: [.darkAqua, .aqua])
            return match == .darkAqua ? dark : light
        })
    }

    static let canvasBackground = dynamicColor(
        light: NSColor(calibratedRed: 0.984, green: 0.980, blue: 0.968, alpha: 1.0), // #FBF9F7 warm paper
        dark: NSColor(calibratedRed: 0.086, green: 0.086, blue: 0.094, alpha: 1.0)   // #161618 calm charcoal
    )

    static let cardBackground = dynamicColor(
        light: NSColor(calibratedRed: 1.0, green: 0.998, blue: 0.995, alpha: 1.0),
        dark: NSColor(calibratedRed: 0.125, green: 0.125, blue: 0.136, alpha: 1.0)
    )

    static let subtleSurface = dynamicColor(
        light: NSColor(calibratedRed: 0.945, green: 0.935, blue: 0.912, alpha: 1.0),
        dark: NSColor(calibratedRed: 0.165, green: 0.165, blue: 0.180, alpha: 1.0)
    )

    static let hairline = dynamicColor(
        light: NSColor(calibratedRed: 0.875, green: 0.858, blue: 0.825, alpha: 1.0),
        dark: NSColor(calibratedRed: 0.235, green: 0.235, blue: 0.255, alpha: 1.0)
    )

    // WCAG AA >= 4.5:1 against canvas & subtle surfaces in both light and dark modes.
    static let accent = dynamicColor(
        light: NSColor(calibratedRed: 0.615, green: 0.325, blue: 0.075, alpha: 1.0), // Rich ochre (~5.5:1 on paper)
        dark: NSColor(calibratedRed: 0.902, green: 0.640, blue: 0.340, alpha: 1.0)   // Warm amber (~7.2:1 on charcoal)
    )

    /// High-contrast text/icon color placed ON solid `accent` fills (white on ochre in light, dark ink on amber in dark).
    static let accentForeground = dynamicColor(
        light: NSColor(calibratedRed: 1.0, green: 1.0, blue: 1.0, alpha: 1.0),
        dark: NSColor(calibratedRed: 0.095, green: 0.082, blue: 0.068, alpha: 1.0)
    )

    static let accentSoft = dynamicColor(
        light: NSColor(calibratedRed: 0.615, green: 0.325, blue: 0.075, alpha: 0.11),
        dark: NSColor(calibratedRed: 0.902, green: 0.640, blue: 0.340, alpha: 0.18)
    )

    static let highlightWash = dynamicColor(
        light: NSColor(calibratedRed: 0.985, green: 0.875, blue: 0.560, alpha: 0.52),
        dark: NSColor(calibratedRed: 0.902, green: 0.640, blue: 0.340, alpha: 0.30)
    )

    static let inkPrimary = dynamicColor(
        light: NSColor(calibratedRed: 0.110, green: 0.102, blue: 0.090, alpha: 1.0),
        dark: NSColor(calibratedRed: 0.955, green: 0.948, blue: 0.932, alpha: 1.0)
    )

    static let inkSecondary = dynamicColor(
        light: NSColor(calibratedRed: 0.340, green: 0.320, blue: 0.292, alpha: 1.0),
        dark: NSColor(calibratedRed: 0.725, green: 0.708, blue: 0.678, alpha: 1.0)
    )

    /// Darkened in light mode / lightened in dark mode to meet WCAG AA >= 4.5:1 for small text.
    static let inkTertiary = dynamicColor(
        light: NSColor(calibratedRed: 0.420, green: 0.400, blue: 0.370, alpha: 1.0),
        dark: NSColor(calibratedRed: 0.635, green: 0.618, blue: 0.590, alpha: 1.0)
    )

    static let trustGreen = dynamicColor(
        light: NSColor(calibratedRed: 0.115, green: 0.425, blue: 0.260, alpha: 1.0),
        dark: NSColor(calibratedRed: 0.400, green: 0.790, blue: 0.585, alpha: 1.0)
    )

    static let trustGreenSoft = dynamicColor(
        light: NSColor(calibratedRed: 0.115, green: 0.425, blue: 0.260, alpha: 0.11),
        dark: NSColor(calibratedRed: 0.400, green: 0.790, blue: 0.585, alpha: 0.16)
    )

    static let errorInk = dynamicColor(
        light: NSColor(calibratedRed: 0.680, green: 0.180, blue: 0.145, alpha: 1.0),
        dark: NSColor(calibratedRed: 0.960, green: 0.490, blue: 0.440, alpha: 1.0)
    )

    static let errorSoft = dynamicColor(
        light: NSColor(calibratedRed: 0.680, green: 0.180, blue: 0.145, alpha: 0.10),
        dark: NSColor(calibratedRed: 0.960, green: 0.490, blue: 0.440, alpha: 0.16)
    )

    // Consolidated semantic typography (respects macOS system text size)
    static let questionHeadingFont = Font.title2.weight(.semibold)
    static let answerProseFont = Font.system(.body, design: .serif)
    static let quoteProseFont = Font.system(.callout, design: .serif)
    static let readerProseFont = Font.system(.callout, design: .serif)
    /// System UI font with tabular digits for locators, dates, counts, and file paths.
    static let metaLabelFont = Font.caption.monospacedDigit().weight(.medium)
    /// Monospace strictly for code/JSON snippets and license keys.
    static let monoCodeFont = Font.system(.caption, design: .monospaced)
    static let monoLabelFont = Font.caption.monospacedDigit().weight(.medium)
}

/// Minimalist Ormma brand emblem: three balanced stacked memory stones / sheets.
struct OrmmaMarkView: View {
    var size: CGFloat = 24

    var body: some View {
        Canvas { ctx, canvasSize in
            let w = canvasSize.width
            let h = canvasSize.height
            let tint = OrmmaTheme.accent

            let bottomRect = CGRect(x: w * 0.12, y: h * 0.66, width: w * 0.76, height: h * 0.22)
            ctx.fill(Path(roundedRect: bottomRect, cornerRadius: h * 0.11), with: .color(tint.opacity(0.32)))

            let midRect = CGRect(x: w * 0.21, y: h * 0.39, width: w * 0.58, height: h * 0.21)
            ctx.fill(Path(roundedRect: midRect, cornerRadius: h * 0.105), with: .color(tint.opacity(0.62)))

            let topRect = CGRect(x: w * 0.32, y: h * 0.13, width: w * 0.36, height: h * 0.20)
            ctx.fill(Path(roundedRect: topRect, cornerRadius: h * 0.10), with: .color(tint))
        }
        .frame(width: size, height: size)
        .accessibilityLabel("Ormma")
    }
}
