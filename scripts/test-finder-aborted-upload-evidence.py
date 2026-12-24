#!/usr/bin/env python3
"""Validate evidence from a controlled isolated Finder half-upload/delete recovery run.

Reads only already captured evidence; does not edit a vault or trigger a transfer.
The run must contain one six-file/four-directory synthetic copy, actual network
half/drop records, exact queue history before and after provider restart, final
retirement and independent physical ciphertext baseline comparison.
"""
import argparse
import json
from pathlib import Path


def require(condition, message):
    if not condition:
        raise ValueError(message)


def read(path):
    return json.loads(path.read_text())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--evidence', type=Path, required=True)
    parser.add_argument('--tag', default='half-a')
    parser.add_argument('--physical', default='half-offline-restart-physical.json')
    a = parser.parse_args()
    require(Path(a.tag).name == a.tag and Path(a.physical).name == a.physical, 'Unsafe evidence name')
    root = a.evidence.resolve(strict=True)
    before = read(root / f'window-{a.tag}.json')
    offline = read(root / 'offline-a.json')['rows']
    restarted = read(root / 'offline-a-after-restart.json')['rows']
    terminal = read(root / f'window-{a.tag}-terminal.json')
    physical = read(root / a.physical)
    events = [json.loads(line) for line in (root / 'proxy-events.jsonl').read_text().splitlines() if line.strip()]
    initial = before['observations']; old = before['rows']
    require(len(initial) == 10 and set(initial) == set(old) == set(offline) == set(restarted) == set(terminal), 'Complete exact identity set required')
    require(len({x['sid'] for x in initial.values()}) == 10, 'Synthetic identities must be unique')
    files = [k for k in initial if k.endswith('.bin')]
    require(len(files) == 6, 'Expected exactly six file uploads')
    for k in files:
        row = old[k]
        require(row['known'] and initial[k]['flags']['isUploading'] and not initial[k]['flags']['isUploaded'], 'File was not actively unconfirmed at capture')
        require(any(x['attempted'] == 1 and x['state'] == 'sending' for x in row['authority']), 'File not durably attempted')
        require(any(x['started_at'] is not None for x in row['legacy']), 'Missing exact legacy claim')
    half = {x['pathHash']: x for x in events if x['method'] == 'PUT' and x['event'] == 'half'}
    drops = {x['pathHash']: x for x in events if x['method'] == 'PUT' and x['event'] == 'offline-drop' and x['forwarded'] > 0}
    require(len(half) == len(drops) == 6 and set(half) == set(drops), 'Six actual truncated PUT streams not established')
    for key, cut in drops.items():
        require(0.5 <= cut['forwarded'] / cut['size'] < 0.6 and cut['forwarded'] == half[key]['forwarded'] and cut['at'] >= half[key]['at'], 'Wrong half/drop byte proof')
    for snapshot in (offline, restarted):
        require(all(x['known'] for x in snapshot.values()), 'Offline snapshot lost exact ownership')
        require(any(x['wal'] for x in snapshot.values()), 'No evidence of durable outstanding work')
    for k, row in terminal.items():
        require(row['known'] and row['stable_id'] == initial[k]['sid'] and not row['legacy'] and not row['wal'] and not row['authority'], 'Unfinished or mismatched former identity')
        history = row['exact_history']
        require(history['finder_retirement'], 'Missing native identity retirement')
        if k in files:
            require(any(x['operation_type'] == 'createFile' and x['attempted'] == 1 and x['state'] == 'cancelled' for x in history['authority']), 'Attempted upload falsely confirmed or not cancelled')
    require(physical.get('physicalUnchanged') is True and len(physical.get('items', {})) == 10, 'Independent ciphertext baseline not restored')
    print('PASS six half-uploaded streams cancelled by exact directory deletion; 10 former identities retired, no remaining queue work, ciphertext restored')


if __name__ == '__main__':
    main()
