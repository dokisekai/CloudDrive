#!/usr/bin/env python3
"""Report translation draft parity separately from registered candidate and release review."""
import json
from pathlib import Path
import plistlib
import subprocess
from collections import Counter
import re

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / 'Sources/CloudDriveSupport/Localization'
DRAFTS = ROOT / '.build/l10n-drafts'
PLAN = json.loads((ROOT/'docs/development/localization-plan.json').read_text())
FORMATS = re.compile(r'%(?!%)(?:\d+\$)?(?:[-+0#]*\d*(?:\.\d+)?)?(?:ll|l|z)?[@diufFeEgGxXosc]')

def read(path):
    if not path.is_file(): return {}
    try:
        return plistlib.loads(subprocess.check_output(['/usr/bin/plutil','-convert','xml1','-o','-',str(path)],stderr=subprocess.DEVNULL))
    except (ValueError, subprocess.CalledProcessError): return {}

def format_tokens(s): return Counter(FORMATS.findall(s.replace('%%',' ')))

base = read(SOURCE/'en.lproj/Localizable.strings')
plural_base = read(SOURCE/'en.lproj/Localizable.stringsdict')
native = [('app','CloudDrive','InfoPlist.strings'),('provider','CloudDriveFileProvider','InfoPlist.strings'),('provider','CloudDriveFileProvider','Localizable.strings'),('quick','CloudDriveQuickAction','InfoPlist.strings'),('quick','CloudDriveQuickAction','Localizable.strings')]
print('Locale\tTier\tShared (valid keys)\tNative\tPlurals\tStatus')
counts = Counter()
for row in PLAN['locales']:
    lang = row['locale']; candidate = (SOURCE/(lang+'.lproj')).is_dir(); draft = DRAFTS/lang
    shared = read((SOURCE/(lang+'.lproj') if candidate else draft/'shared')/'Localizable.strings')
    valid = sum(isinstance(shared.get(k),str) and bool(shared[k].strip()) and format_tokens(shared[k])==format_tokens(v) for k,v in base.items())
    if not candidate and lang.split('-')[0] != 'en' and shared and all(shared.get(k)==v for k,v in base.items()):valid = 0
    nvalid=nexpected=0
    for role,target,name in native:
        root=ROOT/'Sources'/target; ref=read(root/'en.lproj'/name)
        val=read((root/(lang+'.lproj') if candidate else draft/role)/name)
        nexpected+=len(ref)
        nvalid+=sum(isinstance(val.get(k),str) and bool(val[k].strip()) and format_tokens(val[k])==format_tokens(v) for k,v in ref.items())
    plural=read((SOURCE/(lang+'.lproj') if candidate else draft/'shared')/'Localizable.stringsdict')
    cats=set(row['cardinalPluralCategories'])
    pvalid=sum(k in plural and cats<=set(plural[k].get('count',{})) for k in plural_base)
    complete=valid==len(base) and nvalid==nexpected and pvalid==len(plural_base) and set(shared)==set(base)
    status='candidate' if candidate and complete else 'complete draft (unreviewed)' if complete else 'partial' if shared or nvalid or pvalid else 'not started'
    counts[status]+=1
    print(f"{lang}\t{row['tier']}\t{valid}/{len(base)}\t{nvalid}/{nexpected}\t{pvalid}/{len(plural_base)}\t{status}")
print('Summary:',json.dumps(counts,ensure_ascii=False))
