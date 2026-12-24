import AppKit

/// Use actual system font advances for locale-sensitive settings navigation.
/// Cap horizontal space to keep the detail pane usable; rows wrap vertically.
enum LocalizedLayoutMetrics {
    static let settingsSidebarMinimum: CGFloat = 142
    static let settingsSidebarMaximum: CGFloat = 220
    static let settingsSidebarChrome: CGFloat = 76

    static func settingsSidebarWidth(_ titles: [String]) -> CGFloat {
        let font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        let widest = titles.map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
        return min(settingsSidebarMaximum, max(settingsSidebarMinimum, ceil(widest + settingsSidebarChrome)))
    }
}
