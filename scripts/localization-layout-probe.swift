import AppKit
import SwiftUI
import Foundation

// Independent, static presentation fixture. No CloudDrive modules, vault, store, preferences,
// NSApplication.run(), windows, or external network. The local language files are read-only.
struct Input: Codable {
    let root: String
    let locales: [String]
    let settings: [String]
    let sidebar: [String]
    let heading: [String]
    let tiles: [String]
}
struct CaseResult: Codable {
    let locale: String
    let key: String
    let category: String
    let containerWidth: Int
    let availableWidth: Double
    let idealWidth: Double
    let oldHeight: Double
    let wrappedHeight: Double
    let wrappedContentWidth: Double
    let oldWouldTruncate: Bool
    let wrappedWouldOverflow: Bool
}
struct RTLResult: Codable {
    let locale: String
    let expectedRTL: Bool
    let measuredLeadingRedOnRight: Bool
    let passed: Bool
}
struct Report: Codable {
    let locales: Int
    let measurements: [CaseResult]
    let rtl: [RTLResult]
}
final class Measurements: @unchecked Sendable {
    var value: CGSize = .zero
}
// Read actual SwiftUI Text subview's sizeThatFits under the requested width.
// Unlike a fixed-width outer frame, this detects cases where the content itself
// returns a width greater than the proposed available width.
struct TextMeasureLayout: Layout {
    let width: CGFloat?
    let result: Measurements
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let size = subviews.first?.sizeThatFits(.init(width: width, height: nil)) ?? .zero
        result.value = size
        return size
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: .init(width: width, height: nil))
    }
}

