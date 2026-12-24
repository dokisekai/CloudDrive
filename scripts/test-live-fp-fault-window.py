#!/usr/bin/env python3
"""Case-at-a-time deterministic CD-Live FP queue evidence. No service control.
Prepare clean baseline; start a dedicated externally authorized blocker; exercise
only while that exact operation remains claimed. Missing evidence stops the case.
Never re-run a partial case. This tool does not arm/release a proxy or stop services.
"""
from __future__ import annotations
import argparse, importlib.util, json, pathlib, re, subprocess, time, uuid, urllib.parse

spec=importlib.util.spec_from_file_location('matrix',pathlib.Path(__file__).with_name('test-concurrent-fixture-matrix.py'))
M=importlib.util.module_from_spec(spec);spec.loader.exec_module(M)
BLOCKER='blocker.bin'


def exact_claim(row):
    """The legacy claim and attempted authority must be the same exact operation."""
    if not row.get('known'):return None
    sid=row['stable_id'];candidates=[]
    for l in row['legacy']:
        if l.get('source_stable_id')!=sid or l.get('started_at') is None:continue
        for w in row['wal']:
            op=w['operation_id']
            if any(x['wal_operation_id']==op and x['legacy_item_id']==l['id'] for x in row['links']) and any(a['operation_id']==op and a['source_stable_id']==sid and a['attempted']==1 and a['state']=='sending' for a in row['authority']):
                candidates.append((row['object_id'],sid,op,l['id'],l['started_at']))
    return candidates[0] if len(candidates)==1 else None


def exact_ids(row):
    return {x['operation_id'] for x in row.get('wal',[])}


def deletion_admitted(before,after):
    # A new exact delete operation, or literal cancellation of every captured
    # never-sent operation, is evidence. Unlinked disappearance is not.
    old=exact_ids(before);hist=after.get('exact_history',{}).get('authority',[])
    same=[a for a in hist if a.get('source_stable_id')==before['stable_id'] and a.get('object_id')==before['object_id']]
    if any(a['operation_id'] not in old and a['operation_type']=='delete' and a['state'] in ('committed','confirmed') and a['attempted']==0 for a in same):return True
    cancelled={a['operation_id'] for a in same if a['state']=='cancelled' and a['attempted']==0}
    return bool(old) and old<=cancelled


def former_terminal(before,after):
    old=exact_ids(before);hist=after.get('exact_history',{}).get('authority',[])
    same=[a for a in hist if a.get('source_stable_id')==before['stable_id'] and a.get('object_id')==before['object_id']]
    terminal={a['operation_id'] for a in same if a['state']=='confirmed' or (a['state']=='cancelled' and a['attempted']==0)}
    return old<=terminal and all(a['state']=='confirmed' or (a['state']=='cancelled' and a['attempted']==0) for a in same)


def valid_lost_http(events,method,path):
    """A generic TCP cut or synthetic 503 is not an acknowledged mutation."""
    ids={e['id'] for e in events if e.get('event')=='response-dropped-after-upstream-2xx' and e.get('method')==method and e.get('path')==path and 200<=e.get('status',0)<300}
    if len(ids)!=1:return False
    rid=next(iter(ids));required=['request-received','forwarded-upstream','upstream-response','response-dropped-after-upstream-2xx']
    selected=[e for e in events if e.get('id')==rid and e.get('event') in required]
    return [e['event'] for e in selected]==required and all(e.get('method')==method and e.get('path')==path for e in selected) and 200<=selected[2].get('status',0)<300


