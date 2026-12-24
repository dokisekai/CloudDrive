#!/usr/bin/env python3
"""Explicit, bounded controller for ONE pre-existing synthetic S3 listener.

Dry-run only checks ownership and signed three-track no-queue proof. The run
command is intentionally opt-in and accepts only prepared S3 proof manifests.
Never kills an unverified PID, never forwards an expired hold, never starts
two writers over the same storage root, and never operates on any other port.
"""
from __future__ import annotations
import argparse, contextlib, fcntl, hashlib, importlib.util, json, os, pathlib
import re, shutil, signal, socket, subprocess, sys, time, uuid

HERE=pathlib.Path(__file__).resolve().parent
spec=importlib.util.spec_from_file_location('proxy',HERE/'concurrent-fixture-fault-proxy.py')
P=importlib.util.module_from_spec(spec);spec.loader.exec_module(P)
ROOT=P.LIVE_S3_ROOT; PORT=P.LIVE_S3_PORT
VAULT='7A39038B-F6BE-4C47-81BC-EA69ECE0A1D6'
DROOT=ROOT.parent
KEY='fixtureaccess,fixturesecret' # synthetic fixture credentials only
PY=sys.executable
PID_RE=re.compile(r'^[0-9]+$')

def atomic(path,data):
    tmp=path.parent/('.'+uuid.uuid4().hex+'.tmp')
    fd=os.open(tmp,os.O_WRONLY|os.O_CREAT|os.O_EXCL,0o600)
    with os.fdopen(fd,'w') as f:json.dump(data,f,sort_keys=True);f.flush();os.fsync(f.fileno())
    os.replace(tmp,path)

def child_path(root,name):return root/name
def listening(port):
    p=subprocess.run(['/usr/sbin/lsof','-nP','-t',f'-iTCP:{port}','-sTCP:LISTEN'],capture_output=True,text=True,timeout=5)
    ids=set(p.stdout.split())
    if not ids and p.returncode==1:return None
    if p.returncode or len(ids)!=1 or not all(PID_RE.fullmatch(i) for i in ids):raise RuntimeError('Ambiguous listener')
    return int(next(iter(ids)))

def identity(pid):
    proc=subprocess.run(['/bin/ps','-p',str(pid),'-o','lstart=','-o','command='],capture_output=True,text=True,timeout=5)
    return proc.stdout.strip() if proc.returncode==0 else None

def run_proc(port):
    executable=shutil.which('rclone')
    if not executable:raise RuntimeError('Local fixture rclone unavailable')
    return [executable,'serve','s3',str(ROOT),'--auth-key',KEY,'--addr',f'127.0.0.1:{port}']

def start_rclone(root,port,label):
    if listening(port) is not None:raise RuntimeError('Refuse occupied fixture port')
    with (root/(label+'.log')).open('ab') as log:
        proc=subprocess.Popen(run_proc(port),stdin=subprocess.DEVNULL,stdout=log,stderr=log,start_new_session=True)
    deadline=time.monotonic()+12
    while time.monotonic()<deadline:
        if proc.poll() is not None:raise RuntimeError('Fixture rclone startup failed')
        if listening(port)==proc.pid:
            P.exact_live_listener(proc.pid,port);return proc.pid
        time.sleep(.2)
    raise RuntimeError('Fixture rclone listener did not appear')

def stop_verified_rclone(port,pid):
    P.exact_live_listener(pid,port)
    token=identity(pid)
    if not token:raise RuntimeError('Missing exact fixture process identity')
    os.kill(pid,signal.SIGTERM)
    deadline=time.monotonic()+12
    while time.monotonic()<deadline:
        if listening(port) is None and identity(pid)!=token:return
        time.sleep(.2)
    raise RuntimeError('Verified rclone did not stop; preserve service')

def proxy_args(root,upstream,upstream_pid):
    return [PY,str(HERE/'concurrent-fixture-fault-proxy.py'),'serve','--root',str(root),'--kind','http','--upstream',str(upstream),'--listen',str(PORT),'--owner-pid',str(upstream_pid),'--exact-live-s3']

