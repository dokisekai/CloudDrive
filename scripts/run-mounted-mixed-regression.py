#!/usr/bin/env python3
"""Run the same six-shape, six-operation matrix on 12 explicitly isolated mounts.

Manifest JSON: {"fixtures": [{"mode":"encrypted"|"plain", "protocol":"WebDAV"|"S3"|"FTP"|"FTPS"|"SMB"|"NFS", "mount":..., "domain_id":..., "physical_root":... OR "container":...}, ...]}.
Only exact supported test mount names, unique domain UUIDs, unique new synthetic
runs, an external evidence directory, and an explicit write flag are accepted.
No existing files, production mounts, or live configuration creation are touched.
"""
import argparse, concurrent.futures, hashlib, json, pathlib, plistlib, re, subprocess, sys, uuid
P=('WebDAV','S3','FTP','FTPS','SMB','NFS')
M=('encrypted','plain')
PHASES=('scaffold','added','modified','copied','renamed','moved','deleted')
def validate(rows):
    if not isinstance(rows,list) or len(rows)!=12: raise ValueError('Exactly 12 fixtures required')
    pairs=set(); mounts=set(); domains=set(); sources=set()
    for row in rows:
        if not isinstance(row,dict) or set(row)-{'mode','protocol','mount','domain_id','physical_root','container'}: raise ValueError('Invalid fixture keys')
        mode,p,mount=(row.get(x) for x in ('mode','protocol','mount'))
        if (mode,p) not in {(m,k) for m in M for k in P} or (mode,p) in pairs: raise ValueError('Missing or duplicate protocol mode')
        if not isinstance(mount,str) or (mode=='encrypted' and mount not in (f'CloudDrive-CD-Live-{p}',f'CloudDrive-CD-Live-{p}-MBP')) or (mode=='plain' and not re.fullmatch(fr'CloudDrive-CD-Plain-{p}-[0-9]{{6}}',mount)): raise ValueError('Not an exact isolated mount')
        domain=str(uuid.UUID(row['domain_id'])).upper()
        if mount in mounts or domain in domains: raise ValueError('Duplicate mount or domain')
        keys=[k for k in ('physical_root','container') if row.get(k)]
        if len(keys)!=1:raise ValueError('One independent physical source required')
        key=keys[0]; source=row[key]
        if not isinstance(source,str):raise ValueError('Invalid source')
        if key=='physical_root':
            path=pathlib.Path(source)
            if path.name!=mount.removeprefix('CloudDrive-') or not path.is_absolute():raise ValueError('Physical path must match isolated mount')
            source=str(path.resolve())
        # Separate roots may exist in the same disposable server container.
        source_key=(key,source,mount if key=='container' else '')
        if source_key in sources:raise ValueError('Duplicate physical source')
        pairs.add((mode,p)); mounts.add(mount); domains.add(domain); sources.add(source_key)
    return rows

def coverage_markdown(results, expected_build, same_build=False):
    by={(r['mode'],r['protocol']):r for r in results}
    total=sum(r.get('operations',0) for r in by.values())
    lines=['# CloudDrive 双模式真实挂载测试覆盖报告','',f'- 安装版：build {expected_build}',
           f'- 同源签名与组件 SHA 前后确认：{"通过" if same_build else "尚未完成"}',
           f'- 文件操作：{total}/432；完整矩阵：{sum(r.get("passed",False) for r in by.values())}/12',
           '- 每列覆盖六形态：单文件、单目录、多文件、多目录、混选、深层嵌套。',
           '- 实际经过 File Provider 的文件系统操作；不等同于原生 GUI 手势/冷下载验收。','',
           '| 模式 | 协议 | 新增 | 修改 | 复制 | 改名 | 移动 | 删除 | 通过数 | 结论 |',
           '|---|---|---|---|---|---|---|---|---:|---|']
    for mode in M:
        for p in P:
            r=by.get((mode,p),{});done=set(r.get('phases',[]));status='PASS' if r.get('passed') else 'FAIL' if r else '未完成'
            cells=['6/6' if phase in done else '—' for phase in PHASES[1:]]
            lines.append('| '+' | '.join([mode,p,*cells,str(r.get('operations',0))+'/36',status])+' |')
    lines+=['','只有 12 个矩阵全通过、安装版未改变才满足本门禁。失败阶段不盲目重放；查看对应原始日志和 JSON。','']
    return '\n'.join(lines)

