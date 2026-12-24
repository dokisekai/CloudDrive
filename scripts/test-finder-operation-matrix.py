#!/usr/bin/env python3
"""Six shapes through add/edit/copy/rename/move/delete on a synthetic Finder mount.

Prepare scaffolds and deterministic local source; only edit writes existing fixture
contents. The operator performs native Finder add, copy, rename, move and delete.
Evidence never assumes a local listing proves a remote mutation.
"""
import argparse, collections, hashlib, importlib.util, json, pathlib, re, subprocess, sys, uuid

def module(name, path):
    spec=importlib.util.spec_from_file_location(name,pathlib.Path(__file__).with_name(path)); mod=importlib.util.module_from_spec(spec); spec.loader.exec_module(mod); return mod
native=module("native_copy","test-finder-native-copy-matrix.py")
matrix=native.matrix
PHASES=("scaffold","added","modified","copied","renamed","moved","deleted")
PROTOCOLS=("WebDAV","S3","SMB","FTP","FTPS","NFS")
SOURCE="MatrixSource"
COPY="MatrixCopy"
MOVE="MatrixMoved"
PREFIX="Renamed-"

def safe_mount(mount,domain,run):
    allowed={f"CloudDrive-CD-Live-{p}-MBP" for p in PROTOCOLS}|{f"CloudDrive-CD-Live-{p}" for p in PROTOCOLS}
    if mount not in allowed or not re.fullmatch(r"CD-operation-matrix-[A-Za-z0-9-]{1,65}",run):
        raise ValueError("Explicit isolated CD-Live vault and unique run required")
    domain=str(uuid.UUID(domain)).upper()
    root=pathlib.Path.home()/"Library/CloudStorage"/mount
    if not root.is_dir() or root.is_symlink(): raise ValueError("Fixture mount unavailable")
    observed=subprocess.check_output(["/usr/bin/xattr","-s","-p","com.apple.file-provider-domain-id",str(root)],text=True,timeout=20).strip()
    if observed != "net.aabg.CloudDrive.CloudDriveFileProvider/vault-"+domain: raise ValueError("Exact domain mismatch")
    return root/run

def build_manifest(mount,domain,run):
    ref=native.manifest(mount,run)
    files={p.replace("/"+native.SRC+"/","/"+SOURCE+"/",1):row for p,row in ref["files"].items()}
    dirs=[p.replace("/"+native.SRC+"/","/"+SOURCE+"/",1) for p in ref["directories"]]
    # Preserve original deterministic payload seed from the native-copy generator.
    for p,row in files.items():
        seed=p.replace("/"+SOURCE+"/","/"+native.SRC+"/",1)
        row["seed"]=seed
    return {"mount":mount,"domain":str(uuid.UUID(domain)).upper(),"run":run,"files":files,"directories":dirs}

def transform(rel,phase):
    group,source,*tail=pathlib.PurePosixPath(rel).parts
    if source!=SOURCE or not tail: raise ValueError("Invalid fixture source item")
    if phase in ("renamed","moved","deleted"): tail[0]=PREFIX+tail[0]
    return str(pathlib.PurePosixPath(group,MOVE if phase in ("moved","deleted") else SOURCE,*tail))

def copied(rel):
    group,_,*tail=pathlib.PurePosixPath(rel).parts
    return str(pathlib.PurePosixPath(group,COPY,*tail))

def scaffolds():
    return {p for group in native.GROUPS for p in (group,f"{group}/{SOURCE}",f"{group}/{COPY}",f"{group}/{MOVE}")}

def expected(m,phase):
    files={}; dirs=scaffolds()
    if phase=="scaffold": return files,dirs
    for rel,row in m["files"].items():
        content=hashlib.shake_256(("modified-"+row["seed"]).encode()).digest(row["size"]+31) if phase!="added" else None
        data={"size":len(content),"sha256":hashlib.sha256(content).hexdigest()} if content is not None else {"size":row["size"],"sha256":row["sha256"]}
        files[transform(rel,phase)]=data
        if phase in ("copied","renamed","moved"): files[copied(rel)]=data
    for rel in m["directories"]:
        dirs.add(transform(rel,phase))
        if phase in ("copied","renamed","moved"):dirs.add(copied(rel))
    return files,dirs

def prepare(root,local,m,out):
    if root.exists() or root.is_symlink() or local.exists() or local.is_symlink() or out.exists():
        raise FileExistsError("Never overwrite an existing fixture")
    root.mkdir(); local.mkdir(parents=True)
    for rel in sorted(scaffolds(),key=lambda p:len(pathlib.PurePosixPath(p).parts)):
        (root/rel).mkdir()
    for group in native.GROUPS:(local/group/SOURCE).mkdir(parents=True)
    for rel in m["directories"]:(local/rel).mkdir(parents=True,exist_ok=True)
    for rel,row in m["files"].items():
        p=local/rel;p.parent.mkdir(parents=True,exist_ok=True)
        with p.open("xb") as f:f.write(hashlib.shake_256(row["seed"].encode()).digest(row["size"]))
    with out.open("x") as f:json.dump(m,f,indent=2,ensure_ascii=False)

def predecessor_paths(m,phase,rel):
    index=PHASES.index(phase)
    if index==0:return None
    old=PHASES[index-1]
    prev_files,prev_dirs=expected(m,old)
    previous=set(prev_files)|set(prev_dirs)
    if rel in previous:return rel
    if phase=="copied" and f"/{COPY}/" in rel:return None
    for source in list(m["files"])+m["directories"]:
        if transform(source,phase)==rel:
            prior=transform(source,old)
            return prior if prior in previous else None
    return None