class Case:
    def __init__(self,args):
        self.a=args;self.root=M.root_for(args.protocol,args.run);self.manifest=args.manifest.resolve()
        if not str(self.manifest).startswith('/private/tmp/clouddrive-fp-window-'):raise ValueError('Manifest must be in a unique /private/tmp/clouddrive-fp-window-* directory')
        if not args.queue_helper.is_file():raise ValueError('Exact signed QueueProof executable required')
        self.data=None; self.claim=None
    def write(self):M.persist(self.manifest,self.data)
    def event(self,name,**kw):
        self.data['events'].append({'kind':name,'at':time.time(),'monotonic_ns':time.monotonic_ns(),**kw});self.write()
    def load(self,stage):
        self.data=M.read_json(self.manifest) if hasattr(M,'read_json') else json.loads(self.manifest.read_text())
        if self.data['scope']!=[self.a.protocol,self.a.run,self.a.shape,self.a.action] or self.data['stage']!=stage:raise ValueError('Scope or stage mismatch; preserve original fixture, never re-execute')
    def query(self,obs,former=None):
        payload={'protocol':self.a.protocol,'run':self.a.run,'observations':{p:M.stable(st) for p,st in obs.items()},'former':former or {},'faultHistory':True}
        try:
            proc=subprocess.run([str(self.a.queue_helper)],input=json.dumps(payload),text=True,capture_output=True,timeout=15)
            result=json.loads(proc.stdout)
            if proc.returncode or result.get('available') is not True:return {'available':False,'reason':result.get('reason','helper unavailable')}
            if any('exact_history' not in r for p,r in result['rows'].items() if payload['observations'][p]):return {'available':False,'reason':'New exact history helper required'}
            return result
        except Exception as e:return {'available':False,'reason':str(e)}
    def observe(self,paths,former=None):
        obs=M.states(self.root,paths,workers=4)
        q=self.query(obs,former);q2=self.query(obs,former)
        return obs,q,q==q2
    def good(self,obs):return all(M.stable(s) and s.get('isExcludedFromSync') is False for s in obs.values())
    def wait(self,label,paths,predicate,former=None):
        deadline=time.monotonic()+self.a.timeout
        while True:
            obs,q,same=self.observe(paths,former)
            self.event(label,observations=obs,queue=q,double_read_equal=same)
            if same and self.good(obs) and predicate(q,obs):return obs,q
            if time.monotonic()>=deadline:raise RuntimeError('Proof window missed: '+label)
            time.sleep(.25)
    def one_claim(self):
        deadline=time.monotonic()+self.a.timeout
        while True:
            obs,q,same=self.observe([BLOCKER]);c=exact_claim(q.get('rows',{}).get(BLOCKER,{}))
            self.event('blocker_observed',observations=obs,queue=q,double_read_equal=same)
            if same and self.good(obs) and c:
                if self.claim is None:self.claim=c
                if self.claim!=c:raise RuntimeError('Claim replaced or released; stop, preserve evidence')
                return
            # Only the initial claim may wait. Losing a previously observed token
            # means the window closed; never accept a new token as the same gate.
            if self.claim is not None or time.monotonic()>=deadline:raise RuntimeError('Exact live claimed blocker absent; no concurrency credited')
            time.sleep(.25)
    def guarded(self,action):
        self.one_claim();action();self.one_claim()
    def sample(self,rel,replace=False):
        serial=self.data['next_size'];self.data['next_size']+=113
        info=M.write_sample(self.root,rel,self.a.run+'|'+rel+'|'+str(serial),serial,replace)
        self.data['expected'][rel]=info;self.data['sizes'].append(serial)
        self.event('replace' if replace else 'create',path=rel,size=serial)
    def prepare(self):
        if self.root.exists() or self.manifest.exists():raise ValueError('Fresh UUID run and manifest required')
        # Verify signature and exact fixture binding before writing anything.
        subprocess.run(['/usr/bin/codesign','--verify','--strict',str(self.a.queue_helper)],check=True,timeout=10)
        if not self.query({}).get('available'):raise ValueError('Signed helper exact fixture binding failed')
        self.root.mkdir();base=120000+int(uuid.uuid4().hex[:6],16)%800000
        self.data={'scope':[self.a.protocol,self.a.run,self.a.shape,self.a.action],'stage':'preparing','events':[],'expected':{},'sizes':[],'next_size':base,'former':{},'identities':{}}
        self.write()
        dirs=['CD终点','independent'];
        for d in dirs:M.check_rel(self.root,d).mkdir()
        self.sample('CD终点/sentinel.bin')
        if self.a.protocol=='S3':self.sample(BLOCKER)
        if self.a.action in ('move','copy'):
            for rel in M.SHAPES[self.a.shape]:self.sample('CD起点/'+rel)
            dirs+=M.all_dirs(self.data['expected'])
        initial_obs,initial_q=self.wait('baseline',list(dict.fromkeys(dirs+list(self.data['expected']))),lambda q,obs:M.no_queue(q,obs) and all(s['confirmed'] for s in obs.values()))
        if self.a.protocol=='S3':
            self.data['blocker_baseline']=self.prove_s3_blocker(initial_obs[BLOCKER],initial_q['rows'][BLOCKER]);self.write()
        root_obs={'root':M.state(self.root)};root_q=self.query(root_obs);root_q2=self.query(root_obs)
        if not self.good(root_obs) or not root_obs['root']['confirmed'] or root_q!=root_q2 or not M.no_queue(root_q,['root']):raise RuntimeError('Unique fixture root not durably settled')
        self.event('root-confirmed',observations=root_obs,queue=root_q)
        self.data['stage']='prepared';self.write()
    def prove_s3_blocker(self,observation,row):
        if not self.a.fixture_root or self.a.fixture_root.resolve()!=pathlib.Path('/private/tmp/clouddrive-live-six.HaAv3i'):
            raise RuntimeError('Exact authorized S3 physical fixture required')
        if not observation.get('confirmed') or observation.get('isExcludedFromSync') is not False or row.get('known') is not True or row.get('legacy') or row.get('wal') or row.get('authority'):
            raise RuntimeError('Blocker requires clean settled exact owner')
        info=self.data['expected'][BLOCKER]; inventory=M.physical_inventory(self.a)
        matched=M.matching_ciphertext(inventory,[info['size']])[str(info['size'])]
        if len(matched)!=1 or matched[0]['changed_during_read']:raise RuntimeError('Blocker ciphertext fingerprint missing or ambiguous')
        physical=matched[0];path=physical['path'];file=row.get('file',{})
        if file.get('remote_path')!=path or file.get('name')!=BLOCKER or file.get('size')!=info['size']:
            raise RuntimeError('Exact metadata ciphertext path or plaintext size did not match physical blocker proof')
        if not re.fullmatch(r'/CD-Live-S3/d/[A-Z2-7]{2}/[A-Z2-7]{30}/[A-Za-z0-9_=-]+\.c9r',path):
            raise RuntimeError('Exact ordinary encrypted S3 blocker path required')
        if M.digest(M.check_rel(self.root,BLOCKER))!=info['sha256']:raise RuntimeError('Blocker cleartext fingerprint changed')
        return {'stable_id':row['stable_id'],'object_id':row['object_id'],'clear':info,'physical':physical,
                'wire_path':'/fixture/'+urllib.parse.quote(path.lstrip('/'),safe='/-._~')}
    def start(self):
        self.load('prepared')
        if self.a.protocol=='S3':
            obs,q,same=self.observe([BLOCKER])
            if not same or self.prove_s3_blocker(obs[BLOCKER],q['rows'][BLOCKER])!=self.data.get('blocker_baseline'):
                raise RuntimeError('Blocker baseline changed before controlled replace')
            self.data['identities'][BLOCKER]=self.data['blocker_baseline']['stable_id']
        self.data['stage']='blocker-started';self.write();self.sample(BLOCKER,self.a.protocol=='S3')
    def pending(self,label,paths):
        self.one_claim()
        obs,q=self.wait(label,paths,lambda q,obs:M.pre_dispatch_proven(q,paths))
        self.one_claim();return obs,q
    def store_former(self,label,obs,q):
        for p,row in q['rows'].items():self.data['former'][label+':'+p]={'observation':obs[p],'row':row}
        self.write()
    def accepted_successor(self,label,paths,before):
        self.one_claim()
        obs,q=self.wait(label,paths,lambda q,obs:M.pre_dispatch_proven(q,paths) and all(exact_ids(q['rows'][p])-exact_ids(before[p]) for p in paths))
        self.one_claim();return obs,q
    def exercise(self):
        self.load('blocker-started');self.one_claim();self.data['stage']='exercising';self.write()
        if self.a.action=='generations':
            p='CD终点/repeated.bin';previous=None
            for g in 'ABCD':
                self.guarded(lambda:self.sample(p));obs,q=self.pending('accepted-'+g,[p]);row=q['rows'][p]
                if any(old['row']['stable_id']==row['stable_id'] or old['row']['object_id']==row['object_id'] for old in self.data['former'].values()):raise RuntimeError('Reused old generation identity')
                self.store_former(g,obs,q)
                if g!='D':
                    self.guarded(lambda:M.check_rel(self.root,p).unlink());self.data['expected'].pop(p);self.event('unlink',path=p,generation=g)
                    # A deleted row may be safely cancelled locally or acquire a new
                    # exact operation. Observe the prior owner before recreating.
                    self.wait_former_deleted(g,p,obs,q)
                self.guarded(lambda:self.sample('independent/'+g+'.bin'));self.pending('independent-'+g,['independent/'+g+'.bin'])
            self.data['identities'][p]=row['stable_id']
        elif self.a.action in ('move','copy'):
            tops=sorted({r.split('/')[0] for r in M.SHAPES[self.a.shape]})
            olds=['CD起点/'+t for t in tops];obs,before=self.wait('source-confirmed',olds,lambda q,obs:M.no_queue(q,obs) and all(s['confirmed'] for s in obs.values()))
            for top in tops:
                if self.a.action=='move':self.guarded(lambda t=top:M.check_rel(self.root,'CD起点/'+t).rename(M.check_rel(self.root,'CD终点/'+t)))
                else:self.guarded(lambda t=top:subprocess.run(['/bin/cp','-cR',str(M.check_rel(self.root,'CD起点/'+t)),str(M.check_rel(self.root,'CD终点/'+t))],check=True,timeout=self.a.timeout))
            targets=['CD终点/'+t for t in tops];newobs,q=self.pending(self.a.action+'-accepted',targets)
            for old,new in zip(olds,targets):
                for field in ('stable_id','object_id'):
                    if (before['rows'][old][field]==q['rows'][new][field])!=(self.a.action=='move'):raise RuntimeError('MOVE/COPY identity mismatch')
                self.data['identities'][new]=q['rows'][new]['stable_id']
            for old in list(self.data['expected']):
                if old.startswith('CD起点/'):
                    dest=old.replace('CD起点/','CD终点/',1);self.data['expected'][dest]=self.data['expected'][old]
                    if self.a.action=='move':self.data['expected'].pop(old)
            first=next(r for r in self.data['expected'] if r.startswith('CD终点/') and r!='CD终点/sentinel.bin')
            self.guarded(lambda:self.sample(first,True));self.pending('child-edit-after-relocation',[first])
        else:
            files=['CD终点/'+r for r in M.SHAPES[self.a.shape]];paths=[]
            for p in files:
                for d in reversed(list(pathlib.PurePosixPath(p).parents)):
                    d=str(d)
                    if d not in ('.','CD终点') and d not in paths:
                        self.guarded(lambda d=d:M.check_rel(self.root,d).mkdir());self.pending('mkdir-'+d,[d]);paths.append(d)
                self.guarded(lambda p=p:self.sample(p));self.pending('create-'+p,[p]);paths.append(p)
            obs,q=self.pending('complete-shape-never-dispatched',paths);self.store_former('initial',obs,q)
            if self.a.action=='modify':
                for p in files:self.guarded(lambda p=p:self.sample(p,True))
                # Coalescing same-generation never-dispatched edits is legal; exact
                # owner must remain and final bytes are checked after release.
                _,after=self.pending('modified',files)
                for p in files:
                    if q['rows'][p]['stable_id']!=after['rows'][p]['stable_id']:raise RuntimeError('Modify changed owner')
            elif self.a.action=='rename':
                for top in sorted({r.split('/')[0] for r in M.SHAPES[self.a.shape]}):
                    old='CD终点/'+top;new='CD终点/renamed-'+top
                    self.guarded(lambda:M.check_rel(self.root,old).rename(M.check_rel(self.root,new)))
                    _,after=self.pending('renamed-'+top,[new]);self.data['identities'][new]=after['rows'][new]['stable_id']
                    if q['rows'][old]['stable_id']!=after['rows'][new]['stable_id']:raise RuntimeError('Rename changed owner')
                    for p in list(self.data['expected']):
                        if p==old or p.startswith(old+'/'):self.data['expected'][new+p[len(old):]]=self.data['expected'].pop(p)
            elif self.a.action=='delete':
                # Only remove exact paths created in this unique root, deepest first.
                for p in sorted(paths,key=lambda r:(r.count('/'),r),reverse=True):
                    target=M.check_rel(self.root,p)
                    self.guarded(target.unlink if p in files else target.rmdir)
                    self.data['expected'].pop(p,None);self.event('unlink',path=p)
                    self.wait_former_deleted('initial',p,obs,q)
        self.one_claim();self.data['stage']='awaiting-release';self.write()
    def wait_former_deleted(self,label,p,obs,q):
        deadline=time.monotonic()+self.a.timeout
        while True:
            self.one_claim();first=self.query({p:obs[p]},{p:q['rows'][p]});second=self.query({p:obs[p]},{p:q['rows'][p]})
            self.event('old-owner-after-delete',label=label,path=p,queue=first,double_read_equal=first==second)
            row=first.get('rows',{}).get(p,{})
            if first==second and row.get('known') and not M.check_rel(self.root,p).exists() and deletion_admitted(q['rows'][p],row):return
            if time.monotonic()>=deadline:raise RuntimeError('Deletion acceptance not proved: '+p)
            time.sleep(.25)
    def verify(self):
        self.load('awaiting-release');paths=list(self.data['expected'])+M.all_dirs(self.data['expected'])+list(self.data['identities'])
        paths=list(dict.fromkeys(paths));obs,q=self.wait('final',paths,lambda q,obs:M.no_queue(q,paths) and all(s['confirmed'] for s in obs.values()))
        for p,info in self.data['expected'].items():
            if M.digest(M.check_rel(self.root,p))!=info['sha256']:raise RuntimeError('Final clear hash mismatch '+p)
        for p,sid in self.data['identities'].items():
            if M.stable(obs[p])!=sid:raise RuntimeError('Final owner mismatch '+p)
        for k,former in self.data['former'].items():
            p=k.split(':',1)[1];r=self.query({p:former['observation']},{p:former['row']});r2=self.query({p:former['observation']},{p:former['row']})
            self.event('former-final',label=k,queue=r,double_read_equal=r==r2)
            if r!=r2 or not M.no_queue(r,[p]) or not former_terminal(former['row'],r.get('rows',{}).get(p,{})):raise RuntimeError('Former owner unresolved '+k)
        inventory=M.physical_inventory(self.a)
        matched=M.matching_ciphertext(inventory,self.data['sizes']);expected_counts={str(n):sum(info['size']==n for info in self.data['expected'].values()) for n in self.data['sizes']}
        self.event('physical',matches=matched)
        if any(len(rows)!=expected_counts.get(n,0) or any(r['changed_during_read'] for r in rows) for n,rows in matched.items()):raise RuntimeError('Physical size evidence mismatch/ambiguous')
        # Independent target sibling proves directory pointer placement; a
        # still-reachable descendant hash does not prove its parent moved.
        sentinel=matched[str(self.data['expected']['CD终点/sentinel.bin']['size'])]
        if len(sentinel)!=1:raise RuntimeError('Target sibling bucket ambiguous')
        bucket=pathlib.PurePosixPath(sentinel[0]['path']).parent
        for p in self.data['identities']:
            if not M.check_rel(self.root,p).is_dir() or pathlib.PurePosixPath(p).parent!=pathlib.PurePosixPath('CD终点'):continue
            oid=q['rows'][p]['object_id'];markers=[pathlib.PurePosixPath(path) for path,r in inventory.items() if r.get('marker') is not None and r['marker'].strip()==oid and not r['changed_during_read']]
            if len(markers)!=1 or markers[0].parent.parent!=bucket:raise RuntimeError('Directory physical pointer not in target bucket '+p)
        # This is a queue window proof, not a cold independent decrypt gate;
        # preserve qualification explicitly in the machine-readable report.
        self.data['limitations']=['No cold eviction/hydration requested','Archived WAL generation UUID may be absent; exact authority retains slot generation and sequence','Claimed blocker proves same queue at observations, not a freeze of arbitrary workers','Unique-size physical fingerprint is not independent decryption']
        self.data['stage']='verified-local-and-physical';self.write()


