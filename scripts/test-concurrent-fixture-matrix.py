#!/usr/bin/env python3
"""Opt-in CD-Live File Provider stress matrix. No production paths; preserves evidence.
Prepare each run on confirmed build, execute with explicit allow-write, verify independently.
Uses POSIX operations through the macOS File Provider namespace (not mock APIs).
"""
from __future__ import annotations
import argparse, concurrent.futures, contextlib, hashlib, importlib.util, json, os, pathlib, re, shutil, sqlite3, subprocess, sys, time, uuid
from collections import Counter

PROTOCOLS=('WebDAV','S3','SMB','FTP','NFS')
SHAPES={
 'single-file':['a.bin'],
 'multiple-files':['a.bin','b.bin','c.bin'],
 'single-directory':['a/root.bin','a/one/two/deep.bin'],
 'multiple-directories':['a/root.bin','a/one/two/deep.bin','b/root.bin','b/one/two/deep.bin'],
 'mixed':['a.bin','b/root.bin','b/one/two/deep.bin','c.bin'],
}
spec=importlib.util.spec_from_file_location('fpdiag',pathlib.Path(__file__).with_name('diagnose-fileprovider-item.py'))
diag=importlib.util.module_from_spec(spec);spec.loader.exec_module(diag)

def root_for(protocol,run):
 if protocol not in PROTOCOLS or not re.fullmatch(r'CD-concurrent-[0-9A-Za-z-]{8,80}',run): raise ValueError('Explicit isolated CD-concurrent-* fixture required')
 base=pathlib.Path.home()/'Library/CloudStorage'/('CloudDrive-CD-Live-'+protocol)
 if not base.is_dir(): raise ValueError('CD-Live test domain unavailable')
 return base/run

def check_rel(root,rel):
 p=pathlib.PurePosixPath(rel)
 if p.is_absolute() or not p.parts or any(x in ('..','.') for x in p.parts): raise ValueError('Unsafe fixture path')
 dst=root/pathlib.Path(*p.parts)
 if root.is_symlink() or any((root/pathlib.Path(*p.parts[:i])).is_symlink() for i in range(1,len(p.parts)+1)): raise ValueError('Refuse symlink')
 return dst

def digest(p):
 h=hashlib.sha256()
 with p.open('rb') as f:
  for chunk in iter(lambda:f.read(1024*1024),b''):h.update(chunk)
 return h.hexdigest()

def data_for(seed,size):return hashlib.shake_256(seed.encode()).digest(size)

def write_sample(root,rel,seed,size,replace=False):
 p=check_rel(root,rel);p.parent.mkdir(parents=True,exist_ok=True)
 data=data_for(seed,size)
 with p.open('wb' if replace else 'xb') as f:f.write(data);f.flush();os.fsync(f.fileno())
 return {'sha256':hashlib.sha256(data).hexdigest(),'size':size}

def state(path):
 try:return diag.evaluate(path)
 except Exception as e:return {'path':str(path),'confirmed':False,'diagnosticError':str(e)}

def stable(st):return (st.get('itemIdentifier') or '').strip('"')

def states(root,rels,workers=4):
 keys=list(dict.fromkeys(rels))
 with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as e:
  vals=list(e.map(lambda rel:state(check_rel(root,rel)),keys))
 return dict(zip(keys,vals))

def wait_confirmed(root,rels,timeout):
 end=time.monotonic()+timeout; history=[]
 while True:
  obs=states(root,rels); pending=[p for p,s in obs.items() if not s.get('confirmed') or s.get('isExcludedFromSync') is not False]
  history.append({'at':time.time(),'pending':pending})
  if not pending or time.monotonic()>=end:return obs,history
  time.sleep(.7)

def all_dirs(files):
 return sorted({str(q) for x in files for q in pathlib.PurePosixPath(x).parents if str(q)!='.'})

def persist(path,data):
 path.parent.mkdir(parents=True,exist_ok=True)
 tmp=path.parent/(path.name+'.'+uuid.uuid4().hex+'.tmp');tmp.write_text(json.dumps(data,ensure_ascii=False,indent=2));os.replace(tmp,path)

def ensure_write(args):
 if not args.allow_write:raise SystemExit('Fixture writes require --allow-write after confirmed build')

def physical_inventory(args):
 if not args.fixture_root:return None
 spec=importlib.util.spec_from_file_location('live_scan',pathlib.Path(__file__).with_name('scan-live-fixture-consistency.py'))
 scanner=importlib.util.module_from_spec(spec);spec.loader.exec_module(scanner)
 root=args.fixture_root.resolve()
 if not str(root).startswith('/private/tmp/clouddrive-live-six.'):raise ValueError('Refuse non-isolated fixture root')
 p=args.protocol
 folders={'FTP':root/'ftp/vault/CD-Live-FTP','S3':root/'s3/fixture/CD-Live-S3','WebDAV':root/'webdav/CD-Live-WebDAV'}
 if p in folders:
  path=folders[p];assert path.is_dir() and path.resolve().is_relative_to(root)
  return scanner.local_scan(path)
 container=args.smb_container if p=='SMB' else args.nfs_container
 if not container:raise ValueError('Explicit isolated container required')
 return scanner.container_scan(p,container)