def verify(root,m,phase,prior,inventory):
    fs,dirs=expected(m,phase); paths=set(fs)|dirs
    errors=[]; states={}
    if not root.is_dir() or root.is_symlink():raise ValueError("Fixture root unavailable")
    if phase!="scaffold":
        if not prior or prior.get("manifest")!=m or prior.get("phase")!=PHASES[PHASES.index(phase)-1] or not prior.get("passed"):
            raise ValueError("Successful preceding phase evidence required")
    actual={str(p.relative_to(root)) for p in root.rglob("*") if p.name!=".DS_Store"}
    if actual!=paths:errors.append({"missing":sorted(paths-actual),"unexpected":sorted(actual-paths)})
    for rel in sorted(paths|{""}):
        try:
            p=matrix.checked_path(root,rel) if rel else root
            s=matrix.diag.evaluate(p); states[rel]=s
            if not matrix.confirmed(s):raise ValueError("Not synchronized, excluded, errored or missing stable identity")
            old=predecessor_paths(m,phase,rel) if rel else ("" if prior else None)
            if prior is not None:
                ident=matrix.stable_id(s)
                if old is not None and ident!=matrix.stable_id(prior["states"][old]):raise ValueError("Identity changed")
                if old is None and ident in {matrix.stable_id(x) for x in prior["states"].values()}:raise ValueError("New identity reused")
            if rel in fs:
                if not p.is_file() or p.stat().st_size!=fs[rel]["size"]:raise ValueError("Type/size mismatch")
            elif not p.is_dir():raise ValueError("Directory type mismatch")
        except Exception as e:errors.append({"path":rel,"error":str(e)})
    if len({matrix.stable_id(s) for s in states.values()})!=len(states):errors.append("Identity reused")
    if not errors:
        for rel,row in fs.items():
            if matrix.digest(root/rel)!=row["sha256"]:errors.append({"path":rel,"error":"SHA mismatch"})
    if inventory.get("duplicateDirectoryPointers"):errors.append("Duplicate Cryptomator directory pointers")
    if prior:
        before,after=prior["inventory"]["objects"],inventory["objects"]
        added=set(after)-set(before); removed=set(before)-set(after); changed={p for p in before.keys()&after.keys() if before[p]!=after[p]}
        long_count=sum(pathlib.PurePosixPath(p).name==native.LONG for p in m["files"])
        physical_count=len(m["files"])+2*len(m["directories"])+long_count
        if phase in ("added","copied"):
            if len(added)!=physical_count or removed or changed:errors.append("Unexpected CREATE/COPY physical delta")
        elif phase=="modified":
            if added or removed or len(changed)!=len(m["files"]):errors.append("Unexpected content update physical delta")
        elif phase in ("renamed","moved"):
            roots=len({tuple(pathlib.PurePosixPath(rel).parts[:3]) for rel in list(m["files"])+m["directories"]})
            if len(added)!=roots or len(removed)!=roots or changed or collections.Counter((after[p]["size"],after[p]["sha256"]) for p in added)!=collections.Counter((before[p]["size"],before[p]["sha256"]) for p in removed):
                errors.append("MOVE/RENAME physical encrypted entries not exact")
        elif phase=="deleted":
            if added or changed or len(removed)!=physical_count:errors.append("Unexpected DELETE physical delta")
    return {"phase":phase,"manifest":m,"passed":not errors,"states":states,"inventory":inventory,"errors":errors,
            "expectedFiles":fs,"expectedDirectories":sorted(dirs)}

def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument("mode",choices=["prepare","edit",*PHASES]);p.add_argument("--mount",required=True);p.add_argument("--domain-id",required=True);p.add_argument("--run",required=True);p.add_argument("--manifest",type=pathlib.Path,required=True);p.add_argument("--local-source",type=pathlib.Path);p.add_argument("--prior",type=pathlib.Path);p.add_argument("--cipher-root",type=pathlib.Path);p.add_argument("--allow-write",action="store_true")
    a=p.parse_args();r=safe_mount(a.mount,a.domain_id,a.run);m=build_manifest(a.mount,a.domain_id,a.run)
    if a.mode=="prepare":
        if not a.allow_write or not a.local_source:p.error("prepare requires explicit --allow-write and --local-source")
        prepare(r,a.local_source,m,a.manifest);return 0
    if json.loads(a.manifest.read_text())!=m:raise ValueError("Manifest mismatch")
    prior=json.loads(a.prior.read_text()) if a.prior else None
    if a.mode=="edit":
        if not a.allow_write or not prior or prior.get("phase")!="added" or prior.get("manifest")!=m or not prior.get("passed"):p.error("edit requires exact confirmed added baseline")
        for rel,row in m["files"].items():
            path=matrix.checked_path(r,rel);state=matrix.diag.evaluate(path)
            if not matrix.confirmed(state) or matrix.stable_id(state)!=matrix.stable_id(prior["states"][rel]) or matrix.digest(path)!=row["sha256"]:raise ValueError("Refusing changed object")
        for rel,row in m["files"].items():
            data=hashlib.shake_256(("modified-"+row["seed"]).encode()).digest(row["size"]+31)
            with (r/rel).open("r+b") as f:f.seek(0);f.write(data);f.truncate();f.flush()
        return 0
    if not a.cipher_root or a.cipher_root.name!=a.mount.removeprefix("CloudDrive-"):p.error("Explicit matching isolated ciphertext root required")
    result=verify(r,m,a.mode,prior,native.inspect.scan(a.cipher_root))
    print(json.dumps(result,ensure_ascii=False,indent=2))
    return 0 if result["passed"] else 1
if __name__=="__main__":
    try:sys.exit(main())
    except (OSError,ValueError,KeyError,IndexError) as exc:print(json.dumps({"passed":False,"error":str(exc)},ensure_ascii=False),file=sys.stderr);sys.exit(1)