@MainActor
func measure(_ value: String, font: Font, width: CGFloat?, oneLine: Bool, rtl: Bool, locale: String) -> CGSize {
    let result = Measurements()
    let content = TextMeasureLayout(width: width, result: result) {
        Text(verbatim: value)
            .font(font)
            .lineLimit(oneLine ? 1 : nil)
            .fixedSize(horizontal: width == nil, vertical: true)
            .accessibilityLabel(Text(verbatim: value))
    }
    .environment(\.locale, Locale(identifier: locale))
    .environment(\.layoutDirection, rtl ? .rightToLeft : .leftToRight)
    let host = NSHostingView(rootView: content)
    _ = host.fittingSize
    return result.value
}
@MainActor
func mirrored(_ locale: String, rtl: Bool) -> RTLResult {
    let view = HStack(spacing: 0) {
        Color.red.frame(width: 40, height: 20)
        Color.blue.frame(width: 40, height: 20)
    }
    .environment(\.locale, Locale(identifier: locale))
    .environment(\.layoutDirection, rtl ? .rightToLeft : .leftToRight)
    let renderer = ImageRenderer(content: view)
    renderer.scale = 1
    renderer.proposedSize = .init(width: 80, height: 20)
    guard let cg = renderer.cgImage else {
        return RTLResult(locale: locale, expectedRTL: rtl, measuredLeadingRedOnRight: false, passed: false)
    }
    let bitmap = NSBitmapImageRep(cgImage: cg)
    let right = bitmap.colorAt(x: 60, y: 10)?.usingColorSpace(.deviceRGB)
    let left = bitmap.colorAt(x: 20, y: 10)?.usingColorSpace(.deviceRGB)
    let rightRed = (right?.redComponent ?? 0) > 0.7 && (right?.blueComponent ?? 1) < 0.3
    let leftRed = (left?.redComponent ?? 0) > 0.7 && (left?.blueComponent ?? 1) < 0.3
    let rightBlue = (right?.blueComponent ?? 0) > 0.7 && (right?.redComponent ?? 1) < 0.3
    let leftBlue = (left?.blueComponent ?? 0) > 0.7 && (left?.redComponent ?? 1) < 0.3
    return RTLResult(locale: locale, expectedRTL: rtl, measuredLeadingRedOnRight: rightRed,
                     passed: rtl ? (rightRed && leftBlue) : (leftRed && rightBlue))
}
@main struct Main {
    @MainActor
    static func main() throws {
        guard CommandLine.arguments.count == 3 else {
            throw NSError(domain: "LayoutProbe", code: 1, userInfo: [NSLocalizedDescriptionKey: "usage: layout-probe input.json report.json"])
        }
        let input = try JSONDecoder().decode(Input.self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
        precondition(input.locales.count == 82)
        var cases = [CaseResult]()
        var mirrors = [RTLResult]()
        let rtlLanguages: Set<String> = ["ar", "fa", "he", "ur"]
        for locale in input.locales {
            autoreleasepool {
                let rtl = rtlLanguages.contains(locale.split(separator: "-").first.map(String.init) ?? locale)
                let resource = URL(fileURLWithPath: input.root).appendingPathComponent("\(locale).lproj/Localizable.strings")
                guard let dict = NSDictionary(contentsOf: resource) as? [String:String] else {
                    fatalError("Cannot read static resource \(resource)")
                }
                @MainActor func test(_ category: String, keys: [String], total: Int, budget: CGFloat, font: Font) {
                    for key in keys {
                        guard let raw = dict[key] else { fatalError("Missing \(locale): \(key)") }
                        // Fixed synthetic sample only; no personal filenames or mount data.
                        let value = raw.replacingOccurrences(of: "%1$@", with: "999")
                            .replacingOccurrences(of: "%2$@", with: "9999")
                            .replacingOccurrences(of: "%@", with: "999")
                            .replacingOccurrences(of: "%d", with: "999")
                        let ideal = measure(value, font: font, width: nil, oneLine: true, rtl: rtl, locale: locale)
                        let old = measure(value, font: font, width: budget, oneLine: true, rtl: rtl, locale: locale)
                        let wrapped = measure(value, font: font, width: budget, oneLine: false, rtl: rtl, locale: locale)
                        precondition(ideal.width > 0 && wrapped.height > 0 && old.height > 0, "No measured Text layout")
                        cases.append(.init(locale: locale, key: key, category: category, containerWidth: total,
                                           availableWidth: budget, idealWidth: ideal.width, oldHeight: old.height,
                                           wrappedHeight: wrapped.height, wrappedContentWidth: wrapped.width,
                                           oldWouldTruncate: ideal.width > budget + 0.5,
                                           wrappedWouldOverflow: wrapped.width > budget + 0.5))
                    }
                }
                let settingsTitles = input.settings.map { dict[$0]! }
                let measuredWidth = LocalizedLayoutMetrics.settingsSidebarWidth(settingsTitles)
                precondition((LocalizedLayoutMetrics.settingsSidebarMinimum...LocalizedLayoutMetrics.settingsSidebarMaximum).contains(measuredWidth))
                test("settings-sidebar", keys: input.settings, total: Int(measuredWidth),
                     budget: measuredWidth - LocalizedLayoutMetrics.settingsSidebarChrome, font: .callout.weight(.semibold))
                // Sidebar row: 2x (6+10) outer/inner horizontal padding, leading icon
                // 18, three sibling gaps 8 each, spacer minimum 4, rounded badge
                // width measured conservatively as 42 (three-digit label plus padding).
                for sidebarWidth in [188, 208, 250] {
                    test("sidebar-row", keys: input.sidebar, total: sidebarWidth,
                         budget: CGFloat(sidebarWidth - 32 - 18 - 24 - 4 - 42), font: .system(size: 12, weight: .semibold))
                }
                // Count tile: 20 padding, icon 18, gaps 16, minimum spacer 2,
                // three-digit count 30. Conservative fixture, not full production composition.
                for tileWidth in [130, 180, 240] {
                    test("transfer-tile", keys: input.tiles, total: tileWidth,
                         budget: CGFloat(tileWidth - 20 - 18 - 16 - 2 - 30), font: .callout.weight(.semibold))
                }
                for width in [160, 240, 360] {
                    test("transfer-heading", keys: input.heading, total: width,
                         budget: CGFloat(width - 32), font: .caption)
                }
                mirrors.append(mirrored(locale, rtl: rtl))
            }
        }
        let report = Report(locales: input.locales.count, measurements: cases, rtl: mirrors)
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(report).write(to: URL(fileURLWithPath: CommandLine.arguments[2]))
        let trunc = cases.filter(\.oldWouldTruncate).count
        let overflow = cases.filter(\.wrappedWouldOverflow).count
        print("locales=\(input.locales.count) measurements=\(cases.count) old-truncation-risk=\(trunc) wrapped-width-overflow=\(overflow) rtl=\(mirrors.filter(\.passed).count)/\(mirrors.count)")
        if overflow > 0 || mirrors.contains(where: { !$0.passed }) { exit(2) }
    }
}