def exact_proxy(pid,state,root):
    expected=proxy_args(root,state['upstream'],state['upstream_pid'])
    token=identity(pid)
    if not token or not token.endswith(' '.join(expected)) or listening(PORT)!=pid:
        raise RuntimeError('Refuse unknown original-port listener')
    return token

def event_rows(root):
    path=root/'fault-control/events.jsonl'
    if not path.exists():return []
    return [json.loads(x) for x in path.read_text().splitlines() if x.strip()]

def aggregate(helper,run):
    helper=pathlib.Path(helper).resolve()
    allowed=pathlib.Path('/private/tmp/CDRenameDiag.e0KB5M')
    if not helper.is_relative_to(allowed) or 'QueueHistoryProof' not in helper.name:
        raise RuntimeError('Require the separately signed exact fixture helper')
    subprocess.run(['/usr/bin/codesign','--verify','--strict',str(helper)],check=True,timeout=8)
    request={'protocol':'S3','run':run,'observations':{},'former':{},'aggregate':True}
    proc=subprocess.run([str(helper)],input=json.dumps(request),text=True,capture_output=True,timeout=15)
    row=json.loads(proc.stdout)
    if proc.returncode or row.get('available') is not True or row.get('protocol')!='S3' or row.get('vault_id')!=VAULT:
        raise RuntimeError('Exact signed aggregate binding failed')
    for k in ('legacy_total','legacy_active','wal_nonterminal','authority_nonterminal'):
        if type(row.get(k)) is not int or row[k]!=0:raise RuntimeError('S3 not quiescent: '+k)
    return row

def verify_manifest(path):
    path=pathlib.Path(path).resolve()
    if not str(path).startswith('/private/tmp/clouddrive-fp-window-'):raise RuntimeError('Require exact isolated prepared manifest')
    m=json.loads(path.read_text());scope=m.get('scope',[])
    if m.get('stage')!='prepared' or len(scope)!=4 or scope[0]!='S3' or not re.fullmatch(r'CD-concurrent-window-[0-9a-f]{32}',scope[1]):
        raise RuntimeError('Prepared isolated S3 case only')
    b=m.get('blocker_baseline',{});physical=b.get('physical',{});pathkey=physical.get('path','')
    if not re.fullmatch(r'/CD-Live-S3/d/[A-Z2-7]{2}/[A-Z2-7]{30}/[A-Za-z0-9_=-]+\.c9r',pathkey):raise RuntimeError('Exact ordinary blocker ciphertext key missing')
    import urllib.parse
    wire='/fixture/'+urllib.parse.quote(pathkey.lstrip('/'),safe='/-._~')
    if b.get('wire_path')!=wire or b.get('clear')!=m.get('expected',{}).get('blocker.bin'):
        raise RuntimeError('Blocker baseline/wire path mismatch')
    f=ROOT/'fixture'/pathkey.lstrip('/')
    if f.resolve()!=f or not f.is_file():raise RuntimeError('Physical blocker unavailable')
    a=f.stat();digest=hashlib.sha256(f.read_bytes()).hexdigest();z=f.stat()
    if a.st_size!=z.st_size or a.st_mtime_ns!=z.st_mtime_ns or digest!=physical.get('sha256'):
        raise RuntimeError('Physical blocker changed since clean baseline')
    return m,wire

def wait_for(predicate,seconds):
    end=time.monotonic()+seconds
    while time.monotonic()<end:
        v=predicate()
        if v:return v
        time.sleep(.1)
    raise RuntimeError('Bounded fixture control deadline')

