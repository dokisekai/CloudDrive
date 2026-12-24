#!/usr/bin/env python3
"""Preflight and explicitly apply reviewed native localization corrections, preserving keys."""
import argparse,json,os,plistlib,re,subprocess,tempfile
from collections import Counter
from pathlib import Path
ROOT=Path(__file__).resolve().parents[1]
ROLES={'app':('CloudDrive',{'InfoPlist.strings'}),'provider':('CloudDriveFileProvider',{'InfoPlist.strings','Localizable.strings'}),'quick':('CloudDriveQuickAction',{'InfoPlist.strings','Localizable.strings'})}
FORMATS=re.compile(r'%(?!%)(?:\d+\$)?(?:[-+0#]*\d*(?:\.\d+)?)?(?:ll|l|z)?[@diufFeEgGxXosc]')
def tokens(s):return Counter(FORMATS.findall(s.replace('%%',' ')))
def read(path):return plistlib.loads(subprocess.check_output(['/usr/bin/plutil','-convert','xml1','-o','-',str(path)]))
def main():
    cli=argparse.ArgumentParser(description=__doc__);cli.add_argument('maps',nargs='+',type=Path);cli.add_argument('--apply',action='store_true');args=cli.parse_args();changes={};checks={};updates={};count=0
    for map_path in args.maps:
        for lang,tables in json.loads(map_path.read_text()).items():
            if not re.fullmatch(r'[A-Za-z]{2,3}(?:-[A-Za-z0-9]{2,8})*',lang):raise ValueError(f'Invalid locale: {lang}')
            normalized={}
            for rolefile,items in tables.items():
                if '/' in rolefile:
                    normalized[rolefile]=items
                else:
                    for filename,values in items.items():normalized[rolefile+'/'+filename]=values
            for rolefile,items in normalized.items():
                role,filename=rolefile.split('/');target,allowed=ROLES[role]
                if filename not in allowed:raise ValueError(f'Invalid table: {rolefile}')
                path=ROOT/'Sources'/target/(lang+'.lproj')/filename
                for key,value in items.items():
                    if not isinstance(value,str) or not value.strip():raise ValueError(f'Invalid value: {path}/{key}')
                    prior=updates.setdefault(path,{}).get(key)
                    if prior is not None and prior!=value:raise ValueError(f'Conflicting review: {path}/{key}')
                    updates[path][key]=value
    for path,items in updates.items():
        orig=read(path);reference=read(path.parent.parent/'en.lproj'/path.name);source=path.read_text();expected=orig.copy()
        for key,value in items.items():
            if key not in orig or key not in reference or tokens(value)!=tokens(orig[key]) or tokens(value)!=tokens(reference[key]):raise ValueError(f'Key/placeholder mismatch: {path}/{key}')
            pattern=r'^\s*"'+re.escape(key)+r'"\s*=\s*"(?:\\.|[^"\\])*";'
            source,n=re.subn(pattern,lambda m: ('\n' if m.group(0).startswith('\n') else '')+json.dumps(key,ensure_ascii=False)+' = '+json.dumps(value,ensure_ascii=False)+';',source,flags=re.M)
            if n!=1:raise ValueError(f'Unexpected key occurrence: {path}/{key} ({n})')
            expected[key]=value;count+=1
        changes[path]=source;checks[path]=expected
    # Both native provider copies must agree after *all* reviewed changes, and the actual menu label must be cited.
    for lang_dir in {path.parent for path in updates if path.parent.parent.name=='CloudDriveFileProvider'}:
        a,b=[checks.get(lang_dir/name) or read(lang_dir/name) for name in ('InfoPlist.strings','Localizable.strings')]
        if a!=b or a['Ignore Sync'] not in a['Use the Ignore Sync action']:raise ValueError(f'Provider native inconsistency: {lang_dir}')
    for lang_dir in {path.parent for path in updates if path.parent.parent.name=='CloudDriveQuickAction'}:
        a,b=[checks.get(lang_dir/name) or read(lang_dir/name) for name in ('InfoPlist.strings','Localizable.strings')]
        label=b['Toggle CloudDrive Sync'];assert all(a[k]==label for k in ['CFBundleDisplayName','NSExtensionServiceFinderPreviewLabel','Toggle CloudDrive Sync']),f'Quick Action label mismatch: {lang_dir}'
    with tempfile.TemporaryDirectory(prefix='clouddrive-native-edit-') as d:
        for i,(path,source) in enumerate(changes.items()):
            temp=Path(d)/f'{i}.strings';temp.write_text(source)
            subprocess.run(['/usr/bin/plutil','-lint',str(temp)],check=True,stdout=subprocess.DEVNULL)
            if read(temp)!=checks[path]:raise ValueError(f'Unexpected native resource delta: {path}')
        if args.apply:
            staged={}
            try:
                for path,source in changes.items():
                    with tempfile.NamedTemporaryFile('w',encoding='utf-8',dir=path.parent,prefix='.native-correction-',delete=False) as f:f.write(source);temp=Path(f.name)
                    os.chmod(temp,path.stat().st_mode&0o777);staged[path]=temp
                for path,temp in staged.items():os.replace(temp,path)
            finally:
                for temp in staged.values():temp.unlink(missing_ok=True)
    print(f"{'Applied' if args.apply else 'Validated'} {count} native corrections across {len(changes)} tables; exact key/placeholder parity.")
if __name__=='__main__':main()
