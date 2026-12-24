#!/usr/bin/env python3
"""Read-only encrypted-object inventory of an explicit CD-Live test vault."""
import argparse, collections, hashlib, json, pathlib, sys
def sha(p):
    h=hashlib.sha256()
    with p.open("rb") as f:
        while data:=f.read(1024*1024): h.update(data)
    return h.hexdigest()
def scan(root):
    root=root.resolve()
    if not root.name.startswith("CD-Live-") or not (root/"d").is_dir():
        raise ValueError("Expected an explicit CD-Live-* synthetic Cryptomator vault")
    objects={}; directory_ids={}
    for p in sorted((root/"d").rglob("*")):
        if p.is_symlink(): raise ValueError("Unexpected symlink in synthetic vault")
        if not p.is_file():continue
        rel=str(p.relative_to(root))
        objects[rel]={"size":p.stat().st_size,"sha256":sha(p)}
        if p.name=="dir.c9r":
            pointer=p.read_bytes()
            directory_ids.setdefault(hashlib.sha256(pointer.rstrip(b"\r\n")).hexdigest(),[]).append(rel)
    return {"objects":objects,"duplicateDirectoryPointers":[v for v in directory_ids.values() if len(v)>1],"directoryCount":len(directory_ids)}
def main():
    ap=argparse.ArgumentParser(description=__doc__)
    ap.add_argument("root",type=pathlib.Path);ap.add_argument("--compare",type=pathlib.Path)
    a=ap.parse_args();data=scan(a.root)
    if a.compare:
        old=json.loads(a.compare.read_text())["objects"]
        new=data["objects"]
        data["comparison"]={"unchanged":sum(old[k]==new.get(k) for k in old),"removed":sorted(set(old)-set(new)),"added":sorted(set(new)-set(old)),"modified":[k for k in sorted(set(old)&set(new)) if old[k]!=new[k]]}
    print(json.dumps(data,ensure_ascii=False,indent=2))
    return 1 if data["duplicateDirectoryPointers"] else 0
if __name__=="__main__":sys.exit(main())
