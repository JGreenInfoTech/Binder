import SwiftUI

/// Single source of visual tokens for BinderApp so restyling the UI later
/// only requires editing this file.
enum BinderTheme {
    // MARK: - Dimensions
    static let capturePanelWidth: CGFloat = 520
    static let capturePanelMinHeight: CGFloat = 290
    static let capturePanelMaxHeight: CGFloat = 460
    static let mainWindowMinWidth: CGFloat = 860
    static let mainWindowMinHeight: CGFloat = 560

    // MARK: - Spacing & Radii
    static let spacingXS: CGFloat = 4
    static let spacingSM: CGFloat = 8
    static let spacingMD: CGFloat = 12
    static let spacingLG: CGFloat = 16
    static let cornerRadiusSM: CGFloat = 6
    static let cornerRadiusMD: CGFloat = 10
    static let cornerRadiusLG: CGFloat = 14

    // MARK: - Typography
    static let titleFont: Font = .system(size: 14, weight: .semibold)
    static let bodyFont: Font = .system(size: 13)
    static let monoFont: Font = .system(size: 12, design: .monospaced)
    static let captionFont: Font = .system(size: 11)
    static let badgeFont: Font = .system(size: 11, weight: .medium, design: .monospaced)

    // MARK: - Colors
    static let accent: Color = .accentColor
    static let surfaceSecondary: Color = Color(nsColor: .controlBackgroundColor)
    static let surfaceBorder: Color = Color(nsColor: .separatorColor).opacity(0.6)
    static let textPrimary: Color = Color(nsColor: .labelColor)
    static let textSecondary: Color = Color(nsColor: .secondaryLabelColor)
    static let warningBackground: Color = Color.orange.opacity(0.14)
    static let warningBorder: Color = Color.orange.opacity(0.55)
    static let warningText: Color = Color.orange
    static let dangerBackground: Color = Color.red.opacity(0.16)
    static let dangerBorder: Color = Color.red.opacity(0.65)
    static let dangerText: Color = Color.red
}