def installed_build(expected):
    app=pathlib.Path('/Applications/CloudDrive.app')
    components=(app,app/'Contents/PlugIns/CloudDriveFileProvider.appex',app/'Contents/PlugIns/CloudDriveQuickAction.appex')
    if not expected or not re.fullmatch(r'[0-9]+',expected):raise ValueError('Exact installed build number required')
    subprocess.run(['/usr/bin/codesign','--verify','--deep','--strict',str(app)],check=True,timeout=30)
    evidence={}
    for c in components:
        info=plistlib.loads((c/'Contents/Info.plist').read_bytes())
        if str(info['CFBundleVersion'])!=expected:raise ValueError('Installed component build mismatch')
        exe=c/'Contents/MacOS'/info['CFBundleExecutable'];evidence[c.name]={'version':expected,'sha256':hashlib.sha256(exe.read_bytes()).hexdigest()}
    return evidence

def main():
    a=argparse.ArgumentParser(description=__doc__);a.add_argument('--manifest',required=True,type=pathlib.Path);a.add_argument('--evidence-dir',required=True,type=pathlib.Path);a.add_argument('--allow-write',action='store_true');a.add_argument('--phase-timeout',type=int,default=240);a.add_argument('--dry-run',action='store_true');a.add_argument('--jobs',type=int,default=1);a.add_argument('--expected-build');v=a.parse_args()
    rows=validate(json.loads(v.manifest.read_text())['fixtures'])
    evidence=v.evidence_dir.resolve();cloud=(pathlib.Path.home()/'Library/CloudStorage').resolve()
    if evidence.exists() or evidence==cloud or cloud in evidence.parents or v.phase_timeout<1 or not 1<=v.jobs<=4:raise ValueError('Invalid evidence destination, timeout or jobs (1–4)')
    if not v.dry_run and (not v.allow_write or not v.expected_build):a.error('Explicit --allow-write and --expected-build required')
    base=pathlib.Path(__file__).resolve().parent;results=[]
    if not v.dry_run:
        start=installed_build(v.expected_build)
        evidence.mkdir(parents=True)
        (evidence/'build.json').write_text(json.dumps(start,indent=2))
        (evidence/'fixtures.json').write_text(json.dumps({'fixtures':rows},indent=2))
    def execute(row):
        mode,p=row['mode'],row['protocol'];run='CD-operation-matrix-'+('plain-' if mode=='plain' else 'encrypted-')+uuid.uuid4().hex[:12]
        dest=evidence/f'{mode}-{p}'
        script='test-direct-mount-matrix.py' if mode=='plain' else 'run-finder-operation-matrix.py'
        source=('--physical-root' if mode=='plain' else '--cipher-root',row['physical_root']) if row.get('physical_root') else ('--container',row['container'])
        cmd=[sys.executable,str(base/script),'--mount',row['mount'],'--domain-id',row['domain_id'],'--run',run,'--evidence-dir',str(dest),'--phase-timeout',str(v.phase_timeout),'--allow-write',*source]
        if v.dry_run: print(mode,p,cmd);return None
        with (evidence/f'{mode}-{p}.log').open('x') as log:rc=subprocess.run(cmd,stdout=log,stderr=subprocess.STDOUT).returncode
        passed=[]
        for phase in PHASES:
            f=dest/(phase+'.json')
            if f.is_file() and json.loads(f.read_text()).get('passed') is True:passed.append(phase)
        ok=rc==0 and tuple(passed)==PHASES
        consecutive=0
        for phase in PHASES:
            if phase not in passed: break
            consecutive+=1
        return {'mode':mode,'protocol':p,'mount':row['mount'],'run':run,'exit':rc,'phases':passed,'passed':ok,'operations':6*max(0,consecutive-1)}
    if v.dry_run:
        for row in rows:execute(row)
        print('DRY RUN ONLY; no mutations.');return 0
    with concurrent.futures.ThreadPoolExecutor(max_workers=v.jobs) as pool:
        futures={pool.submit(execute,row):row for row in rows}
        for task in concurrent.futures.as_completed(futures):
            row=futures[task]
            try:result=task.result()
            except Exception as e:result={'mode':row['mode'],'protocol':row['protocol'],'mount':row['mount'],'passed':False,'operations':0,'error':str(e)}
            results.append(result)
            (evidence/'summary.json').write_text(json.dumps(sorted(results,key=lambda r:(r['mode'],r['protocol'])),indent=2))
            (evidence/'coverage.md').write_text(coverage_markdown(results,v.expected_build),encoding='utf-8')
            print(result['mode'],result['protocol'],'PASS' if result['passed'] else 'FAIL',flush=True)
    end=installed_build(v.expected_build)
    if end!=start:raise ValueError('Installed build changed during the matrix; do not count this run as accepted')
    (evidence/'build-after.json').write_text(json.dumps(end,indent=2))
    (evidence/'coverage.md').write_text(coverage_markdown(results,v.expected_build,same_build=True),encoding='utf-8')
    print(f'{sum(r["passed"] for r in results)}/12 mounted matrices passed; {sum(r["operations"] for r in results)}/432 operation cases.')
    return 0 if len(results)==12 and all(r['passed'] for r in results) else 1
if __name__=='__main__':sys.exit(main())
