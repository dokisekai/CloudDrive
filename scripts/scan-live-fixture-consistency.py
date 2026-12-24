#!/usr/bin/env python3
"""Read-only reconciliation of an explicitly exported CD-Live test inventory.
No access to production libraries, no DB writes, no retry, no Finder hydration.
Run with an inventory matching the documented row format and disposable fixture root.
"""
import argparse
import collections
import concurrent.futures
import hashlib
import importlib.util
import json
import os
import pathlib
import re
import stat
import subprocess
import time
import unicodedata

PROTOCOLS = ('FTP', 'NFS', 'S3', 'SMB', 'WebDAV')
DIAG_PATH = pathlib.Path(__file__).with_name('diagnose-fileprovider-item.py')
spec = importlib.util.spec_from_file_location('fpdiag', DIAG_PATH)
diag = importlib.util.module_from_spec(spec)
spec.loader.exec_module(diag)


def local_scan(root):
    rows = {}
    for base, dirs, files in os.walk(root, followlinks=False):
        dirs[:] = [x for x in dirs if not pathlib.Path(base, x).is_symlink()]
        for name in files:
            p = pathlib.Path(base, name)
            a = p.lstat()
            if not stat.S_ISREG(a.st_mode):
                continue
            sha, md5 = hashlib.sha256(), hashlib.md5()
            marker = None
            with p.open('rb') as f:
                if name == 'dir.c9r':
                    marker = f.read(256).decode('ascii', errors='replace')
                    f.seek(0)
                for b in iter(lambda: f.read(1024*1024), b''):
                    sha.update(b); md5.update(b)
            b = p.lstat()
            rows['/' + root.name + '/' + str(p.relative_to(root))] = {
                'size': a.st_size, 'sha256': sha.hexdigest(), 'md5': md5.hexdigest(),
                'marker': marker, 'mtime_ns': a.st_mtime_ns,
                'changed_during_read': (a.st_ino, a.st_size, a.st_mtime_ns, a.st_ctime_ns) != (b.st_ino, b.st_size, b.st_mtime_ns, b.st_ctime_ns),
            }
    return rows


def container_scan(protocol, container):
    if not re.fullmatch(r'clouddrive-live-' + protocol.lower() + r'-\d+', container):
        raise ValueError('Refuse non-CD-Live fixture container')
    root = '/fixture/vault/CD-Live-' + protocol
    # Fixture object names are URL-safe ciphertext. Read metadata and checksums only.
    command = r'''find "$1" -type f -exec sh -c '
        for f do
          a=$(stat -c "%s %Y %i %Z" "$f") || exit 2
          sha=$(sha256sum "$f") || exit 2
          md=$(md5sum "$f") || exit 2
          marker="-"; case "$f" in */dir.c9r) marker=$(cat "$f") || exit 2;; esac
          b=$(stat -c "%s %Y %i %Z" "$f") || exit 2
          ch=0; [ "$a" = "$b" ] || ch=1
          printf "%s\t%s\t%s\t%s\t%s\t%s\n" "$f" "$a" "${sha%% *}" "${md%% *}" "$marker" "$ch"
        done
    ' sh {} +'''
    output = subprocess.check_output(['docker','exec',container,'sh','-c',command,'sh',root], text=True, timeout=150)
    rows = {}
    for line in output.splitlines():
        path, attrs, sha, md5, marker, changed = line.split('\t')
        size, mtime, _, _ = attrs.split()
        rows[path.removeprefix('/fixture/vault')] = {'size': int(size), 'mtime_ns': int(mtime)*1_000_000_000,
            'sha256': sha, 'md5': md5, 'marker': None if marker == '-' else marker, 'changed_during_read': changed == '1'}
    return rows


