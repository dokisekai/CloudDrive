#!/usr/bin/env python3
"""Opt-in local mutation fault window for a NEW disposable backend fixture.
No existing app/service is stopped; only loopback proxy connections are faulted.
HTTP supports exact upstream 2xx response loss. TCP cannot infer commit.
"""
import argparse
import http.client
import http.server
import json
import os
import pathlib
import re
import select
import shlex
import socket
import socketserver
import subprocess
import sys
import threading
import time
import uuid

LIVE_S3_ROOT=pathlib.Path("/private/tmp/clouddrive-live-six.HaAv3i/s3")
LIVE_S3_PORT=53493

class Control:
    def __init__(self, root,server=False):
        self.root=root;root.mkdir(parents=True,exist_ok=True)
        self.rule=root/'rule.json';self.events=root/'events.jsonl';self.lock=threading.Lock()
        self.seq=0
        self.holds={}  # exact method/path: active or refused; not shared by other paths
        self.active=0
        self.active_file=root/'active.json'
        if server:self.write_active()
        if self.events.exists():
            for line in self.events.read_text().splitlines():self.seq=max(self.seq,json.loads(line)['sequence'])
    def write_active(self):
        tmp=self.root/('active-'+uuid.uuid4().hex+'.tmp');tmp.write_text(json.dumps({'active':self.active}));os.replace(tmp,self.active_file)
    def enter(self):
        with self.lock:self.active+=1;self.write_active()
    def leave(self):
        with self.lock:self.active-=1;self.write_active()
    def log(self,event,**data):
        with self.lock:
            self.seq+=1
            row={'sequence':self.seq,'event':event,'recorded_at':time.time(),'monotonic_ns':time.monotonic_ns(),**data}
            with self.events.open('a') as f:f.write(json.dumps(row,ensure_ascii=False)+'\n');f.flush();os.fsync(f.fileno())
    def read(self):
        return json.loads(self.rule.read_text()) if self.rule.exists() else {'mode':'pass','remaining':0}
    def set(self,rule):
        tmp=self.root/('rule-'+uuid.uuid4().hex+'.tmp');tmp.write_text(json.dumps(rule));os.replace(tmp,self.rule)
    def consume(self,method,path,allowed):
        with self.lock:
            key=(method,path)
            if key in self.holds:return {"mode":"hold-duplicate","hold_state":self.holds[key]}
            rule=self.read()
            if rule.get('mode') not in allowed or rule.get('remaining',0)<=0 or (rule.get('method') not in ('*',method)) or not re.search(rule.get('path_regex','.*'),path):return None
            rule['remaining']-=1;self.set(rule)
            if rule['mode']=='hold-before':self.holds[key]='active'
            return rule
    def finish_hold(self,method,path,definitive):
        with self.lock:
            key=(method,path)
            if key in self.holds:
                if definitive:self.holds.pop(key)
                else:self.holds[key]='refused'

