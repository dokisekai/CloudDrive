#!/usr/bin/env python3
"""Read-only proof verifier for two exact synthetic Finder interruption runs.

A first file upload and an already-confirmed file's edit each reach a real PUT
half-window, are deleted in Finder, have the connection interrupted, then settle
without a second upload. The final per-run independent ciphertext inventory is
compared to the original test-vault baseline. No live content is changed by this
script, no network requests are made, and no credentials are required.
"""
import argparse
import json
from pathlib import Path


def require(ok, reason):
    if not ok:
        raise ValueError(reason)


def load(root, name):
    return json.loads((root / name).read_text())


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--evidence', type=Path, required=True)
    root = p.parse_args().evidence.resolve(strict=True)
    events = [json.loads(line) for line in (root / 'proxy-events.jsonl').read_text().splitlines() if line.strip()]
    half = {x['pathHash']: x for x in events if x['method'] == 'PUT' and x['event'] == 'half'}
    drops = {x['pathHash']: x for x in events if x['method'] == 'PUT' and x['event'] == 'offline-drop' and x['forwarded'] > 0}
    require(len(half) == 2 and set(half) == set(drops), 'Both exact independent half/drop streams required')
    for key, drop in drops.items():
        require(0.5 <= drop['forwarded'] / drop['size'] < 0.6 and half[key]['forwarded'] == drop['forwarded'] and half[key]['at'] <= drop['at'], 'Half-transfer bytes not proven')
    before_base = load(root, 'edit-base-before.json')
    before_edit = load(root, 'edit-half-before.json')
    require(before_base['sid'] == before_edit['sid'] and before_base['state']['isUploaded'] and not before_base['state']['isUploading'], 'Edit did not begin from the same confirmed identity')
    for tag, operation in [('single-create', 'createFile'), ('edit-half', 'modifyContent')]:
        before = load(root, tag + '-before.json')
        terminal = load(root, tag + '-terminal.json')
        physical = load(root, tag + '-physical.json')
        require(before['state']['isUploading'] and not before['state']['isUploaded'], 'Native upload state not proven')
        require(any(a['operation_type'] == operation and a['attempted'] == 1 and a['state'] == 'sending' for a in before['row']['exact_history']['authority']), 'Missing exact active attempted generation')
        require(terminal['known'] and terminal['stable_id'] == before['sid'] and not terminal['wal'] and not terminal['legacy'] and not terminal['authority'], 'Former owner retained queued work or changed identity')
        history = terminal['exact_history']
        require(history['finder_retirement'], 'Missing Finder identity retirement')
        require(any(a['operation_type'] == operation and a['attempted'] == 1 and a['state'] == 'cancelled' for a in history['authority']), 'Interrupted upload not explicitly cancelled')
        require(any(a['operation_type'] == 'delete' and a['state'] == 'confirmed' for a in history['authority']), 'Missing actual delete receipt')
        if operation == 'modifyContent':
            require(any(a['operation_type'] == 'createFile' and a['state'] == 'confirmed' for a in history['authority']), 'Old confirmed creation must remain true')
        require(physical['physicalUnchanged'] and len(physical['items']) == 10, 'Physical ciphertext baseline not restored')
    print('PASS first upload and existing-file edit interrupted at actual half, cancelled, deleted, retired, and ciphertext restored')


if __name__ == '__main__':
    main()
