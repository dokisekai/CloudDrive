#!/usr/bin/env python3
"""Preflight and explicitly apply reviewed existing-key localization correction maps."""
import argparse,json,os,plistlib,re,subprocess,tempfile
from collections import Counter
from pathlib import Path
ROOT=Path(__file__).resolve().parents[1]
CAT=ROOT/'Sources/CloudDriveSupport/Localization'
FORMATS=re.compile(r'%(?!%)(?:\d+\$)?(?:[-+0#]*\d*(?:\.\d+)?)?(?:ll|l|z)?[@diufFeEgGxXosc]')
def tokens(s):return Counter(FORMATS.findall(s.replace('%%',' ')))
def read(path):return plistlib.loads(subprocess.check_output(['/usr/bin/plutil','-convert','xml1','-o','-',str(path)]))
def prepare(paths, catalog):
    corrections={}
    for path in paths:
        data=json.loads(path.read_text())
        if not isinstance(data,dict):raise ValueError(f'Expected locale map: {path}')
        for lang,items in data.items():
            if not re.fullmatch(r'[A-Za-z]{2,3}(?:-[A-Za-z0-9]{2,8})*',lang) or not isinstance(items,dict):raise ValueError(f'Invalid locale: {lang}')
            for key,value in items.items():
                if not isinstance(value,str) or not value.strip():raise ValueError(f'Empty/invalid replacement: {lang}/{key}')
                prior=corrections.setdefault(lang,{}).get(key)
                if prior is not None and prior!=value:raise ValueError(f'Conflicting reviewer correction: {lang}/{key}')
                corrections[lang][key]=value
    reference=read(catalog/'en.lproj/Localizable.strings');prepared={}
    for lang,items in corrections.items():
        path=catalog/(lang+'.lproj')/'Localizable.strings';values=read(path);source=path.read_text()
        for key,value in items.items():
            if key not in values or key not in reference:raise ValueError(f'Cannot add missing key: {lang}/{key}')
            if tokens(value)!=tokens(reference[key]) or tokens(value)!=tokens(values[key]):raise ValueError(f'Placeholder mismatch: {lang}/{key}')
            pattern=r'^"'+re.escape(key)+r'"\s*=\s*"(?:\\.|[^"\\])*";'
            source,n=re.subn(pattern,lambda _:json.dumps(key,ensure_ascii=False)+' = '+json.dumps(value,ensure_ascii=False)+';',source,flags=re.M)
            if n!=1:raise ValueError(f'Unexpected key occurrence: {lang}/{key} ({n})')
        prepared[path]=source
    return prepared,sum(map(len,corrections.values()))
def main():
    parser=argparse.ArgumentParser(description=__doc__);parser.add_argument('maps',type=Path,nargs='+');parser.add_argument('--apply',action='store_true',help='Apply after all files have been preflighted. Default is validation only.');args=parser.parse_args()
    prepared,total=prepare(args.maps,CAT);staged={}
    try:
        # Validate every complete file before replacing any resource.
        with tempfile.TemporaryDirectory(prefix='clouddrive-review-correction-') as d:
            for i,(path,source) in enumerate(prepared.items()):
                check=Path(d)/f'{i}.strings';check.write_text(source)
                subprocess.run(['/usr/bin/plutil','-lint',str(check)],check=True,stdout=subprocess.DEVNULL)
                if set(read(check))!=set(read(path)):raise ValueError(f'Key set changed: {path}')
        if args.apply:
            for path,source in prepared.items():
                with tempfile.NamedTemporaryFile('w',dir=path.parent,prefix='.review-',delete=False,encoding='utf-8') as f:
                    f.write(source);temp=Path(f.name)
                os.chmod(temp,path.stat().st_mode & 0o777);staged[path]=temp
            for path,temp in staged.items():os.replace(temp,path)
        print(f"{'Applied' if args.apply else 'Validated (dry run)'} {total} existing-key corrections across {len(prepared)} catalogs; no key additions or placeholder changes.")
    finally:
        for temp in staged.values():
            if temp.exists():temp.unlink()
if __name__=='__main__':main()