class ProxyHandler(http.server.BaseHTTPRequestHandler):
    protocol_version='HTTP/1.1'
    def log_message(self,*args):pass  # Never log Authorization or request bodies.
    def close_now(self):
        self.close_connection=True
        try:self.connection.shutdown(socket.SHUT_RDWR)
        except OSError:pass
    def reply(self,code,body=b''):
        self.send_response(code);self.send_header('Content-Length',str(len(body)));self.send_header('Connection','close');self.end_headers()
        if self.command!='HEAD':self.wfile.write(body)
        self.close_connection=True
    def proxy(self):
        ctl=self.server.control;ctl.enter()
        try:
            self.connection.settimeout(15)
            return self.proxy_request()
        except (OSError,http.client.HTTPException):self.close_now()
        finally:ctl.leave()
    def proxy_request(self):
        ctl=self.server.control;rid=uuid.uuid4().hex;method=self.command;path=self.path
        if (ctl.root/'drain').exists():
            ctl.log('drain-refused-before-forward',id=rid,method=method,path=path);self.reply(503,b'Isolated proxy restoring original service');return
        # Body is synthetic fixture only; drop before forward after draining it.
        if self.headers.get('Transfer-Encoding'):
            self.reply(501,b'Chunked request not supported in fault fixture');return
        try:n=int(self.headers.get('Content-Length','0'))
        except ValueError:self.reply(400);return
        if n<0 or n>128*1024*1024:self.reply(413);return
        body=self.rfile.read(n) if n else None
        if n and len(body)!=n:self.close_now();return
        if (ctl.root/'drain').exists():
            ctl.log('drain-refused-before-forward',id=rid,method=method,path=path);self.reply(503,b'Isolated proxy restoring original service');return
        rule=ctl.consume(method,path,{'reject-before','hold-before','drop-after-2xx'})
        ctl.log('request-received',id=rid,method=method,path=path,mode=(rule or {}).get('mode','pass'),bytes=n)
        if rule and rule['mode']=='hold-duplicate':
            ctl.log('duplicate-refused-before-forward',id=rid,method=method,path=path,hold_state=rule['hold_state'])
            self.reply(503,b'Exact held mutation not forwarded twice');return
        if rule and rule['mode']=='reject-before':
            ctl.log('rejected-before-forward',id=rid,method=method,path=path)
            self.reply(503,b'Isolated fixture fault before upstream');return
        if rule and rule['mode']=='hold-before':
            ctl.log('waiting-before-forward',id=rid,method=method,path=path)
            gate=ctl.root/'release'
            deadline=time.monotonic()+min(max(float(rule.get('seconds',10)),.1),60)
            abort=ctl.root/'abort'
            while not gate.exists() and not abort.exists() and time.monotonic()<deadline:time.sleep(.05)
            if abort.exists() or time.monotonic()>=deadline or not gate.exists():
                ctl.finish_hold(method,path,False)
                ctl.log('hold-refused-before-forward',id=rid,method=method,path=path,reason='aborted' if abort.exists() else 'expired')
                self.reply(503,b'Isolated hold expired or aborted before upstream');return
            ctl.log('released-before-forward',id=rid,method=method,path=path,released=True)
        hop={'connection','proxy-connection','keep-alive','transfer-encoding','upgrade','te','trailer','content-length'}
        headers={k:v for k,v in self.headers.items() if k.lower() not in hop}
        if n:headers['Content-Length']=str(n)
        upstream=http.client.HTTPConnection('127.0.0.1',self.server.upstream,timeout=30)
        definitive=False
        try:
            upstream.request(method,path,body=body,headers=headers)
            ctl.log('forwarded-upstream',id=rid,method=method,path=path)
            response=upstream.getresponse();status=response.status
            ctl.log('upstream-response',id=rid,status=status,method=method,path=path)
            if rule and rule['mode']=='drop-after-2xx' and 200<=status<300:
                # Consume the actual upstream response first. A remote 2xx is
                # evidence of service acknowledgement, not proof of content;
                # later physical hash/identity verification remains mandatory.
                response.read();ctl.log('response-dropped-after-upstream-2xx',id=rid,status=status,method=method,path=path);self.close_now();return
            self.send_response(status,response.reason)
            rh=response.getheaders()
            size=response.getheader('Content-Length')
            for k,v in rh:
                if k.lower() not in hop:self.send_header(k,v)
            self.send_header('Connection','close')
            if size is not None:self.send_header('Content-Length',size)
            self.end_headers()
            if method!='HEAD':
                while data:=response.read(64*1024):self.wfile.write(data)
            self.close_connection=True;ctl.log('response-forwarded',id=rid,status=status)
            definitive=True
        except (OSError,http.client.HTTPException) as e:
            ctl.log('transport-interrupted',id=rid,error=type(e).__name__);self.close_now()
        finally:
            upstream.close()
            if rule and rule['mode']=='hold-before':ctl.finish_hold(method,path,definitive)
    do_GET=do_HEAD=do_PUT=do_DELETE=do_MKCOL=do_MOVE=do_COPY=do_PROPFIND=do_OPTIONS=do_POST=do_PATCH=proxy