def cipher_size(size):
    return 68 + size + ((size + 32767)//32768)*28


def normalize_parent(p):
    return 'ROOT' if p in ('NULL','',None,'root','NSFileProviderRootContainerItemIdentifier') else p


def evaluate_item(key, path):
    try:
        st = path.lstat()  # Only stat; never open Finder materialized files.
        state = diag.evaluate(path)
        return key, {'exists': True, 'size': st.st_size, **state}
    except FileNotFoundError:
        return key, {'exists': False, 'diagnosticError': 'not visible in Finder snapshot'}
    except Exception as error:
        return key, {'exists': None, 'diagnosticError': str(error)}


def scan(protocol, inventory, remote, finder, snapshot_ns, workers):
    count, details = collections.Counter(), collections.defaultdict(list)
    def record(kind, **data):
        count[kind] += 1; details[kind].append(data)
    dirs = {r[0]:r for r in inventory['dirs']}
    files = {r[0]:r for r in inventory['files']}
    meta = {r[0]:r for r in inventory['meta']}
    mirror = {r[0]:r for r in inventory['mirror'] if r[4]!='deleted'}
    if len(dirs)!=len(inventory['dirs']) or len(files)!=len(inventory['files']):
        record('duplicate_db_primary_key')
    queue = {r[0]: r for r in inventory['queue']}
    wal = {r[0]: r for r in inventory['wal']}
    rows = {**dirs,**files}
    known_remote = set()
    local_paths = {}
    stable_ids = collections.defaultdict(list)
    children = collections.defaultdict(set)
    remote_parents = collections.defaultdict(set)
    root_prefix = '/CD-Live-' + protocol + '/'
    expected = []
    count['dirs_including_root'] = len(dirs)
    count['files'] = len(files)
    count['mirror_deleted_history'] = sum(r[4]=='deleted' for r in inventory['mirror'])
    for key, row in rows.items():
        if key=='ROOT': continue
        name,parent,remote_path = row[1:4]
        stable = row[4] if key in dirs else row[5]
        is_dir = key in dirs
        stable_ids[stable].append(key)
        if parent not in dirs:
            record('missing_db_parent', key=key, name=name, parent=parent)
        namekey = (unicodedata.normalize('NFC',name).casefold(), key)
        children[parent].add(namekey)
        # Resolve from parent IDs, not the encrypted path. Stop on loops or invalid names.
        parts=[]; cur=key; seen=set()
        while cur!='ROOT' and cur in rows and cur not in seen:
            seen.add(cur); item=rows[cur]
            if not item[1] or item[1] in ('.','..') or '/' in item[1]: break
            parts.insert(0,item[1]); cur=item[2]
        if cur!='ROOT':
            record('invalid_parent_chain', key=key, name=name); continue
        local=pathlib.Path.home()/'Library/CloudStorage'/('CloudDrive-CD-Live-'+protocol)
        local=local.joinpath(*parts); local_paths[key]=str(local)
        m=meta.get(key); mr=mirror.get(key)
        localonly=(m is not None and m[4]=='localOnly')
        if m is None:
            record('missing_metadata', key=key, path='/'.join(parts))
        elif tuple(m[1:4])!=tuple(row[1:4]):
            record('metadata_identity_disagreement', key=key, path='/'.join(parts), metadata=m[1:4], vfs=row[1:4])
        if mr and not is_dir:
            if mr[1]!=name or mr[3]!=remote_path or (mr[2]!='NULL' and mr[2]!=parent):
                record('mirror_identity_disagreement', key=key, path='/'.join(parts), mirror=mr[1:4], vfs=row[1:4])
            elif mr[2]=='NULL' and parent!='ROOT':
                record('mirror_parent_missing', key=key, path='/'.join(parts), historical=key in queue)
        if localonly:
            record('local_only_db', key=key, path='/'.join(parts)); continue
        if not remote_path.startswith(root_prefix):
            record('non_fixture_remote_path', key=key, path=remote_path); continue
        expected.append(key)
        remote_parents[parent].add(str(pathlib.PurePosixPath(remote_path).parent))
        physical=remote_path+'/dir.c9r' if is_dir else remote_path
        known_remote.add(physical)
        info=remote.get(physical)
        if not info:
            record('remote_expected_missing', key=key, path='/'.join(parts), historical=key in queue)
            continue
        if info['changed_during_read'] or info['mtime_ns']>snapshot_ns:
            record('remote_changed_since_inventory', key=key, path='/'.join(parts))
        if is_dir:
            if info['marker']!=key: record('directory_id_mismatch', key=key, path='/'.join(parts), observed=info['marker'])
            else: count['directory_marker_verified']+=1
        else:
            if info['size']!=cipher_size(int(row[4])):
                record('cipher_size_mismatch', key=key, path='/'.join(parts), observed=info['size'], expected=cipher_size(int(row[4])))
            else: count['cipher_size_verified']+=1
            tags = {v.strip('"') for v in ([m[5], m[6]] if m else []) + ([mr[5]] if mr else []) if v not in ('NULL','',None)}
            comparable=[]
            for tag in tags:
                if re.fullmatch(r'sha256-[0-9a-fA-F]{64}',tag): comparable.append(tag[7:].lower()==info['sha256'])
                elif protocol=='S3' and re.fullmatch(r'[0-9a-fA-F]{32}',tag): comparable.append(tag.lower()==info['md5'])
            if not comparable: count['hash_no_comparable_saved_proof']+=1
            elif all(comparable): count['hash_verified']+=1
            else: record('hash_mismatch_or_disagreement',key=key,path='/'.join(parts), tags=sorted(tags))
    for stable, keys in stable_ids.items():
        if len(keys)>1:
            record('duplicate_stable_id',stable=stable, keys=keys)
    for parent, names in children.items():
        by=collections.defaultdict(list)
        for name,key in names: by[name].append(key)
        for name,keys in by.items():
            if len(keys)>1: record('duplicate_name_under_parent',parent=parent,name=name,keys=keys)
    for parent, paths in remote_parents.items():
        if len(paths)>1: record('encrypted_parent_multi_path',parent=parent,paths=sorted(paths))
    for path, info in remote.items():
        if path in known_remote or not path.startswith(root_prefix+'d/') or path.endswith('/dirid.c9r'):
            continue
        # Unknown c9r file or directory entry, no automatic removal. Old directory buckets
        # containing only dirid.c9r are deliberately excluded.
        if path.endswith('.c9r'):
            record('remote_unindexed_entry',path=path, changed=info['changed_during_read'] or info['mtime_ns']>snapshot_ns, size=info['size'])
    for key,q in queue.items():
        record('known_historical_queue', key=key, path=local_paths.get(key), queue=q, wal=wal.get(key), physical_exists=key in expected and (rows[key][3] in remote))
    if finder:
        with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
            futures=[pool.submit(evaluate_item,key,pathlib.Path(path)) for key,path in local_paths.items()]
            states=dict(f.result() for f in concurrent.futures.as_completed(futures))
        observed_paths = {key:pathlib.Path(path) for key,path in local_paths.items() if states[key]['exists'] is True}
        observed_paths['ROOT']=pathlib.Path.home()/'Library/CloudStorage'/('CloudDrive-CD-Live-'+protocol)
        # Resolve missing names via the parent stable ID, never by content or name alone.
        # Ancestor rename is one fault, not every descendant whose full path changed.
        for key in sorted(local_paths, key=lambda k:len(pathlib.Path(local_paths[k]).parts)):
            if key in observed_paths: continue
            row=rows[key]; expected_sid=row[4] if key in dirs else row[5]
            parent=observed_paths.get(row[2])
            if parent is None: continue
            try:
                candidate=parent/row[1]
                candidates=[candidate] if candidate.exists() else list(parent.iterdir())
            except OSError:
                continue
            for candidate in candidates:
                if candidate.is_symlink(): continue
                _, state=evaluate_item(key,candidate)
                sid=state.get('itemIdentifier')
                if state['exists'] is True and sid is not None and sid.strip('"')==expected_sid:
                    observed_paths[key]=candidate; states[key]=state
                    if candidate.name!=row[1]:
                        record('finder_rename_not_in_db',key=key,db_path=local_paths[key],actual_path=str(candidate),state=state)
                    elif str(candidate)!=local_paths[key]:
                        record('finder_ancestor_rename',key=key,db_path=local_paths[key],actual_path=str(candidate))
                    break
        for key, state in states.items():
                row=rows[key]; path=str(observed_paths.get(key,local_paths[key]))
                localonly=meta.get(key,[None]*5)[4]=='localOnly'
                if state['exists'] is not True:
                    record('finder_unverified', key=key,path=path, localonly=localonly, diagnostic=state.get('diagnosticError'));continue
                if state.get('isExcludedFromSync') or state.get('excludedDecoration'):
                    record('finder_excluded',key=key,path=path,db_localonly=localonly);continue
                if localonly:
                    record('finder_localonly_not_excluded',key=key,path=path,state=state)
                count['finder_visible_nonexcluded']+=1
                if state.get('confirmed'): count['finder_upload_confirmed']+=1
                else: record('finder_not_upload_confirmed', key=key,path=path, historical=key in queue,state=state)
                sid=state.get('itemIdentifier'); expected_sid=row[4] if key in dirs else row[5]
                if sid is not None and sid.strip('"')!=expected_sid:
                    record('finder_stable_id_disagreement',key=key,path=path,expected=expected_sid,observed=sid)
                observed_parent=state.get('parentItemIdentifier')
                parent_sid = dirs[row[2]][4] if row[2] in dirs else row[2]
                if observed_parent is not None and normalize_parent(observed_parent.strip('"'))!=parent_sid:
                    record('finder_parent_disagreement',key=key,path=path,expected=parent_sid,observed=observed_parent)
                if key in files and state['size']!=int(row[4]):
                    record('finder_size_disagreement',key=key,path=path,expected=row[4],observed=state['size'])
    return {'counts': dict(count), 'details':dict(details), 'remote_file_count':len(remote)}


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--inventory', required=True, type=pathlib.Path)
    parser.add_argument('--fixture-root', required=True, type=pathlib.Path)
    parser.add_argument('--smb-container',required=True)
    parser.add_argument('--nfs-container',required=True)
    parser.add_argument('--finder', action='store_true', help='Evaluate metadata with fileproviderctl; no hydration')
    parser.add_argument('--workers',type=int,default=6)
    args=parser.parse_args()
    fixture=args.fixture_root.resolve()
    if not str(fixture).startswith('/private/tmp/clouddrive-live-six.'):
        raise SystemExit('Refuse non-isolated fixture')
    data=json.loads(args.inventory.read_text()); snapshot_ns=args.inventory.stat().st_mtime_ns
    if set(data)!=set(PROTOCOLS): raise SystemExit('Expected only five CD-Live protocols')
    start=time.time(); output={}
    roots={'FTP':fixture/'ftp/vault/CD-Live-FTP','S3':fixture/'s3/fixture/CD-Live-S3','WebDAV':fixture/'webdav/CD-Live-WebDAV'}
    for p in PROTOCOLS:
        if p in roots:
            if not roots[p].is_dir() or not roots[p].resolve().is_relative_to(fixture): raise SystemExit('Invalid fixture root')
            scanner=lambda:local_scan(roots[p])
        else: scanner=lambda:container_scan(p,args.smb_container if p=='SMB' else args.nfs_container)
        first=scanner()
        result=scan(p,data[p],first,args.finder,snapshot_ns,max(1,min(args.workers,12)))
        second=scanner()
        result['physical_changed_after_scan']=[key for key in set(first)|set(second) if first.get(key)!=second.get(key)]
        output[p]=result
        print(p,json.dumps(result['counts'],ensure_ascii=False),file=__import__('sys').stderr,flush=True)
    print(json.dumps({'inventory':str(args.inventory),'inventory_mtime_ns':snapshot_ns,'scan_start':start,'scan_finish':time.time(),'protocols':output},ensure_ascii=False,indent=2))

if __name__=='__main__': main()
