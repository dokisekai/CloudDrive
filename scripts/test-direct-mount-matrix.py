#!/usr/bin/env python3
"""Actual File Provider-mounted plaintext matrix. No GUI simulation.

Only a newly named CD-Plain-* domain and exact observed UUID may be used.
Physical data must be an independently accessed disposable server root. The
existing encrypted matrix defines the six shapes and deterministic operations.
"""
import argparse, concurrent.futures, importlib.util, hashlib, json, pathlib, re, subprocess, time, uuid
from pathlib import Path

def module(name, p):
    spec=importlib.util.spec_from_file_location(name, Path(__file__).with_name(p))
    m=importlib.util.module_from_spec(spec); spec.loader.exec_module(m); return m
runner=module("matrix_runner","run-finder-operation-matrix.py")
op=runner.op
def write(path, obj):
    with path.open("x", encoding="utf-8") as stream: json.dump(obj,stream,ensure_ascii=False,indent=2)
def tree(root):
    if not root.is_dir() or root.is_symlink(): raise ValueError("Missing isolated root")
    files={}; directories=set()
    for p in root.rglob("*"):
        if p.name==".DS_Store": continue
        if p.is_symlink(): raise ValueError("Unexpected symbolic link")
        key=str(p.relative_to(root))
        if p.is_dir(): directories.add(key)
        elif p.is_file(): files[key]={"size":p.stat().st_size,"sha256":op.matrix.digest(p)}
        else: raise ValueError("Unexpected filesystem type")
    return files,directories
def remote_tree(args, physical, run, tmp):
    if physical:
        root=physical/run
        return tree(root)
    label=subprocess.check_output(["docker","inspect","-f",'{{index .Config.Labels "clouddrive-fixture"}}',args.container],text=True).strip()
    if label not in ("live-mbp","nas-test"): raise ValueError("Not an isolated test container")
    # Exact user-authorized synthetic root, only the test run is copied out.
    key=args.mount.removeprefix("CloudDrive-")
    snap=tmp/"physical"
    subprocess.run(["docker","cp",f"{args.container}:/fixture/vault/{key}/{run}",str(snap)],check=True)
    return tree(snap)

def verify(args, root, payload, phase, prior, dest, physical):
    files,dirs=op.expected(payload,phase)
    deadline=time.monotonic()+args.phase_timeout
    attempt=0
    while True:
        attempt+=1
        evidence=dest/f"{phase}-{attempt:03d}"; evidence.mkdir()
        errors=[]; observations={}; rf=None; rd=None; lf=None; ld=None
        try:
            lf,ld=tree(root)
            if lf!=files or ld!=dirs: errors.append("Local tree or bytes differ")
            rf,rd=remote_tree(args,physical,payload["run"],evidence)
            if rf!=files or rd!=dirs: errors.append("Remote plaintext tree or bytes differ")
            # Only query status after complete byte convergence, to reduce load.
            if not errors:
                def evaluate(rel):
                    p=root if not rel else op.matrix.checked_path(root,rel)
                    return rel,op.matrix.diag.evaluate(p)
                with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
                    observations=dict(pool.map(evaluate,sorted(set(files)|dirs|{""})))
                seen=set()
                for rel, state in observations.items():
                    sid=op.matrix.stable_id(state)
                    if not op.matrix.confirmed(state): errors.append("Unconfirmed status "+rel)
                    if sid in seen: errors.append("Duplicate stable identity "+rel)
                    seen.add(sid)
                    if prior:
                        before="" if not rel else op.predecessor_paths(payload,phase,rel)
                        if before is not None and before in prior["states"] and sid!=op.matrix.stable_id(prior["states"][before]):
                            errors.append("Stable identity changed "+rel)
                        if phase=="copied" and "/"+op.COPY+"/" in rel and sid in {op.matrix.stable_id(x) for x in prior["states"].values()}:
                            errors.append("Copy inherited old identity "+rel)
        except Exception as e:
            errors.append(str(e))
        result={"phase":phase,"passed":not errors,"manifest":payload,"errors":errors,"states":observations,
                "remote_files":len(rf) if rf is not None else None,"remote_directories":len(rd) if rd is not None else None,
                "expected_files":len(files),"expected_directories":len(dirs),
                "missing_remote_files":sorted(set(files)-set(rf)) if rf is not None else None,
                "unexpected_remote_files":sorted(set(rf)-set(files)) if rf is not None else None,
                "changed_remote_files":sorted(k for k in files.keys() & rf.keys() if files[k]!=rf[k]) if rf is not None else None,
                "missing_remote_directories":sorted(dirs-rd) if rd is not None else None,
                "unexpected_remote_directories":sorted(rd-dirs) if rd is not None else None}
        write(evidence/"result.json",result)
        if not errors:
            write(dest/(phase+".json"),result)
            print("PASS plaintext File Provider",args.mount,phase,"files=",len(files),"dirs=",len(dirs),flush=True)
            return result
        if time.monotonic()>=deadline:
            raise RuntimeError(f"{phase} did not converge; preserve evidence: {errors[:8]}")
        time.sleep(3)