def restore(root,state):
    """Never stop an unknown listener. Drain all temporarily proxied requests."""
    ctl=root/'fault-control';ctl.mkdir(exist_ok=True)
    (ctl/'abort').touch();(ctl/'drain').touch()
    live=listening(PORT)
    if live is not None:
        try:
            P.exact_live_listener(live,PORT)
            if listening(state['upstream']) is not None:raise RuntimeError('Two S3 listeners found; preserve and report')
            atomic(root/'restored.json',{'listener':live,'status':'original-already-operational'})
            return
        except (ValueError,subprocess.CalledProcessError):pass
        upstream_pid=state.get('upstream_pid') or listening(state['upstream'])
        if not upstream_pid:raise RuntimeError('Proxy upstream identity lost; preserve')
        state['upstream_pid']=upstream_pid
        token=exact_proxy(live,state,root)
        # New requests fail before forward during drain. If an accepted upstream
        # request cannot settle, keep the proxy/upstream and do not kill it.
        active=ctl/'active.json'
        wait_for(lambda: active.exists() and json.loads(active.read_text()).get('active')==0,35)
        time.sleep(.25)
        if json.loads(active.read_text()).get('active')!=0:raise RuntimeError('Active proxy request; defer restoration')
        if identity(live)!=token:raise RuntimeError('Proxy identity changed')
        os.kill(live,signal.SIGTERM)
        wait_for(lambda:listening(PORT) is None,10)
    upstream=listening(state['upstream'])
    if upstream is not None:stop_verified_rclone(state['upstream'],upstream)
    original_pid=start_rclone(root,PORT,'restored-original')
    atomic(root/'restored.json',{'listener':original_pid,'status':'original-restored'})

def watchdog(root):
    root=P.scoped_root(root)
    state=json.loads((root/'controller.json').read_text())
    ctl=root/'fault-control';ctl.mkdir(exist_ok=True)
    while time.time()<state['deadline'] and identity(state['controller_pid'])==state['controller_identity']:
        if (root/'restored.json').exists():return
        time.sleep(.5)
    # Do not release an expired hold. Abort before forward, prevent new
    # mutations while drain/restore is pending.
    (ctl/'abort').touch();(ctl/'drain').touch()
    token=identity(state['controller_pid'])
    if token==state['controller_identity']:
        os.kill(state['controller_pid'],signal.SIGTERM)
    # If the controller died, its kernel flock is released. Re-read the latest
    # state before restoring. Never compete with a live controller's restore.
    with (root/'controller.lock').open('a+') as lock:
        fcntl.flock(lock,fcntl.LOCK_EX)
        for _ in range(3):
            if (root/'restored.json').exists():return
            try:restore(root,json.loads((root/'controller.json').read_text()));return
            except Exception as e:
                atomic(root/'restore-error.json',{'kind':type(e).__name__,'reason':str(e)})
                time.sleep(2)
    # Leave active/unverified service untouched; state records explicit blocker.
    raise RuntimeError('Watchdog could not safely restore; evidence retained')

def stage_args(a,m,stage):
    protocol,run,shape,action=m['scope']
    return [PY,str(HERE/'test-live-fp-fault-window.py'),stage,'--protocol',protocol,'--run',run,'--shape',shape,'--action',action,
            '--manifest',str(a.manifest),'--queue-helper',str(a.queue_helper),'--fixture-root',str(DROOT),'--timeout','15','--allow-write','--exclusive-window-approved']

