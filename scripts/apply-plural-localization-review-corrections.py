#!/usr/bin/env python3
"""Preflight reviewed per-category plural wording while preserving the CLDR/schema contract."""
import argparse,json,os,plistlib,re,subprocess,tempfile
from collections import Counter
from pathlib import Path
ROOT=Path(__file__).resolve().parents[1];CAT=ROOT/'Sources/CloudDriveSupport/Localization'
F=re.compile(r'%(?!%)(?:\d+\$)?(?:[-+0#]*\d*(?:\.\d+)?)?(?:ll|l|z)?[@diufFeEgGxXosc]')
def tokens(s):return Counter(F.findall(s.replace('%%',' ')))
def main():
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('maps',type=Path,nargs='+');p.add_argument('--apply',action='store_true');args=p.parse_args();updates={};prepared={};count=0
    for fp in args.maps:
        for lang,families in json.loads(fp.read_text()).items():
            if not re.fullmatch(r'[A-Za-z]{2,3}(?:-[A-Za-z0-9]{2,8})*',lang):raise ValueError(f'Invalid locale: {lang}')
            path=CAT/(lang+'.lproj')/'Localizable.stringsdict'
            for family,categories in families.items():
                for category,value in categories.items():
                    if category.startswith('NSString') or not isinstance(value,str) or not value.strip():raise ValueError(f'Invalid reviewed variant: {lang}/{family}/{category}')
                    key=(family,category);prior=updates.setdefault(path,{}).get(key)
                    if prior is not None and prior!=value:raise ValueError(f'Conflicting plural review: {lang}/{family}/{category}')
                    updates[path][key]=value
    for path,items in updates.items():
        source=plistlib.loads(path.read_bytes());reference=plistlib.loads((CAT/'en.lproj'/'Localizable.stringsdict').read_bytes())
        for (family,category),value in items.items():
            if family not in source or family not in reference or category not in source[family]['count']:raise ValueError(f'Attempt to add keys: {path}/{family}/{category}')
            # Languages may legitimately render a fixed CLDR class without explicit %d;
            # review may not change that existing argument contract or invent new argument types.
            old=source[family]['count'][category]
            if tokens(value)!=tokens(old) or any(x!='%d' for x in tokens(value)):raise ValueError(f'Placeholder mismatch: {path}/{family}/{category}')
            source[family]['count'][category]=value;count+=1
        prepared[path]=plistlib.dumps(source,fmt=plistlib.FMT_XML,sort_keys=False)
    with tempfile.TemporaryDirectory(prefix='clouddrive-plural-edit-') as d:
        for i,(path,source) in enumerate(prepared.items()):
            temp=Path(d)/f'{i}.stringsdict';temp.write_bytes(source)
            subprocess.run(['/usr/bin/plutil','-lint',str(temp)],check=True,stdout=subprocess.DEVNULL)
        if args.apply:
            staged={}
            try:
                for path,source in prepared.items():
                    with tempfile.NamedTemporaryFile('wb',dir=path.parent,prefix='.plural-review-',delete=False) as f:f.write(source);temp=Path(f.name)
                    os.chmod(temp,path.stat().st_mode&0o777);staged[path]=temp
                for path,temp in staged.items():os.replace(temp,path)
            finally:
                for temp in staged.values():temp.unlink(missing_ok=True)
    print(f"{'Applied' if args.apply else 'Validated'} {count} plural variants across {len(prepared)} catalogs, no new categories or schema changes.")
if __name__=='__main__':main()