def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument("--mount",required=True); p.add_argument("--domain-id",required=True)
    p.add_argument("--run",required=True); p.add_argument("--evidence-dir",required=True,type=Path)
    source=p.add_mutually_exclusive_group(required=True);source.add_argument("--physical-root",type=Path);source.add_argument("--container")
    p.add_argument("--phase-timeout",type=int,default=180);p.add_argument("--allow-write",action="store_true")
    a=p.parse_args()
    if not a.allow_write or not re.fullmatch(r"CloudDrive-CD-Plain-(WebDAV|S3|FTP|FTPS|SMB|NFS)-[0-9]{6}",a.mount) or not re.fullmatch(r"CD-operation-matrix-plain-[0-9a-f]{12}",a.run):
        p.error("Exact disposable direct mount, new run, explicit write authorization required")
    home=Path.home()/"Library/CloudStorage"
    mount=home/a.mount
    if mount.is_symlink() or not mount.is_dir(): raise ValueError("Unavailable direct mount")
    domain="net.aabg.CloudDrive.CloudDriveFileProvider/vault-"+str(uuid.UUID(a.domain_id)).upper()
    # Read the root attribute without following a File Provider redirect.
    # Bound this preflight so an initializing domain cannot hang a test run.
    observed=subprocess.check_output(["/usr/bin/xattr","-s","-p","com.apple.file-provider-domain-id",str(mount)],text=True,timeout=20).strip()
    if observed!=domain: raise ValueError("Wrong File Provider domain")
    root=mount/a.run
    evidence=a.evidence_dir.resolve()
    if evidence.exists() or root.exists() or root.is_symlink() or home.resolve() in evidence.parents: raise ValueError("Refuse existing or cloud evidence")
    physical=a.physical_root.resolve(strict=True) if a.physical_root else None
    if physical and (a.physical_root.is_symlink() or physical.name!=a.mount.removeprefix("CloudDrive-") or not physical.is_dir() or (physical/a.run).exists() or home.resolve() in physical.parents):
        raise ValueError("Wrong or non-isolated plaintext physical root")
    evidence.mkdir(parents=True)
    local=evidence/"local-source"
    manifest=op.build_manifest(a.mount,a.domain_id,a.run)
    op.prepare(root,local,manifest,evidence/"manifest.json")
    accepted=verify(a,root,manifest,"scaffold",None,evidence,physical)
    for phase in op.PHASES[1:]:
        fs,ds=op.expected(manifest,accepted["phase"])
        if tree(root)!=(fs,ds): raise ValueError("Local tree changed before mutation")
        preflight=evidence/("before-"+phase); preflight.mkdir()
        if remote_tree(a,physical,a.run,preflight)!=(fs,ds): raise ValueError("Remote tree changed before mutation")
        # Same status/identity precondition as the encrypted runner. Never
        # mutate a fixture whose identity changed after a previously passed stage.
        def check_current(rel):
            item=root if not rel else op.matrix.checked_path(root,rel)
            state=op.matrix.diag.evaluate(item)
            if not op.matrix.confirmed(state) or op.matrix.stable_id(state)!=op.matrix.stable_id(accepted["states"][rel]):
                raise ValueError("Fixture identity/status changed: "+rel)
        with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
            list(pool.map(check_current,sorted(set(fs)|ds|{""})))
        runner.mutate(root,local,manifest,phase)
        accepted=verify(a,root,manifest,phase,accepted,evidence,physical)
    print("PASS all six plaintext mixed-operation shapes x six stages (36)",flush=True)
if __name__=="__main__": main()