def main():
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('stage',choices=['prepare','start','exercise','verify']);p.add_argument('--protocol',choices=M.PROTOCOLS,required=True);p.add_argument('--run',required=True);p.add_argument('--shape',choices=M.SHAPES,default='single-file');p.add_argument('--action',choices=['delete','modify','rename','generations','move','copy'],required=True);p.add_argument('--manifest',type=pathlib.Path,required=True);p.add_argument('--queue-helper',type=pathlib.Path,required=True);p.add_argument('--timeout',type=float,default=30);p.add_argument('--fixture-root',type=pathlib.Path);p.add_argument('--smb-container');p.add_argument('--nfs-container');p.add_argument('--allow-write',action='store_true');p.add_argument('--exclusive-window-approved',action='store_true')
    a=p.parse_args()
    if not re.fullmatch(r'CD-concurrent-window-[0-9a-f]{32}',a.run):p.error('Unique CD-concurrent-window-<32 hex UUID> required')
    if a.stage!='verify' and not a.allow_write:p.error('Explicit --allow-write required')
    if a.stage in ('start','exercise') and not a.exclusive_window_approved:p.error('Dedicated fault window must be separately authorized')
    if a.stage=='verify' and not a.fixture_root:p.error('Independent physical fixture required')
    c=Case(a);getattr(c,a.stage)()
if __name__=='__main__':main()
