import AppKit
import SwiftUI
import Foundation

struct Input: Codable { let root: String; let locales: [String] }
struct Row: Codable {
    let locale: String
    let scenario: String
    let width: Int
    let idealHorizontalWidth: Double
    let stacked: Bool
    let nestedActionsStacked: Bool
    let renderedWidth: Int
    let renderedHeight: Int
}
struct Fixture: View {
    let title: String
    let subtitle: String
    let majorAction: String
    let detailedLog: String
    let onlyHorizontal: Bool

    var heading: some View {
        HStack(spacing:9) {
            Image(systemName:"arrow.up.arrow.down.circle").font(.system(size:17,weight:.medium))
                .frame(width:23).accessibilityHidden(true)
            VStack(alignment:.leading,spacing:2) {
                Text(verbatim:title).font(.headline)
                Text(verbatim:subtitle).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal:false,vertical:true)
            }
            Spacer(minLength:0)
        }
        .frame(maxWidth:.infinity,alignment:.leading)
    }
    @ViewBuilder var actions: some View {
        Button { } label: {
            Label { Text(verbatim:majorAction) } icon: { Image(systemName:"arrow.clockwise.circle") }
        }.controlSize(.small).buttonStyle(.borderedProminent)
        Button { } label: {
            Label { Text(verbatim:detailedLog) } icon: { Image(systemName:"doc.text.magnifyingglass") }
        }.controlSize(.small)
    }
    var horizontal: some View {
        HStack(spacing:12) {
            heading.fixedSize(horizontal:true,vertical:false)
            Spacer(minLength:12)
            HStack(spacing:8) { actions }.fixedSize(horizontal:true,vertical:false)
        }
        .background(Color(red:1,green:0,blue:0))
    }
    var vertical: some View {
        VStack(alignment:.leading,spacing:8) {
            heading
            ViewThatFits(in:.horizontal) {
                HStack(spacing:8) { actions }.fixedSize(horizontal:true,vertical:false)
                    .background(Color(red:0,green:1,blue:0))
                VStack(alignment:.leading,spacing:6) { actions }.background(Color(red:1,green:1,blue:0))
            }
        }.background(Color(red:0,green:0,blue:1))
    }
    var body: some View {
        Group {
            if onlyHorizontal { horizontal.fixedSize(horizontal:true,vertical:false) }
            else {
                ViewThatFits(in:.horizontal) { horizontal; vertical }
            }
        }.padding(.horizontal,24).padding(.top,10).padding(.bottom,8)
    }
}

@main struct Main {
    @MainActor static func main() throws {
        let input = try JSONDecoder().decode(Input.self, from:Data(contentsOf:URL(fileURLWithPath:CommandLine.arguments[1])))
        var report = [Row]()
        var failures = 0
        let rtl: Set<String> = ["ar","fa","he","ur"]
        for locale in input.locales {
            let direction:LayoutDirection = rtl.contains(locale.split(separator:"-").first.map(String.init) ?? locale) ? .rightToLeft : .leftToRight
            let dict = NSDictionary(contentsOf:URL(fileURLWithPath:input.root).appendingPathComponent("\(locale).lproj/Localizable.strings")) as! [String:String]
            for scenario in ["retry","completed"] {
                let title=dict["ui.transfer_center.21c342dc95"]!
                let subtitle=dict["ui.processing_1_tasks_2_operations.a5cc5f6bce"]!.replacingOccurrences(of:"%1$@",with:"999").replacingOccurrences(of:"%2$@",with:"9999")
                let major=dict[scenario == "retry" ? "ui.retry_all.41e3c0064d" : "ui.restore_completed.4dc38eab85"]!
                let details=dict["ui.detailed_log.70e1b5fd8e"]!
                let old = Fixture(title:title,subtitle:subtitle,majorAction:major,detailedLog:details,onlyHorizontal:true)
                    .environment(\.layoutDirection,direction).environment(\.locale,Locale(identifier:locale))
                let ideal = NSHostingView(rootView:old).fittingSize.width
                for width in [360,535,660] {
                    let fixture = Fixture(title:title,subtitle:subtitle,majorAction:major,detailedLog:details,onlyHorizontal:false)
                        .environment(\.layoutDirection,direction).environment(\.locale,Locale(identifier:locale))
                    let renderer=ImageRenderer(content:fixture)
                    renderer.scale=1
                    renderer.proposedSize = .init(width:CGFloat(width),height:nil)
                    guard let cg=renderer.cgImage else { fatalError("Could not render \(locale)") }
                    let bitmap=NSBitmapImageRep(cgImage:cg)
                    // Detect branch backgrounds in rendered image. These are test-only markers.
                    var redCount=0,blueCount=0,greenCount=0,yellowCount=0
                    for y in stride(from:0,to:bitmap.pixelsHigh,by:4) {
                        for x in stride(from:0,to:bitmap.pixelsWide,by:4) {
                            guard let c=bitmap.colorAt(x:x,y:y)?.usingColorSpace(.deviceRGB) else { continue }
                            let r=c.redComponent,g=c.greenComponent,b=c.blueComponent
                            if r>0.8 && g<0.2 && b<0.2 { redCount += 1 }
                            if b>0.8 && g<0.2 && r<0.2 { blueCount += 1 }
                            if g>0.8 && b<0.2 && r<0.2 { greenCount += 1 }
                            if r>0.8 && g>0.8 && b<0.2 { yellowCount += 1 }
                        }
                    }
                    let stacked=blueCount>redCount
                    if blueCount+redCount==0 || cg.width>width+1 || (ideal>CGFloat(width)+1 && !stacked) {
                        failures += 1
                        print("failure \(locale) \(scenario) width=\(width) rendered=\(cg.width) ideal=\(ideal) stacked=\(stacked)")
                    }
                    report.append(.init(locale:locale,scenario:scenario,width:width,idealHorizontalWidth:ideal,
                                        stacked:stacked,nestedActionsStacked:yellowCount>greenCount,renderedWidth:cg.width,renderedHeight:cg.height))
                }
            }
        }
        let enc=JSONEncoder();enc.outputFormatting=[.prettyPrinted,.sortedKeys]
        try enc.encode(report).write(to:URL(fileURLWithPath:CommandLine.arguments[2]))
        print("summary composite fixtures=\(report.count), stacked=\(report.filter(\.stacked).count), nested=\(report.filter(\.nestedActionsStacked).count), failures=\(failures)")
        if failures>0 { exit(2) }
    }
}