class ProxyTCPHandler(socketserver.BaseRequestHandler):
    def handle(self):
        ctl=self.server.control;rid=uuid.uuid4().hex
        try:remote=socket.create_connection(('127.0.0.1',self.server.upstream),timeout=10)
        except OSError:ctl.log('tcp-connect-failed',id=rid);return
        up=down=0
        try:
            while True:
                if ctl.read().get('mode')=='tcp-cut':
                    ctl.log('tcp-cut',id=rid,bytes_up=up,bytes_down=down);break
                readable,_,_=select.select([self.request,remote],[],[],.1)
                for sock in readable:
                    data=sock.recv(64*1024)
                    if not data:return
                    if sock is self.request:remote.sendall(data);up+=len(data)
                    else:self.request.sendall(data);down+=len(data)
        except OSError:pass
        finally:remote.close();ctl.log('tcp-closed',id=rid,bytes_up=up,bytes_down=down)

class ProxyTCP(socketserver.ThreadingTCPServer):allow_reuse_address=True;daemon_threads=True

def scoped_root(root):
    root=root.resolve()
    if not str(root).startswith('/private/tmp/clouddrive-concurrent-fault-'):
        raise ValueError('New isolated /private/tmp/clouddrive-concurrent-fault-* directory required')
    return root

def live_s3_command(command,port):
    # Narrow opt-in for this one authorized synthetic service. Never accept
    # an arbitrary rclone root, bucket backend, listener, executable or flags.
    if LIVE_S3_ROOT.resolve()!=LIVE_S3_ROOT or not LIVE_S3_ROOT.is_dir():
        raise ValueError('Exact isolated S3 physical root unavailable')
    tokens=shlex.split(command)
    if len(tokens)!=8 or pathlib.Path(tokens[0]).name!='rclone' or tokens[1:]!=[
        'serve','s3',str(LIVE_S3_ROOT),'--auth-key','fixtureaccess,fixturesecret',
        '--addr',f'127.0.0.1:{port}']:
        raise ValueError('Process is not the exact synthetic loopback S3 service')
    if not (LIVE_S3_ROOT/'fixture/CD-Live-S3').is_dir() or (LIVE_S3_ROOT/'fixture/CD-Live-S3').is_symlink():
        raise ValueError('Exact synthetic vault directory unavailable')
    return tokens

def exact_live_listener(pid,port):
    if not isinstance(pid,int) or pid<=1 or not isinstance(port,int) or not 1024<=port<=65535:
        raise ValueError('Invalid isolated owner or port')
    command=subprocess.check_output(['/bin/ps','-p',str(pid),'-o','command='],text=True).strip()
    tokens=live_s3_command(command,port)
    ids=subprocess.check_output(['/usr/sbin/lsof','-nP','-t',f'-iTCP:{port}','-sTCP:LISTEN'],text=True).split()
    listing=subprocess.check_output(['/usr/sbin/lsof','-nP','-a','-p',str(pid),'-iTCP','-sTCP:LISTEN','-Fn'],text=True).splitlines()
    addresses=[row[1:] for row in listing if row.startswith('n')]
    if set(ids)!={str(pid)} or addresses!=[f'127.0.0.1:{port}']:
        raise ValueError('Expected sole exact loopback isolated S3 listener')
    return tokens

