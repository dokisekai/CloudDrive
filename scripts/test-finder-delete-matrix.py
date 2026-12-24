#!/usr/bin/env python3
"""Six native Finder delete selections on the isolated CD-Live-WebDAV fixture.
Prepare only creates tiny disposable samples. Baseline/verify are read-only and
never perform deletion. The operator selects the specified roots in Finder.
The signed queue-proof helper supplies exact stable-ID history; an optional
local loopback backing directory proves physical Cryptomator paths and buckets.
"""
import argparse
import hashlib
import json
import pathlib
import re
import subprocess

CASES = {
    '01-single-file': ('a.txt',),
    '02-single-folder': ('a',),
    '03-multiple-files': ('a.txt', 'b.txt'),
    '04-multiple-folders': ('a', 'b'),
    '05-mixed': ('a.txt', 'b'),
    '06-mixed-deep': ('a.txt', 'b'),
}
FILES = {
    '01-single-file': ('a.txt',),
    '02-single-folder': ('a/leaf.txt',),
    '03-multiple-files': ('a.txt', 'b.txt'),
    '04-multiple-folders': ('b/leaf.txt',),
    '05-mixed': ('a.txt',),
    '06-mixed-deep': ('a.txt', 'b/leaf.txt', 'b/inner/leaf.txt', 'b/inner/deep/leaf.txt'),
}
EMPTY = {'04-multiple-folders': ('a',), '05-mixed': ('b',), '06-mixed-deep': ('b/inner/empty',)}


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def buckets(backing):
    return {str(x) for p in (backing / 'd').iterdir() if p.is_dir() for x in p.iterdir() if x.is_dir()}


def eval_item(path):
    output = subprocess.check_output(['fileproviderctl', 'evaluate', str(path)], text=True)
    match = re.search(r'itemIdentifier = "(fp_[^"]+)"', output)
    if not match or 'isUploaded = 1' not in output:
        raise RuntimeError(f'Not confirmed uploaded: {path}')
    return match.group(1)


def query(helper, request):
    proc = subprocess.run([str(helper)], input=json.dumps(request), text=True, capture_output=True, check=True)
    result = json.loads(proc.stdout)
    if not result.get('available'):
        raise RuntimeError(result)
    return result['rows']


def logical_paths():
    paths = {'root'}
    for case, files in FILES.items():
        paths.add(case)
        paths.add(case + '/keep.txt')
        for rel in files + EMPTY.get(case, ()):
            p = pathlib.PurePosixPath(case) / rel
            paths.add(str(p))
            paths.update(str(x) for x in p.parents if str(x) != '.')
    return sorted(paths)


