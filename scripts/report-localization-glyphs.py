#!/usr/bin/env python3
"""Shape actual localization strings with macOS CoreText and report unresolved glyphs."""
import argparse,json,plistlib,subprocess,tempfile
from pathlib import Path
ROOT=Path(__file__).resolve().parents[1]
ROLES={'shared':ROOT/'Sources/CloudDriveSupport/Localization','app':ROOT/'Sources/CloudDrive','provider':ROOT/'Sources/CloudDriveFileProvider','quick':ROOT/'Sources/CloudDriveQuickAction'}
def read(path):return plistlib.loads(subprocess.check_output(['/usr/bin/plutil','-convert','xml1','-o','-',str(path)]))
def main():
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('--output',type=Path,default=ROOT/'.build/localization-glyph-report.json');args=p.parse_args();items=[]
    for role,root in ROLES.items():
        for path in sorted(root.glob('*.lproj/*.strings')):
            lang=path.parent.stem
            items.extend({'locale':lang,'key':role+'/'+path.name+'/'+k,'text':v} for k,v in read(path).items() if isinstance(v,str))
        if role=='shared':
            for path in sorted(root.glob('*.lproj/*.stringsdict')):
                for k,entry in read(path).items():
                    for category,v in entry['count'].items():
                        if not category.startswith('NSString') and isinstance(v,str):items.append({'locale':path.parent.stem,'key':role+'/plural/'+k+'/'+category,'text':v})
    with tempfile.TemporaryDirectory(prefix='clouddrive-glyph-') as d:
        src=Path(d)/'main.swift';exe=Path(d)/'shape'
        src.write_text('''import Foundation
import AppKit
import CoreText
struct Item: Decodable { let locale: String; let key: String; let text: String }
struct Finding: Encodable { let locale: String; let key: String; let sequence: String; let font: String; let issue: String }
struct Report: Encodable { let strings: Int; let glyphs: Int; let lines: Int; let locales: Int; let findings: [Finding]; let fonts: [String] }
let items = try JSONDecoder().decode([Item].self, from: FileHandle.standardInput.readDataToEndOfFile())
let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
var findings: [Finding] = []; var glyphTotal = 0; var lines = 0; var usedFonts = Set<String>()
for item in items {
 for lineText in item.text.components(separatedBy: .newlines) where !lineText.isEmpty {
  lines += 1
  let ns = lineText as NSString
  let line = CTLineCreateWithAttributedString(NSAttributedString(string: lineText, attributes: [.font: font]))
  for run in CTLineGetGlyphRuns(line) as! [CTRun] {
   let n = CTRunGetGlyphCount(run); glyphTotal += n; if n == 0 { continue }
   let attributes = CTRunGetAttributes(run) as NSDictionary
   let runFont = attributes[kCTFontAttributeName] as! CTFont
   let name = CTFontCopyPostScriptName(runFont) as String; usedFonts.insert(name)
   let fallback = name.lowercased().contains("lastresort")
   var glyphs = [CGGlyph](repeating: 0, count: n); var indices = [CFIndex](repeating: 0, count: n)
   CTRunGetGlyphs(run, CFRange(location: 0, length: n), &glyphs)
   CTRunGetStringIndices(run, CFRange(location: 0, length: n), &indices)
   for i in 0..<n where glyphs[i] == 0 || fallback {
    let idx = indices[i]; if idx < 0 || idx >= ns.length { continue }
    let range = ns.rangeOfComposedCharacterSequence(at: idx)
    let seq = ns.substring(with: range)
    // Invisible formatting/whitespace controls may legally have no visible glyph.
    let visible = seq.unicodeScalars.contains { scalar in
     let category = scalar.properties.generalCategory
     return category != .control && category != .format && category != .spaceSeparator && category != .lineSeparator && category != .paragraphSeparator && !(0xFE00...0xFE0F).contains(scalar.value) && !(0xE0100...0xE01EF).contains(scalar.value)
    }
    if visible { findings.append(Finding(locale: item.locale,key: item.key,sequence: seq.unicodeScalars.map { String(format: "U+%04X",$0.value) }.joined(separator: " "),font:name,issue:fallback ? "LastResort fallback" : "glyph zero")) }
   }
  }
 }
}
let report = Report(strings: items.count,glyphs: glyphTotal,lines: lines,locales: Set(items.map(\\.locale)).count,findings: findings,fonts: usedFonts.sorted())
FileHandle.standardOutput.write(try JSONEncoder().encode(report))
''')
        subprocess.run(['/usr/bin/swiftc',str(src),'-o',str(exe)],check=True)
        report=json.loads(subprocess.check_output([str(exe)],input=json.dumps(items,ensure_ascii=False).encode()))
    report['method']='CoreText CTLine with macOS system font plus actual font fallback; checks glyph ID zero and LastResort, filtering only invisible controls. This is not a guarantee of visual shaping correctness, bidi context, line wrapping or native Finder UI.'
    args.output.parent.mkdir(parents=True,exist_ok=True);args.output.write_text(json.dumps(report,ensure_ascii=False,indent=2)+'\n')
    print(f"Shaped {report['strings']} strings ({report['lines']} lines), {report['glyphs']} glyphs across {report['locales']} locales and {len(report['fonts'])} actual fonts. {len(report['findings'])} unresolved visible-glyph flags.")
if __name__=='__main__':main()
