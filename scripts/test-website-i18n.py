#!/usr/bin/env python3
"""Validate static CloudDrive bilingual routes, local resources and anchors."""
from pathlib import Path
from html.parser import HTMLParser
from urllib.parse import urlsplit
import re

root=Path(__file__).resolve().parent.parent/'website'
pages=['','features','security','compare','docs','download','privacy','terms']
class Page(HTMLParser):
    def __init__(self):
        super().__init__()
        self.ids=set(); self.refs=[]; self.lang=None; self.duplicates=[]; self.alts=[]; self.switches=[]
    def handle_starttag(self,tag,attrs):
        a=dict(attrs)
        if tag=='html': self.lang=a.get('lang')
        if 'id' in a:
            if a['id'] in self.ids: self.duplicates.append(a['id'])
            self.ids.add(a['id'])
        if tag=='link' and a.get('rel')=='alternate': self.alts.append((a.get('hreflang'),a.get('href')))
        if tag=='a' and 'language' in a.get('class','').split(): self.switches.append(a['href'])
        for key in ('href','src'):
            if a.get(key): self.refs.append(a[key])

parsed={}
for prefix,lang in (('', 'zh-CN'),('en/', 'en')):
    for page in pages:
        suffix=page+'/' if page else ''
        f=root/(prefix+suffix+'index.html')
        source=f.read_text()
        p=Page(); p.feed(source); parsed[f]=p
        assert p.lang==lang and not p.duplicates,(f,p.lang,p.duplicates)
        other='/'+('' if prefix else 'en/')+suffix
        assert p.switches==[other,other],(f,p.switches)
        assert {k for k,_ in p.alts}=={'zh-CN','en','x-default'},(f,p.alts)
        if lang=='en':
            cleaned=re.sub(r'<a[^>]*class="language"[^>]*>.*?</a>','',source)
            assert not re.search('[\u3400-\u9fff]',cleaned),f
        if page in ('privacy','terms'):
            assert '<p lang="en">' not in source,f
for f,p in parsed.items():
    for ref in p.refs:
        u=urlsplit(ref)
        if u.scheme or u.netloc: continue
        t=root/u.path.lstrip('/') if u.path.startswith('/') else f.parent/u.path if u.path else f
        if t.is_dir(): t=t/'index.html'
        assert t.exists(),(f,ref)
        if u.fragment and t in parsed: assert u.fragment in parsed[t].ids,(f,ref)
print('PASS: 16 localized pages; paired language links, hreflang, unique IDs, internal links and anchors.')