def selected(case, rel):
    return any(rel == case + '/' + name or rel.startswith(case + '/' + name + '/') for name in CASES[case])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('phase', choices=['prepare', 'baseline', 'verify'])
    parser.add_argument('--run', required=True)
    parser.add_argument('--state', required=True, type=pathlib.Path)
    parser.add_argument('--queue-proof', type=pathlib.Path)
    parser.add_argument('--backing', required=True, type=pathlib.Path, help='Exact isolated CD-Live-WebDAV ciphertext root')
    parser.add_argument('--completed', nargs='*', choices=tuple(CASES), default=list(CASES))
    args = parser.parse_args()
    if not re.fullmatch(r'CD-concurrent-delete-six-[A-Za-z0-9-]{4,60}', args.run):
        parser.error('Explicit isolated delete-six run required')
    root = pathlib.Path.home() / 'Library/CloudStorage/CloudDrive-CD-Live-WebDAV' / args.run
    backing = args.backing.resolve(strict=True)
    if backing.name != 'CD-Live-WebDAV' or not str(backing).startswith('/private/tmp/clouddrive-live-'):
        parser.error('Only isolated loopback backing is allowed')
    if root.parent.is_symlink() or root.is_symlink() or args.state.is_symlink():
        raise RuntimeError('Unexpected symlink')
    if args.phase == 'prepare':
        if root.exists() or args.state.exists():
            raise FileExistsError('Use a new isolated fixture and state path')
        state = {'run': args.run, 'backing': str(backing), 'before_buckets': sorted(buckets(backing))}
        root.mkdir()
        for case, files in FILES.items():
            for rel in files + ('keep.txt',):
                p = root / case / rel
                p.parent.mkdir(parents=True, exist_ok=True)
                with p.open('xb') as out:
                    out.write((case + '/' + rel + '\n').encode())
            for rel in EMPTY.get(case, ()):
                (root / case / rel).mkdir(parents=True, exist_ok=True)
        args.state.write_text(json.dumps(state, indent=2))
        print('Created tiny isolated fixture:', root, 'Finder selections:', CASES)
        return
    if not args.queue_proof:
        parser.error('--queue-proof required for read-only verification')
    state = json.loads(args.state.read_text())
    if state['run'] != args.run or state['backing'] != str(backing):
        raise RuntimeError('State mismatch')
    if args.phase == 'baseline':
        obs = {k: eval_item(root if k == 'root' else root / k) for k in logical_paths()}
        request = {'protocol': 'WebDAV', 'run': args.run, 'observations': obs, 'faultHistory': True}
        rows = query(args.queue_proof, request)
        if not all(rows[k].get('known') and not rows[k]['legacy'] and not rows[k]['wal'] for k in obs):
            raise RuntimeError('Fixture is not fully confirmed')
        physical = {}
        for k, row in rows.items():
            entry = row.get('directory') or row.get('file')
            p = backing.parent / entry['remote_path'].lstrip('/')
            if not p.is_relative_to(backing) or not p.exists():
                raise RuntimeError(f'Invalid physical path for {k}')
            physical[k] = str(p)
        preserved = {}
        selected_paths = {case: set() for case in CASES}
        keep_buckets = set()
        for k, path in physical.items():
            p = pathlib.Path(path)
            paths = {p, *p.rglob('*')} if p.is_dir() else {p}
            if k != 'root':
                parent = p.parent
                # A child's wrapper/file lives in its logical parent's hash bucket.
                # Each selected descendant proves the bucket including dirid.c9r.
                parent_key = str(pathlib.PurePosixPath(k).parent)
                if parent_key == '.':
                    parent_key = 'root'
                parent_selected = next((c for c in CASES if selected(c, parent_key)), None)
                if parent_selected:
                    selected_paths[parent_selected].update([parent, *([parent / 'dirid.c9r'] if (parent / 'dirid.c9r').exists() else [])])
                else:
                    keep_buckets.add(str(parent))
            case = next((c for c in CASES if selected(c, k)), None)
            if case:
                selected_paths[case].update(paths)
            else:
                preserved.update({str(x): 'dir' if x.is_dir() else digest(x) for x in paths})
        for bucket in keep_buckets:
            backup = pathlib.Path(bucket) / 'dirid.c9r'
            if backup.exists():
                preserved[str(backup)] = digest(backup)
        fresh_buckets = buckets(backing) - set(state['before_buckets'])
        # Only new bucket directories belonging to this run may be considered.
        # All nonempty buckets are matched from exact child paths; remaining
        # fresh buckets must equal the number of explicitly empty selected dirs.
        known_selected_buckets = {str(p) for paths in selected_paths.values() for p in paths if str(p) in fresh_buckets}
        empty_buckets = fresh_buckets - keep_buckets - known_selected_buckets
        if len(empty_buckets) != sum(len(x) for x in EMPTY.values()):
            raise RuntimeError(f'Unexpected unmatched new buckets: {len(empty_buckets)}; refuse ambiguous proof')
        for p in empty_buckets:
            if {x.name for x in pathlib.Path(p).iterdir()} != {'dirid.c9r'}:
                raise RuntimeError('Unmatched bucket is not a known empty directory')
        state.update(observations=obs, rows=rows, physical=physical, preserved=preserved,
                     selected={c: sorted(map(str, p)) for c, p in selected_paths.items()}, empty_buckets=sorted(empty_buckets))
        args.state.write_text(json.dumps(state, indent=2))
        print('Baseline confirmed:', len(obs), 'identities;', len(empty_buckets), 'empty directory buckets')
        return
    if 'rows' not in state:
        raise RuntimeError('Baseline required')
    completed = set(args.completed)
    req = {'protocol': 'WebDAV', 'run': args.run, 'observations': state['observations'], 'former': state['rows'], 'faultHistory': True}
    rows = query(args.queue_proof, req)
    for case in sorted(completed):
        for k, old in state['rows'].items():
            if not selected(case, k):
                continue
            row = rows[k]
            exact = row.get('exact_history', {})
            assert not (root / k).exists(), f'Finder path returned: {k}'
            assert exact.get('finder_retirement'), f'Missing exact retirement: {k}'
            assert not row.get('legacy') and not row.get('wal') and not row.get('authority'), f'Unfinished task for deleted item: {k}'
            if k in {case + '/' + n for n in CASES[case]}:
                assert any(a.get('operation_type') == 'delete' and a.get('state') == 'confirmed' and a.get('wal_phase') == 'succeeded' for a in exact.get('authority', [])), f'Missing confirmed root delete: {k}'
        assert all(not pathlib.Path(p).exists() for p in state['selected'][case]), f'Physical ciphertext remains: {case}'
        print('PASS', case, 'stable identities retired, confirmed root receipts, selected ciphertext absent')
    for k, old in state['rows'].items():
        if any(selected(c, k) for c in completed):
            continue
        # Preserve every unselected identity, rather than accepting a new
        # object of the same display name after a faulty reconciliation.
        row = rows[k]
        current = row.get('exact_history', {}).get('current_identity', [])
        assert not row.get('exact_history', {}).get('finder_retirement'), f'Unselected identity retired: {k}'
        assert any(m.get('current_id') == old['object_id'] for m in current), f'Unselected identity changed: {k}'
        assert eval_item(root if k == 'root' else root / k) == state['observations'][k], f'Finder identity changed: {k}'
    for p, h in state['preserved'].items():
        item = pathlib.Path(p)
        assert item.exists() and ('dir' if item.is_dir() else digest(item)) == h, 'Unselected physical data changed'
    for case in CASES:
        assert (root / case / 'keep.txt').read_text() == case + '/keep.txt\n'
    if completed == set(CASES):
        assert all(not pathlib.Path(p).exists() for p in state['empty_buckets']), 'Empty directory content bucket remains'
    print('PASS preserved control, directory pointers, and (when all six complete) empty content buckets')

if __name__ == '__main__':
    main()