def prove_upstream(args,root):
    if getattr(args,'exact_live_s3',False):
        if args.kind!='http' or args.listen!=LIVE_S3_PORT or args.upstream==LIVE_S3_PORT or args.owner_pid is None or args.container:
            raise ValueError('Exact live S3 opt-in restricted to known loopback listener')
        exact_live_listener(args.owner_pid,args.upstream)
        return
    if args.owner_pid is not None:
        command=subprocess.check_output(['/bin/ps','-p',str(args.owner_pid),'-o','command='],text=True)
        if str(root) not in command:raise ValueError('Upstream process is not scoped to isolated fixture')
        listing=subprocess.check_output(['/usr/sbin/lsof','-nP','-a','-p',str(args.owner_pid),'-iTCP','-sTCP:LISTEN'],text=True)
        if not re.search(r':'+str(args.upstream)+r'\s+\(LISTEN\)',listing):raise ValueError('Upstream process does not own specified test port')
    elif args.container:
        if not re.fullmatch(r'clouddrive-concurrent-fault-[A-Za-z0-9-]+',args.container):raise ValueError('Refuse non-fixture container')
        label=subprocess.check_output(['docker','inspect','-f','{{index .Config.Labels "clouddrive-fixture"}}',args.container],text=True).strip()
        ports=subprocess.check_output(['docker','port',args.container],text=True)
        if label!='concurrent-fault' or f'127.0.0.1:{args.upstream}' not in ports:raise ValueError('Container does not own labeled loopback fixture port')
    else:raise ValueError('Prove isolated backend ownership via --owner-pid or --container')

def main():
    a=argparse.ArgumentParser(description=__doc__);sub=a.add_subparsers(dest='cmd',required=True)
    serve=sub.add_parser('serve');serve.add_argument('--root',required=True,type=pathlib.Path);serve.add_argument('--kind',choices=['http','tcp'],required=True);serve.add_argument('--upstream',required=True,type=int);serve.add_argument('--listen',type=int,default=0);serve.add_argument('--owner-pid',type=int);serve.add_argument('--container');serve.add_argument('--exact-live-s3',action='store_true')
    rule=sub.add_parser('set');rule.add_argument('--root',required=True,type=pathlib.Path);rule.add_argument('--mode',choices=['pass','reject-before','hold-before','drop-after-2xx','tcp-cut'],required=True);rule.add_argument('--method',default='*');rule.add_argument('--path-regex',default='.*');rule.add_argument('--count',type=int,default=1);rule.add_argument('--seconds',type=float,default=10)
    release=sub.add_parser('release');release.add_argument('--root',required=True,type=pathlib.Path)
    abort=sub.add_parser('abort');abort.add_argument('--root',required=True,type=pathlib.Path)
    args=a.parse_args();root=scoped_root(args.root);ctl=Control(root/'fault-control',server=args.cmd=='serve')
    if args.cmd=='set':
        re.compile(args.path_regex)
        if args.count<1 or args.count>100:raise ValueError('Bounded positive count required')
        (ctl.root/'release').unlink(missing_ok=True);(ctl.root/'abort').unlink(missing_ok=True)
        ctl.set({'mode':args.mode,'method':args.method,'path_regex':args.path_regex,'remaining':args.count,'seconds':args.seconds});return
    if args.cmd in ('release','abort'):(ctl.root/args.cmd).touch();return
    prove_upstream(args,root)
    if not 1<=args.upstream<=65535 or not 0<=args.listen<=65535 or args.listen==args.upstream:raise ValueError('Invalid fixture ports')
    server=(http.server.ThreadingHTTPServer if args.kind=='http' else ProxyTCP)(('127.0.0.1',args.listen),ProxyHandler if args.kind=='http' else ProxyTCPHandler)
    server.upstream=args.upstream;server.control=ctl;ctl.log('proxy-started',kind=args.kind,port=server.server_address[1],upstream=args.upstream)
    print(json.dumps({'port':server.server_address[1],'pid':os.getpid(),'evidence':str(ctl.events)}),flush=True)
    try:server.serve_forever()
    finally:server.server_close();ctl.log('proxy-stopped')
if __name__=='__main__':main()
