#!/usr/bin/env bash
# Formal release acceptance; no installed user domains are selected implicitly.
set -euo pipefail
cd "$(dirname "$0")/.."
usage(){ echo 'Usage: scripts/test-release-mixed.sh --manifest <12-isolated-domains.json> --evidence-dir <new-dir> --expected-build <number> --allow-write [--jobs 1-4] [--dry-run]'; }
manifest= evidence= build= jobs=4 allowed=0 dry=0
while (($#)); do
 case "$1" in
  --manifest) manifest=${2:?}; shift 2;;
  --evidence-dir) evidence=${2:?}; shift 2;;
  --expected-build) build=${2:?}; shift 2;;
  --jobs) jobs=${2:?}; shift 2;;
  --allow-write) allowed=1; shift;;
  --dry-run) dry=1; shift;;
  --help|-h) usage; exit 0;;
  *) usage; exit 2;;
 esac
done
[[ -n "$manifest" && -n "$evidence" && "$build" =~ ^[0-9]+$ && "$jobs" =~ ^[1-4]$ && ! -e "$evidence" ]] || { usage; exit 2; }
[[ "$dry" = 1 || "$allowed" = 1 ]] || { echo 'Explicit --allow-write for the 12 isolated domains required' >&2; exit 2; }
# Validate the fixture manifest before running expensive source regression.
PYTHONDONTWRITEBYTECODE=1 python3 scripts/run-mounted-mixed-regression.py --manifest "$manifest" --evidence-dir "$evidence/mounted" --expected-build "$build" --jobs "$jobs" --dry-run
if [[ "$dry" = 1 ]]; then
 scripts/test-reliability-gates.sh all --dry-run
 echo 'DRY RUN ONLY: no builds, no mounts mutated.'
 exit 0
fi
# External evidence only. Refuse any evidence below a File Provider mount.
python3 -c 'import pathlib,sys;p=pathlib.Path(sys.argv[1]).resolve();c=(pathlib.Path.home()/"Library/CloudStorage").resolve();assert p!=c and c not in p.parents and not p.exists()' "$evidence"
mkdir -p "$evidence"
scripts/test-reliability-gates.sh all 2>&1 | tee "$evidence/source-regression.log"
PYTHONDONTWRITEBYTECODE=1 python3 scripts/run-mounted-mixed-regression.py --manifest "$manifest" --evidence-dir "$evidence/mounted" --expected-build "$build" --allow-write --jobs "$jobs" 2>&1 | tee "$evidence/mounted.log"
echo 'Source and 432 actual mounted mixed-operation cases passed. Native GUI gesture/cold-state evidence remains a separate release checklist.'
