#!/usr/bin/env python3
"""Validate and apply the reviewed Finder action-name reference migration."""
import argparse,json,plistlib,re,subprocess,tempfile,os
from pathlib import Path
ROOT=Path(__file__).resolve().parents[1]
PROVIDER=ROOT/'Sources/CloudDriveFileProvider'
OLD='Use the Do Not Sync action'; NEW='Use the Ignore Sync action'
def read(path):return plistlib.loads(subprocess.check_output(['/usr/bin/plutil','-convert','xml1','-o','-',str(path)]))
def main():
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('maps',nargs='+',type=Path);p.add_argument('--apply',action='store_true');args=p.parse_args()
    reviewed={}
    for path in args.maps:
        for lang,value in json.loads(path.read_text()).items():
            if lang in reviewed:raise ValueError(f'Duplicate reviewed locale: {lang}')
            if not isinstance(value,str) or not value.strip():raise ValueError(f'Missing review: {lang}')
            reviewed[lang]=value
    expected={x.stem for x in PROVIDER.glob('*.lproj')}
    if set(reviewed)!=expected:raise ValueError(f'Locale mismatch: missing {expected-set(reviewed)}, unexpected {set(reviewed)-expected}')
    if reviewed['en']!=NEW:raise ValueError('English action reference must match native key')
    changes={};checks={}
    for lang,value in reviewed.items():
        for name in ['Localizable.strings','InfoPlist.strings']:
            path=PROVIDER/(lang+'.lproj')/name;original=read(path)
            if OLD not in original or NEW in original or original['Ignore Sync'] not in value:raise ValueError(f'Review must exactly cite menu: {path}')
            pattern=r'^"'+re.escape(OLD)+r'"\s*=\s*"(?:\\.|[^"\\])*";'
            updated,count=re.subn(pattern,lambda _:json.dumps(NEW)+' = '+json.dumps(value,ensure_ascii=False)+';',path.read_text(),flags=re.M)
            if count!=1:raise ValueError(f'Unexpected reference count: {path}')
            changes[path]=updated;expected_values=original.copy();del expected_values[OLD];expected_values[NEW]=value;checks[path]=expected_values
    info=PROVIDER/'Info.plist';data=info.read_text();before=read(info)
    if data.count('>'+OLD+'<')!=1:raise ValueError('Expected exactly one native alert reference')
    changes[info]=data.replace('>'+OLD+'<','>'+NEW+'<')
    def replace(value):
        if isinstance(value,list):return [replace(v) for v in value]
        if isinstance(value,dict):return {k:replace(v) for k,v in value.items()}
        return NEW if value==OLD else value
    checks[info]=replace(before)
    with tempfile.TemporaryDirectory(prefix='clouddrive-action-reference-') as d:
        for i,(path,source) in enumerate(changes.items()):
            temp=Path(d)/f'{i}{path.suffix}';temp.write_text(source)
            subprocess.run(['/usr/bin/plutil','-lint',str(temp)],check=True,stdout=subprocess.DEVNULL)
            if read(temp)!=checks[path]:raise ValueError(f'Unexpected native resource delta: {path}')
        if args.apply:
            staged={}
            try:
                for path,source in changes.items():
                    with tempfile.NamedTemporaryFile('w',dir=path.parent,encoding='utf-8',delete=False,prefix='.native-review-') as f:f.write(source);temp=Path(f.name)
                    os.chmod(temp,path.stat().st_mode&0o777);staged[path]=temp
                for path,temp in staged.items():os.replace(temp,path)
            finally:
                for temp in staged.values():temp.unlink(missing_ok=True)
    print(f"{'Applied' if args.apply else 'Validated'} exact localized Ignore Sync references across {len(reviewed)} catalogs and both native resource tables; no other keys/values changed.")
if __name__=='__main__':main()