def queue_evidence(args,observations,former=None,history=False):
 # Exact per-fixture stable identities and both queue tracks. Never infer
 # no queue solely from Finder decorations. SQLite handles are read-only;
 # database directory must describe the expected disposable CD-Live vault.
 helper=getattr(args,'history_helper',None) if history else getattr(args,'queue_helper',None)
 if history and not helper:return {'available':False,'reason':'--history-helper required for terminal retirement evidence'}
 if helper:
  try:
   payload={'protocol':args.protocol,'run':args.run,'observations':{rel:stable(st) for rel,st in observations.items()},'former':former or {}}
   if history:payload['faultHistory']=True
   proc=subprocess.run([str(helper)],input=json.dumps(payload),text=True,capture_output=True,timeout=15)
   result=json.loads(proc.stdout)
   if not isinstance(result,dict) or result.get('available') is not True:return {'available':False,'reason':str(result.get('reason','helper failed'))}
   if proc.returncode!=0:return {'available':False,'reason':'queue helper failed'}
   return result
  except Exception as error:return {'available':False,'reason':str(error)}
 if not args.vault_db_directory:return {'available':False,'reason':'--vault-db-directory or --queue-helper required'}
 directory=args.vault_db_directory.resolve()
 def connect(name):
  path=directory/name
  if not path.is_file() or path.is_symlink():raise ValueError('Missing/read-protected database '+name)
  db=sqlite3.connect(path.as_uri()+'?mode=ro',uri=True,timeout=1)
  db.row_factory=sqlite3.Row
  return db
 try:
  with contextlib.closing(connect('vfs.db')) as vfs, contextlib.closing(connect('sync_queue.db')) as queue, contextlib.closing(connect('sync_v2.db')) as wal:
   vault=vfs.execute('SELECT vault_id,base_path FROM vault_info').fetchall()
   if len(vault)!=1 or pathlib.PurePosixPath(vault[0]['base_path']).name!='CD-Live-'+args.protocol:raise ValueError('Not the requested isolated CD-Live vault')
   vid=vault[0]['vault_id'];out={}
   for rel,st in observations.items():
    sid=stable(st)
    if not sid:out[rel]={'known':False};continue
    mapped=vfs.execute('SELECT current_id FROM item_identities WHERE stable_id=?',(sid,)).fetchall()
    if former and rel in former:
     old=former[rel]
     if not old.get('known') or old.get('stable_id')!=sid:out[rel]={'known':False};continue
     oid=old['object_id']
    else:
     if len(mapped)!=1 or not mapped[0]['current_id']:out[rel]={'known':False};continue
     oid=mapped[0]['current_id']
    legacy=[dict(r) for r in queue.execute('SELECT id,started_at,retry_count,source_stable_id FROM sync_queue WHERE file_id=? AND (vault_id=? OR vault_id IS NULL) ORDER BY id',(oid,vid))]
    current=[dict(r) for r in wal.execute("""SELECT operation_id,phase,retry_count FROM sync_operations_wal WHERE vault_id=? AND object_id=? AND phase NOT IN ('succeeded','cancelled') AND NOT (phase='failed' AND COALESCE(last_error_code,'')='superseded-by-delete')""",(vid,oid))]
    attempts=[];links=[]
    if current:
     try:
      attempts=[dict(r) for r in wal.execute("""SELECT operation_id,attempted,state,source_stable_id FROM sync_namespace_acceptances WHERE vault_id=? AND object_id=? AND state NOT IN ('confirmed','cancelled') ORDER BY operation_id""",(vid,oid))]
     except sqlite3.Error:attempts=[]
     try:
      links=[dict(r) for r in queue.execute('SELECT l.wal_operation_id,l.legacy_item_id FROM sync_wal_legacy_links l JOIN sync_queue q ON q.id=l.legacy_item_id WHERE q.file_id=? AND (q.vault_id=? OR q.vault_id IS NULL) ORDER BY l.legacy_item_id',(oid,vid))]
     except sqlite3.Error:links=[]
    out[rel]={'known':True,'stable_id':sid,'object_id':oid,'legacy':legacy,'wal':current,'authority':attempts,'links':links}
   return {'available':True,'rows':out}
 except Exception as error:return {'available':False,'reason':str(error)}

def no_queue(evidence,paths):
 rows=evidence.get('rows',{})
 return evidence.get('available') is True and all(rows.get(p,{}).get('known') and not rows[p]['legacy'] and not rows[p]['wal'] and not rows[p].get('authority') for p in paths)

def pre_dispatch_proven(evidence,paths):
 rows=evidence.get('rows',{})
 # Positive never-attempted evidence is required, including both exact queue
 # tracks. A synthetic hold or isUploaded=false alone cannot prove this phase.
 for p in paths:
  r=rows.get(p,{})
  if not r.get('known') or not r['legacy'] or not r['wal'] or not r['authority']:return False
  if any(x['started_at'] is not None or x['retry_count']!=0 for x in r['legacy']):return False
  if any(x['retry_count']!=0 or x['phase'] in ('sending','failed','blocked','retrying','uploading') for x in r['wal']):return False
  if any(x['attempted']!=0 or x['source_stable_id']!=r['stable_id'] for x in r['authority']):return False
  if any(x['source_stable_id']!=r['stable_id'] for x in r['legacy']):return False
  ids={x['operation_id'] for x in r['wal']};legacyids={x['id'] for x in r['legacy']}
  if ids!={x['operation_id'] for x in r['authority']} or ids!={x['wal_operation_id'] for x in r['links']} or legacyids!={x['legacy_item_id'] for x in r['links']}:return False
 return evidence.get('available') is True