def controlled_run(a,m,wire,original):
    root=P.scoped_root(a.root)
    if root.exists():raise RuntimeError('Fresh controller evidence root required')
    root.mkdir(mode=0o700)
    ctl=root/'fault-control';ctl.mkdir(mode=0o700)
    with (root/'controller.lock').open('a+') as lock:
        fcntl.flock(lock,fcntl.LOCK_EX)
        # Re-prove all preconditions immediately before stopping original.
        agg1=aggregate(a.queue_helper,m['scope'][1]);agg2=aggregate(a.queue_helper,m['scope'][1])
        if agg1!=agg2:raise RuntimeError('Aggregate changed')
        verify_manifest(a.manifest);P.exact_live_listener(original,PORT)
        with socket.socket() as sock:
            sock.bind(('127.0.0.1',0));upstream=sock.getsockname()[1]
        if upstream==PORT:raise RuntimeError('Invalid alternate port')
        state={'upstream':upstream,'original_pid':original,'controller_pid':os.getpid(),'controller_identity':identity(os.getpid()),'deadline':time.time()+150}
        atomic(root/'controller.json',state);atomic(root/'zero-queue.json',agg1)
        # Dedicated watchdog independent of terminal/controller. It does not
        # act until controller death or deadline, and only restores this root.
        with (root/'watchdog.log').open('ab') as log:
            subprocess.Popen([PY,str(pathlib.Path(__file__).resolve()),'watchdog','--root',str(root)],stdin=subprocess.DEVNULL,stdout=log,stderr=log,start_new_session=True)
        try:
            stop_verified_rclone(PORT,original)
            state['upstream_pid']=start_rclone(root,upstream,'temporary-upstream');atomic(root/'controller.json',state)
            with (root/'proxy.log').open('ab') as log:
                proxy=subprocess.Popen(proxy_args(root,upstream,state['upstream_pid']),stdin=subprocess.DEVNULL,stdout=log,stderr=log,start_new_session=True)
            wait_for(lambda:listening(PORT)==proxy.pid,10)
            exact_proxy(proxy.pid,state,root)
            # Arm only the exact raw SigV4 path, no broad regex. Body is bounded
            # and original signed Host/query/headers preserved by proxy.
            atomic(ctl/'rule.json',{'mode':'hold-before','method':'PUT','path_regex':'^'+re.escape(wire)+'$','remaining':1,'seconds':30})
            with (root/'start.log').open('wb') as log:
                subprocess.run(stage_args(a,m,'start'),stdout=log,stderr=log,check=True,timeout=20)
            def held():
                rows=event_rows(root)
                return next((x for x in rows if x.get('event')=='waiting-before-forward' and x.get('method')=='PUT' and x.get('path')==wire),None)
            h=wait_for(held,8);atomic(root/'held-request.json',h)
            remaining=max(0,25-(time.monotonic_ns()-h['monotonic_ns'])/1e9)
            if remaining<2:raise RuntimeError('Exact hold proof window too short')
            with (root/'exercise.log').open('wb') as log:
                subprocess.run(stage_args(a,m,'exercise'),stdout=log,stderr=log,check=True,timeout=remaining)
            rows=event_rows(root)
            if any(x.get('event') in ('duplicate-refused-before-forward','hold-refused-before-forward','forwarded-upstream') and x.get('path')==wire for x in rows):
                raise RuntimeError('Exact hold not exclusive; preserve case')
            if time.monotonic_ns()-h['monotonic_ns']>=27_000_000_000:raise RuntimeError('Hold expiry near; do not forward')
            (ctl/'release').touch()
            def receipt():
                return next((x for x in event_rows(root) if x.get('id')==h['id'] and x.get('event') in ('response-forwarded','transport-interrupted','hold-refused-before-forward')),None)
            response=wait_for(receipt,35);atomic(root/'release-result.json',response)
            if response.get('event')!='response-forwarded' or not 200<=response.get('status',0)<300:
                raise RuntimeError('No positive exact blocker response; do not repeat')
        finally:
            restore(root,state)

def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('action',choices=['dry-run','run','watchdog'])
    p.add_argument('--root',type=pathlib.Path,required=True)
    p.add_argument('--queue-helper',type=pathlib.Path)
    p.add_argument('--manifest',type=pathlib.Path)
    p.add_argument('--execute-live-s3',action='store_true')
    a=p.parse_args()
    if a.action=='watchdog':return watchdog(a.root)
    P.scoped_root(a.root)
    original=listening(PORT)
    if original is None:raise RuntimeError('Original isolated S3 listener missing')
    P.exact_live_listener(original,PORT)
    if a.manifest:m,wire=verify_manifest(a.manifest);run=m['scope'][1]
    else:m=None;wire=None;run='CD-concurrent-window-'+'0'*32
    if a.action=='dry-run':
        if a.queue_helper:row=aggregate(a.queue_helper,run);assert row==aggregate(a.queue_helper,run)
        else:row=None
        print(json.dumps({'dry_run':True,'original_listener':original,'physical_root':str(ROOT),'aggregate':row,'blocker_path':wire,'service_changed':False},sort_keys=True))
        return
    if not a.execute_live_s3 or not a.queue_helper or not m:raise RuntimeError('Explicit authorization, signed helper and prepared manifest required')
    def interrupted(_sig,_frame):raise RuntimeError('Controller interrupted; restore without blind replay')
    signal.signal(signal.SIGTERM,interrupted);signal.signal(signal.SIGINT,interrupted)
    controlled_run(a,m,wire,original)
if __name__=='__main__':main()
