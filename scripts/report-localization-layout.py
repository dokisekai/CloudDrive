#!/usr/bin/env python3
"""Measure macOS font width of short localized labels; flag candidates for real UI review, not prove fit."""
from pathlib import Path
import argparse,json,plistlib,re,subprocess,tempfile
ROOT=Path(__file__).resolve().parents[1]
CAT=ROOT/'Sources/CloudDriveSupport/Localization'

def read(path):
    return plistlib.loads(subprocess.check_output(['/usr/bin/plutil','-convert','xml1','-o','-',str(path)]))

def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output',type=Path,default=ROOT/'.build/l10n-layout-risk.json')
    parser.add_argument('--ratio',type=float,default=1.65)
    parser.add_argument('--min-extra-points',type=float,default=35)
    args=parser.parse_args();base=read(CAT/'en.lproj/Localizable.strings')
    # Avoid paragraphs, format strings, dynamic data and technical fragments.
    keys=[k for k,v in base.items() if 3<=len(v)<=34 and '\n' not in v and '%' not in v and re.search(r'[A-Za-z]',v)]
    catalogs={p.parent.stem:read(p) for p in CAT.glob('*.lproj/Localizable.strings')}
    items=[{'lang':lang,'key':key,'text':values[key]} for lang,values in catalogs.items() for key in keys if key in values]
    with tempfile.TemporaryDirectory(prefix='clouddrive-font-measure-') as d:
        path=Path(d);src=path/'main.swift';exe=path/'measure'
        src.write_text('''import AppKit\nimport Foundation\nstruct Item: Decodable { let lang: String; let key: String; let text: String }\nstruct Width: Encodable { let lang: String; let key: String; let width: Double }\nlet input = FileHandle.standardInput.readDataToEndOfFile()\nlet items = try JSONDecoder().decode([Item].self, from: input)\nlet font = NSFont.systemFont(ofSize: NSFont.systemFontSize)\nlet values = items.map { item in Width(lang: item.lang, key: item.key, width: Double((item.text as NSString).size(withAttributes: [.font: font]).width)) }\nFileHandle.standardOutput.write(try JSONEncoder().encode(values))\n''')
        subprocess.run(['/usr/bin/swiftc',str(src),'-o',str(exe)],check=True)
        widths=json.loads(subprocess.check_output([str(exe)],input=json.dumps(items,ensure_ascii=False).encode()))
    bylang={(x['lang'],x['key']):x['width'] for x in widths}
    flags=[]
    for item in items:
        lang,key=item['lang'],item['key']
        if lang=='en':continue
        reference=max(bylang[('en',key)],1);actual=bylang[(lang,key)]
        if actual/reference>=args.ratio and actual-reference>=args.min_extra_points:
            flags.append({'locale':lang,'key':key,'english':base[key],'translation':item['text'],'englishPoints':round(reference,1),'localizedPoints':round(actual,1),'ratio':round(actual/reference,2)})
    flags.sort(key=lambda x:(-x['ratio'],-x['localizedPoints']))
    report={'method':'AppKit NSFont system width estimate, single line, short static text; flags only. Does not know exact view frames/wrapping or prove UI clipping. Real app and Finder visual testing remains required.','locales':len(catalogs),'shortSharedKeys':len(keys),'measuredStrings':len(items),'flags':flags,'flagCount':len(flags)}
    args.output.parent.mkdir(parents=True,exist_ok=True);args.output.write_text(json.dumps(report,ensure_ascii=False,indent=2)+'\n')
    print(f"Measured {len(items)} short text candidates in {len(catalogs)} catalogs; {len(flags)} width-expansion flags for visual review. Not a clipping pass/fail result.")
if __name__=='__main__':main()