def ciphertext_size(clear):return 68+clear+((clear+32767)//32768)*28

def matching_ciphertext(inventory,sizes):
 matched={str(n):[] for n in sizes}
 for path,row in inventory.items():
  if not path.endswith('.c9r') or pathlib.PurePosixPath(path).name in ('dir.c9r','dirid.c9r'):continue
  for n in sizes:
   if row['size']==ciphertext_size(n):matched[str(n)].append({'path':path,'sha256':row['sha256'],'changed_during_read':row['changed_during_read']})
 return matched

def prepare(args,root):
 ensure_write(args)
 if root.exists() or args.manifest.exists():raise SystemExit('Refuse an existing fixture or manifest')
 # Deliberate independent sample sizes: protocol+run-derived base separates new fixtures.
 base=130000+int(hashlib.sha256((args.protocol+args.run).encode()).hexdigest()[:6],16)%700000
 manifest={'protocol':args.protocol,'run':args.run,'created_at':time.time(),'source':{},'groups':{},'next_size':base,'operation':args.operation,'shape':args.shape,'large':args.large}
 root.mkdir()
 groups=SHAPES if args.shape=='all' else {args.shape:SHAPES[args.shape]}
 if args.large: groups={'large':['d'+str(i)+'/payload.bin' for i in range(4)]}
 for mode in ('move','copy') if args.operation=='all' else (args.operation,):
  for shape,paths in groups.items():
   group=mode+'-'+shape; manifest['groups'][group]={'mode':mode,'shape':shape,'files':[]}
   check_rel(root,group+'/CD终点').mkdir(parents=True)
   for rel in paths:
    path=group+'/CD起点/'+rel
    size=(8*1024*1024 if args.large else 0)+manifest['next_size'];manifest['next_size']+=113
    info=write_sample(root,path,args.run+'|'+path,size)
    manifest['source'][path]=info;manifest['groups'][group]['files'].append(path)
 # Same-name replacement generations and independent subtree are separate from copies/moves.
 check_rel(root,'generations').mkdir();check_rel(root,'independent').mkdir()
 persist(args.manifest,manifest)
 print(json.dumps({'root':str(root),'files':len(manifest['source']),'groups':list(manifest['groups'])},ensure_ascii=False),flush=True)

def validate_manifest(args):
 m=json.loads(args.manifest.read_text())
 if (m['protocol'],m['run'])!=(args.protocol,args.run):raise ValueError('Manifest does not match fixture')
 return m

def baseline(args,root,m):
 rels=list(m['source'])+all_dirs(m['source'])+[g+'/CD终点' for g in m['groups']]+['generations','independent']
 obs,hist=wait_confirmed(root,rels,args.timeout)
 errors=[]
 for rel,info in m['source'].items():
  p=check_rel(root,rel)
  if p.stat().st_size!=info['size'] or digest(p)!=info['sha256']:errors.append('Baseline content mismatch '+rel)
 for rel,s in obs.items():
  if not s.get('confirmed') or s.get('isExcludedFromSync') is not False or not stable(s):errors.append('Baseline not confirmed/nonexcluded '+rel)
 q1=queue_evidence(args,obs);q2=queue_evidence(args,obs)
 if q1!=q2 or not no_queue(q1,rels):errors.append('Clean baseline requires stable no-queue evidence for both tracks: '+str(q1.get('reason','unresolved or changing queue')))
 m['baseline']={'observations':obs,'history':hist,'errors':errors,'queue_evidence':q1}
 physical=physical_inventory(args)
 if physical is None: raise SystemExit('Baseline requires explicit isolated physical fixture evidence')
 if physical is not None:
  sizes={info['size'] for info in m['source'].values()};matched=matching_ciphertext(physical,sizes)
  m['baseline']['physical_matches']=matched
  for n,rows in matched.items():
   if len(rows)!=1 or any(row['changed_during_read'] for row in rows):errors.append('Physical size fingerprint ambiguous or missing '+n)
 persist(args.manifest,m)
 print(json.dumps({'baseline_errors':errors,'baseline_count':len(obs),'time':time.time()},ensure_ascii=False),flush=True)
 return not errors

def df_free(path):
 s=os.statvfs(path);return {'free':s.f_bavail*s.f_frsize,'block_size':s.f_frsize}

def disk_tree(path):
 rows=[]
 for base,dirs,files in os.walk(path,followlinks=False):
  for file in files:
   p=pathlib.Path(base,file);s=p.lstat();rows.append((s.st_size,s.st_blocks*512))
 return {'files':len(rows),'logical_bytes':sum(x[0] for x in rows),'allocated_blocks_bytes':sum(x[1] for x in rows)}

def run_operation(args,root,m):
 ensure_write(args)
 if m.get('baseline',{}).get('errors')!=[]:raise SystemExit('Baseline must be complete first')
 if 'execution' in m:raise SystemExit('Refusing to re-execute a mutated fixture; verify existing evidence')
 expected=dict(m['source']); deleted=[]; identities={}; events=[]; execution={'started_at':time.time(),'expected':expected,'deleted':deleted,'identity_rules':identities,'events':events,'pending':{},'problems':[]}
 m['execution']=execution;persist(args.manifest,m)
 # m['expected'] follows only completed local operations; if operation fails preserve fixture/evidence.
 def event(kind, **fields):events.append({'sequence':len(events)+1,'recorded_at':time.time(),'monotonic_ns':time.monotonic_ns(),'kind':kind,**fields});persist(args.manifest,m)
 def new(rel, replace=False):
  size=m['next_size'];m['next_size']+=113
  expected[rel]=write_sample(root,rel,args.run+'|'+rel+'|'+str(size),size,replace=replace)
  event('replace' if replace else 'create',path=rel,size=size)
 def remove(rel):
  check_rel(root,rel).unlink();expected.pop(rel,None);deleted.append(rel);event('delete',path=rel)
 def rename(old,newpath):
  check_rel(root,old).rename(check_rel(root,newpath))
  if old in expected:expected[newpath]=expected.pop(old)
  deleted.append(old);event('rename',source=old,target=newpath)
 def observe(gen,paths):
  obs=states(root,paths);execution['pending'][gen]=obs
  event('state_observed',generation=gen,pending=[p for p,s in obs.items() if s.get('isUploaded') is False or s.get('isUploading') is True])
  return obs
 for group,desc in m['groups'].items():
  mode=desc['mode'];source=check_rel(root,group+'/CD起点');target=check_rel(root,group+'/CD终点')
  starts={str(pathlib.PurePosixPath(path).relative_to(group+'/CD起点').parts[0]) for path in desc['files']}
  before={'free':df_free(root),'source':disk_tree(source),'target':disk_tree(target)};ts=time.monotonic()
  for top in sorted(starts):
   a=source/top;b=target/top
   if b.exists():raise ValueError('Target already exists')
   if mode=='move':a.rename(b)
   else:subprocess.run(['/bin/cp','-cR',str(a),str(b)],check=True,timeout=args.timeout)
  for old in desc['files']:
   dst=old.replace('/CD起点/','/CD终点/',1);expected[dst]=m['source'][old]
   identities[dst]={'baseline':stable(m['baseline']['observations'][old]),'rule':'same' if mode=='move' else 'different'}
   if mode=='move':expected.pop(old,None);deleted.append(old)
  for path in all_dirs(desc['files']):
   if path.startswith(group+'/CD起点/'):
    dst=path.replace('/CD起点/','/CD终点/',1); identities[dst]={'baseline':stable(m['baseline']['observations'][path]),'rule':'same' if mode=='move' else 'different'}
  event('group_local_operation',group=group,mode=mode,elapsed=time.monotonic()-ts,before=before,after={'free':df_free(root),'source':disk_tree(source),'target':disk_tree(target)})
  target_files=[r.replace('/CD起点/','/CD终点/',1) for r in desc['files']]
  observe(group,target_files+list({group+'/CD终点/'+top for top in starts}))
  if args.large:continue
  # Real File Provider callbacks after local copy/move, before waiting for remote.
  # If pending was never observed, this run is sequential coverage, not concurrent proof.
  new(group+'/CD终点/added/child.bin')
  if mode=='copy':new(desc['files'][0],replace=True)
  new(target_files[0],replace=True)
  if len(target_files)>1:
   old=target_files[1]; dst=str(pathlib.PurePosixPath(old).with_name('renamed-'+pathlib.PurePosixPath(old).name));rename(old,dst);identities[dst]=identities.pop(old)
  if len(target_files)>2:
   old=target_files[-1];remove(old);identities.pop(old,None)
  new('independent/'+group+'.bin')
  # Two files repeatedly rebuilt inside the just-created or moved target,
  # interleaved with an independent path. No wall clock is used as identity.
  for generation in ('A','B','C','D'):
   for lane in ('repeat-x.bin','repeat-y.bin'):
    rel=group+'/CD终点/added/'+lane
    new(rel);obs=observe(group+'-'+lane+'-'+generation,[rel])
    entry={'generation':generation,'id':stable(obs[rel]),'state':obs[rel],'hash':expected[rel]['sha256']}
    execution.setdefault('same_name_generations',{}).setdefault(rel,[]).append(entry)
   new('independent/'+group+'.bin',replace=True)
   if generation!='D':
    for lane in ('repeat-y.bin','repeat-x.bin'):
     rel=group+'/CD终点/added/'+lane;remove(rel);deleted.remove(rel)
  event('dependent_mutations_finished',group=group)
 if not args.large:
  # Separate root-level lanes control for ancestor-dependent effects.
  for generation in ('A','B','C','D'):
   for lane in ('repeated.bin','repeated-alt.bin'):
    rel='generations/'+lane;new(rel);obs=observe('generation-'+lane+'-'+generation,[rel])
    execution.setdefault('same_name_generations',{}).setdefault(rel,[]).append({'generation':generation,'id':stable(obs[rel]),'state':obs[rel],'hash':expected[rel]['sha256']})
   if generation!='D':
    for lane in ('repeated-alt.bin','repeated.bin'):
     rel='generations/'+lane;remove(rel);deleted.remove(rel)
 if not args.large:
  # New files, whole directories and mixed sets, accepted locally before any
  # dispatch. A fault-window controller may hold remote transport; without
  # captured non-attempt evidence these rows are explicitly uncovered.
  execution['pre_dispatch_cases']={}
  for shape,paths in (SHAPES if args.shape=='all' else {args.shape:SHAPES[args.shape]}).items():
   for action in ('delete','modify','rename'):
    label=shape+'-'+action;prefix='pre-dispatch/'+label
    files=[prefix+'/'+rel for rel in paths]
    for rel in files:new(rel)
    observed_paths=list(files)+[prefix]+[r for r in all_dirs(files) if r.startswith(prefix+'/')]
    first=observe('pre-dispatch-'+label,observed_paths)
    q=queue_evidence(args,first);qcheck=queue_evidence(args,first)
    case={'action':action,'shape':shape,'initial':first,'queue':q,'never_dispatched_proven':q==qcheck and pre_dispatch_proven(q,observed_paths),'directories':[r for r in observed_paths if r not in files]}
    execution['pre_dispatch_cases'][label]=case;persist(args.manifest,m)
    tops=sorted({str(pathlib.PurePosixPath(r).relative_to(prefix).parts[0]) for r in files})
    if action=='delete':
     for top in tops:
      rel=prefix+'/'+top;p=check_rel(root,rel)
      if p.is_dir():
       # Only fixture paths created above, never a production folder or symlink.
       shutil.rmtree(p)
       for old in list(expected):
        if old.startswith(rel+'/'):expected.pop(old);deleted.append(old)
       deleted.extend(x for x in observed_paths if x==rel or x.startswith(rel+'/'))
       event('delete_fixture_subtree',path=rel)
      else:remove(rel)
    elif action=='modify':
     for rel in observed_paths:
      if stable(first[rel]):identities[rel]={'baseline':stable(first[rel]),'rule':'same'}
     for rel in files:new(rel,replace=True)
    else:
     for top in tops:
      old=prefix+'/'+top;dest=prefix+'/relocated-'+top
      # Rename a top-level file or a whole nested directory, preserve all
      # descendant paths with exact stable IDs captured before the operation.
      check_rel(root,old).rename(check_rel(root,dest))
      for rel in observed_paths:
       if rel==old or rel.startswith(old+'/'):
        target=dest+rel[len(old):];deleted.append(rel)
        if rel in expected:expected[target]=expected.pop(rel)
        if stable(first[rel]):identities[target]={'baseline':stable(first[rel]),'rule':'same'}
      event('rename_fixture_subtree',source=old,target=dest)
    event('pre_dispatch_case_finished',case=label)
 execution['local_finished_at']=time.time();persist(args.manifest,m)
 print(json.dumps({'executed':True,'groups':len(m['groups']),'events':len(events)},ensure_ascii=False),flush=True)

def retired_source_targets(m):
 # Track explicit removals of a previously confirmed source owner. An old
 # moved/renamed presentation is not by itself authorization to retire it.
 e=m['execution'];b=m.get('baseline',{});rows=b.get('queue_evidence',{}).get('rows',{})
 deaths={x['path'] for x in e['events'] if x.get('kind')=='delete'}
 result={}
 for rel,entry in m['source'].items():
  group=pathlib.PurePosixPath(rel).parts[0]
  if m['groups'][group]['mode']!='move':continue
  dest=rel.replace('/CD起点/','/CD终点/',1)
  if dest not in deaths or dest in e['expected']:continue
  before=b.get('physical_matches',{}).get(str(entry['size']),[])
  result[rel]={'row':rows.get(rel,{}),'observation':b.get('observations',{}).get(rel,{}),
               'physical_path':before[0]['path'] if len(before)==1 else None,'final_path':dest}
 return result

def terminal_delete_proven(row,prior):
 expected=prior['row'];h=row.get('exact_history',{});sid=expected.get('stable_id')
 if not sid or not row.get('known') or row.get('stable_id')!=sid or row.get('object_id')!=expected.get('object_id') or not h.get('baseline_object_corroborated'):return False
 if h.get('current_identity')!=[{'current_id':None}] or not any(x.get('stable_id')==sid for x in h.get('finder_retirement',[])):return False
 origin=prior.get('physical_path')
 if not origin:return False
 authorities=h.get('authority',[])
 # A direct typed delete targets the baseline path. A changed target needs
 # its own exact successful predecessor MOVE for the same stable owner.
 for op in authorities:
  target=op.get('current_target_path')
  if (op.get('source_stable_id')!=sid or op.get('operation_type')!='delete'
      or op.get('state')!='confirmed' or op.get('wal_phase')!='succeeded'
      or op.get('attempted')!=1 or op.get('wal_target_path')!=target):continue
  if target==origin or any(move.get('source_stable_id')==sid and move.get('operation_type')=='move'
       and move.get('state')=='confirmed' and move.get('wal_phase')=='succeeded'
       and move.get('accepted_source_path')==origin and move.get('current_target_path')==target
       and isinstance(move.get('sequence'),int) and isinstance(op.get('sequence'),int)
       and move['sequence']<op['sequence'] for move in authorities):return True
 # A settled ordinary DELETE has no typed namespace acceptance. An exact
 # WAL receipt still qualifies when stable ID, baseline logical object and
 # strong baseline path all agree; no object-only/tombstone guess is allowed.
 for obj in h.get('objects',[]):
  if obj.get('object_id')!=expected.get('object_id'):continue
  for op in obj.get('exact_wal',[]):
   if (op.get('operation_type')=='delete' and op.get('phase')=='succeeded'
       and op.get('source_stable_id')==sid and op.get('target_path')==origin
       and bool(op.get('generation')) and bool(op.get('expected_base_etag'))
       and not str(op['expected_base_etag']).lower().startswith('w/')):return True
 return False

def wait_final_convergence(sample,timeout,interval=3,monotonic=time.monotonic,sleep=time.sleep):
 # Acceptance requires two *distinct* observations with identical exact
 # physical/queue evidence separated by the sampling interval.
 end=monotonic()+timeout;previous=None;history=[]
 while True:
  result=sample();proof=result['proof'];plain=result['summary']
  history.append(plain)
  if plain['ready'] and previous is not None and proof==previous:return result,history,True
  previous=proof if plain['ready'] else None
  remaining=end-monotonic()
  if remaining<interval:return result,history,False
  sleep(interval)

def verify(args,root,m):
 e=m.get('execution');assert e is not None,'Execute first'
 if not args.fixture_root: raise SystemExit('Verification requires explicit isolated physical fixture evidence')
 expected=e['expected']; rels=list(expected)+all_dirs(expected)+list(e['identity_rules'])+[r for c in e.get('pre_dispatch_cases',{}).values() for r in c['directories'] if r not in e['deleted']]
 obs,hist=wait_confirmed(root,rels,args.timeout)
 errors=[]; uncovered=[]
 cold_targets=[rel for rel in expected if '/CD终点/' in rel or rel.startswith('pre-dispatch/')]
 cold_initial={rel:check_rel(root,rel).lstat().st_blocks if check_rel(root,rel).exists() else None for rel in cold_targets}
 if not args.cold or any(v!=0 for v in cold_initial.values()):uncovered.append('Cold download gate: explicitly evict confirmed test targets, then --cold requires zero allocated blocks before reading')
 for rel,info in expected.items():
  try:
   p=check_rel(root,rel)
   if p.stat().st_size!=info['size'] or digest(p)!=info['sha256']:errors.append('Content mismatch '+rel)
  except Exception as ex:errors.append('Missing/unreadable '+rel+': '+str(ex))
 for rel in e['deleted']:
  if rel not in expected and check_rel(root,rel).exists():errors.append('Deleted/old path exists '+rel)
 for rel,rule in e['identity_rules'].items():
  sid=stable(obs.get(rel,{}));prev=rule['baseline']
  if not sid or not prev or (sid==prev)!=(rule['rule']=='same'):errors.append('Stable identity mismatch '+rel)
 for rel,s in obs.items():
  if not s.get('confirmed') or s.get('isExcludedFromSync') is not False:errors.append('Not uploaded/nonexcluded '+rel+' '+str(s.get('uploadingError') or s.get('diagnosticError') or 'pending'))
 for rel,gen in e.get('same_name_generations',{}).items():
  ids=[g['id'] for g in gen if g['id']]
  if len(ids)!=len(set(ids)):errors.append('Same-name generations reused stable identity '+rel)
  if len(ids)<4:uncovered.append('Generation stable ID observation incomplete '+rel)
  final=stable(obs.get(rel,{}))
  old=[g['id'] for g in gen[:-1] if g['id']]
  if final and final in old:errors.append('Old identity became current '+rel)
  if gen[-1]['id'] and final!=gen[-1]['id']:errors.append('Latest generation stable identity changed '+rel)
 retired=retired_source_targets(m)
 former={};former_obs={}
 for case in e.get('pre_dispatch_cases',{}).values():
  for rel,old in case['queue'].get('rows',{}).items():
   if rel in e['deleted'] and rel not in expected:
    former[rel]=old;former_obs[rel]=case['initial'][rel]
 for rel,item in retired.items():
  former[rel]=item['row'];former_obs[rel]=item['observation']
 counts=Counter(info['size'] for info in expected.values())
 known_sizes=set(counts)|{info['size'] for info in m['source'].values()}|{row['size'] for row in e['events'] if 'size' in row}
 def sample_final():
  q=queue_evidence(args,obs);f=queue_evidence(args,former_obs,former) if former else {'available':True,'rows':{}}
  try:sample=physical_inventory(args);scan_failure=None
  except FileNotFoundError as exc:sample=None;scan_failure=type(exc).__name__
  matches=matching_ciphertext(sample,known_sizes) if sample is not None else {}
  counts_off=sorted([{'size':int(n),'expected':counts[int(n)],'observed':len(rows),'changed':any(r['changed_during_read'] for r in rows)}
                     for n,rows in matches.items() if len(rows)!=counts[int(n)] or any(r['changed_during_read'] for r in rows)],key=lambda x:x['size'])
  known_former=[p for p,r in former.items() if r.get('known') and stable(former_obs[p])]
  old_present=sorted(p for p,r in retired.items() if r['physical_path'] is not None and sample is not None and r['physical_path'] in sample)
  current_empty=no_queue(q,rels);former_empty=no_queue(f,known_former)
  summary={'at':time.time(),'ready':sample is not None and not counts_off and not old_present and current_empty and former_empty,
           'physical_mismatches':counts_off,'known_retired_paths_still_present':old_present,'current_queue_empty':current_empty,
           'known_former_queue_empty':former_empty,'unidentified_old_rows':len(former)-len(known_former),'physical_scan_failure':scan_failure}
  # Sort per-size matches because SMB/NFS file enumeration order is not evidence.
  canonical={n:sorted(rs,key=lambda r:r['path']) for n,rs in matches.items()}
  return {'proof':(q,f,canonical),'summary':summary,'physical':sample,'matches':matches,'current':q,'former':f}
 sample,convergence,settled=wait_final_convergence(sample_final,getattr(args,'settle_timeout',45))
 if 'verification' in e:
  previous=e['verification']
  e.setdefault('previous_verification_summaries',[]).append({k:previous[k] for k in ('errors','uncovered','finished_at','passed') if k in previous})
 e['final_convergence']={'samples':convergence,'passed':settled}
 physical=sample['physical'];matched=sample['matches'];qfinal1=sample['current'];f1=sample['former']
 if not settled:uncovered.append('Final scoped physical/current/former queue evidence did not converge twice before timeout')
 if physical is not None:
  e['physical_matches']=matched
  for n,rows in matched.items():
   if len(rows)!=counts[int(n)] or any(row['changed_during_read'] for row in rows):errors.append('Physical ciphertext count/scan changed for clear size '+n+' expected='+str(counts[int(n)])+' actual='+str(len(rows)))
  baseline=m.get('baseline',{}).get('physical_matches')
  if baseline is None:uncovered.append('No baseline physical fingerprint; relocation hash stability unproven')
  else:
   for src,info in m['source'].items():
    group=pathlib.PurePosixPath(src).parts[0];mode=m['groups'][group]['mode'];dest=src.replace('/CD起点/','/CD终点/',1)
    if mode=='move' and (dest not in expected or expected[dest]!=info):
     # Explicit target edits/renames/deletes change the selected object's expectation.
     renamed=[r['target'] for r in e['events'] if r['kind']=='rename' and r['source']==dest]
     if renamed:dest=renamed[-1]
    if mode=='move' and expected.get(dest)==info:
     old=baseline.get(str(info['size']),[]);new=matched.get(str(info['size']),[])
     if len(old)!=1 or len(new)!=1 or old[0]['sha256']!=new[0]['sha256']:errors.append('Unmodified move ciphertext hash differs '+dest)
     else:
      # A descendant retains its directory UUID/hash bucket after an ancestor MOVE.
      # A separately recorded filename rename changes only its ciphertext basename.
      original_target=src.replace('/CD起点/','/CD终点/',1)
      explicit_rename=any(r['kind']=='rename' and r['source']==original_target and r['target']==dest for r in e['events'])
      old_path=pathlib.PurePosixPath(old[0]['path']);new_path=pathlib.PurePosixPath(new[0]['path'])
      top_level=len(pathlib.PurePosixPath(src).parts)==3
      if (old_path.parent!=new_path.parent)!=top_level:errors.append('Unexpected ciphertext parent bucket relocation for '+dest)
      if explicit_rename and old_path.name==new_path.name:errors.append('Explicit rename did not change ciphertext basename for '+dest)
      if not top_level and not explicit_rename and old_path.name!=new_path.name:errors.append('Unchanged descendant ciphertext basename differs for '+dest)
  e['problems'].append('Physical unique-size fingerprint is fixture-only, not path cryptographic proof; cold roundtrip and logical ID scan remain separate gates')
 else:uncovered.append('Physical remote confirmation missing')
 if not no_queue(qfinal1,rels):uncovered.append('Final no-queue proof missing; Finder confirmed is insufficient')
 # Size/hash alone cannot prove directory placement: a stale pointer can still
 # resolve descendant bytes. Compare each moved/copied top-level directory to
 # the independently created target sibling by canonical UUID, not name/hash.
 if physical is not None and not args.large:
  def pointer_bucket(rel):
   row=qfinal1.get("rows",{}).get(rel,{})
   if not row.get("known"):return None
   pointers=[pathlib.PurePosixPath(path) for path,r in physical.items() if r.get("marker") is not None and r["marker"].strip()==row["object_id"]]
   if len(pointers)!=1 or physical[str(pointers[0])].get("changed_during_read"):return None
   return pointers[0].parent.parent
  e["directory_pointer_placement"]={}
  for group,desc in m["groups"].items():
   target_bucket=pointer_bucket(group+"/CD终点/added")
   for rel in all_dirs(desc["files"]):
    if len(pathlib.PurePosixPath(rel).parts)!=3:continue
    dest=rel.replace("/CD起点/","/CD终点/",1);actual=pointer_bucket(dest)
    e["directory_pointer_placement"][dest]={"target_sibling_bucket":str(target_bucket) if target_bucket else None,"actual_bucket":str(actual) if actual else None}
    if target_bucket is None or actual is None:uncovered.append("Directory pointer exact target sibling evidence missing "+dest)
    elif actual!=target_bucket:errors.append("Directory pointer resides outside expected target bucket "+dest)
    before=m["baseline"]["queue_evidence"].get("rows",{}).get(rel,{})
    after=qfinal1.get("rows",{}).get(dest,{})
    if not before.get("known") or not after.get("known"):uncovered.append("Directory canonical UUID proof missing "+dest)
    elif (before["object_id"]==after["object_id"])!=(desc["mode"]=="move"):errors.append("Directory canonical UUID mismatch "+dest)
 for label,case in e.get('pre_dispatch_cases',{}).items():
  if not case['never_dispatched_proven']:uncovered.append('Never-dispatched exact queue state not observed for '+label)
  if any(not stable(st) or st.get('isExcludedFromSync') is not False for st in case['initial'].values()):uncovered.append('Initial stable identity/nonexcluded proof missing for '+label)
 for label,case in e.get('pre_dispatch_cases',{}).items():
  if physical is not None:
   for rel in case['directories']:
    old=case['queue'].get('rows',{}).get(rel,{})
    if not old.get('known'):uncovered.append('Physical directory pointer identity unavailable '+rel);continue
    markers=[r for r in physical.values() if r.get('marker') is not None and r['marker'].rstrip('\r\n')==old['object_id']]
    expected_marker=0 if case['action']=='delete' and rel in e['deleted'] else 1
    if len(markers)!=expected_marker or any(r.get('changed_during_read') for r in markers):errors.append('Physical directory pointer count mismatch '+rel)
 if former:
  if not no_queue(f1,former):uncovered.append('Retired or renamed old owner still has unresolved queue evidence')
  e['former_queue_evidence']=f1
 if retired:
  terminal_obs={rel:former_obs[rel] for rel in retired}
  terminal_former={rel:former[rel] for rel in retired}
  terminal1=queue_evidence(args,terminal_obs,terminal_former,history=True)
  terminal2=queue_evidence(args,terminal_obs,terminal_former,history=True)
  e['retired_terminal_evidence']=terminal1
  for rel,prior in retired.items():
   row=terminal1.get('rows',{}).get(rel,{})
   if terminal1!=terminal2 or not terminal_delete_proven(row,prior):
    uncovered.append('Exact terminal DELETE receipt unavailable '+rel)
 e['final_queue_evidence']=qfinal1
 pending_observed=[g for g,v in e['pending'].items() if any(s.get('isExcludedFromSync') is False and (s.get('isUploaded') is False or s.get('isUploading') is True) for s in v.values())]
 for group in m['groups']:
  if group not in pending_observed:uncovered.append('Concurrent window not observed for '+group)
 e['verification']={'observations':obs,'history':hist,'errors':errors,'uncovered':uncovered,'cold_initial_blocks':cold_initial,'finished_at':time.time(),'confirmed_count':sum(s.get('confirmed') is True and s.get('isExcludedFromSync') is False for s in obs.values()),'expected_count':len(set(rels)),'pending_observed_groups':pending_observed,'passed':not errors and not uncovered}
 persist(args.manifest,m)
 print(json.dumps({'errors':errors,'uncovered':uncovered,'passed':not errors and not uncovered,'confirmed':e['verification']['confirmed_count'],'pending_observed_groups':e['verification']['pending_observed_groups'],'elapsed_remote_confirmation':e['verification']['finished_at']-e['local_finished_at'],'limits':e['problems']},ensure_ascii=False),flush=True)
 return not errors and not uncovered

def main():
 a=argparse.ArgumentParser(description=__doc__);a.add_argument('phase',choices=['prepare','baseline','execute','verify']);a.add_argument('--protocol',required=True,choices=PROTOCOLS);a.add_argument('--run',required=True);a.add_argument('--manifest',required=True,type=pathlib.Path);a.add_argument('--shape',choices=['all',*SHAPES],default='all');a.add_argument('--operation',choices=['all','move','copy'],default='all');a.add_argument('--large',action='store_true');a.add_argument('--timeout',type=int,default=180);a.add_argument('--allow-write',action='store_true');a.add_argument('--cold',action='store_true',help='Require target blocks zero before content read');a.add_argument('--fixture-root',type=pathlib.Path);a.add_argument('--smb-container');a.add_argument('--nfs-container');a.add_argument('--vault-db-directory',type=pathlib.Path,help='Exact CD-Live vault database directory for read-only queue/WAL proof');a.add_argument('--queue-helper',type=pathlib.Path,help='Signed read-only exact five-vault queue evidence helper');a.add_argument('--history-helper',type=pathlib.Path,help='Signed read-only exact terminal history helper');a.add_argument('--settle-timeout',type=float,default=45,help='Separate seconds to observe final physical and queue convergence');args=a.parse_args()
 root=root_for(args.protocol,args.run)
 if args.phase=='prepare':prepare(args,root);return 0
 m=validate_manifest(args)
 if args.phase=='baseline':return 0 if baseline(args,root,m) else 1
 if args.phase=='execute':run_operation(args,root,m);return 0
 return 0 if verify(args,root,m) else 1
if __name__=='__main__':sys.exit(main())
