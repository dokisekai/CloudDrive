#!/usr/bin/env bash
# Serial, explicit gates. Only isolated fixtures; never operates installed Finder domains.
set -euo pipefail
cd "$(dirname "$0")/.."
usage() {
  cat <<'USAGE'
Usage: scripts/test-reliability-gates.sh {core|protocol|localization|all|live} [--dry-run]
  core      Default and timeline full suites + focused suites + synthetic evidence tests.
  protocol  Six isolated standard protocol suites, concurrency and loopback faults.
  localization  Localization source/bundle checks and isolated SwiftUI layout fixtures.
  all       Core, localization layout, then protocol, serially.
  live      Print the deferred installed-app/Finder acceptance checklist only.
  --dry-run Print exact planned commands; no tests, writes, builds or connections.
Protocol needs local Docker, rclone, Python, Swift and signing prerequisites.
Optionally set CD_TEST_RELEASE_APP to a signed distribution for bridge verification.
USAGE
}
if [[ $# -eq 0 ]]; then usage; exit 2; fi
mode=$1; shift
case "$mode" in -h|--help) usage; exit 0;; core|protocol|localization|all|live) ;; *) usage >&2; exit 2;; esac
dry=0
if [[ $# -eq 1 && "$1" = --dry-run ]]; then dry=1; shift; fi
if [[ $# -ne 0 ]]; then usage >&2; exit 2; fi

live_plan() {
  cat <<'PLAN'
LIVE NOT RUN. Requires separate authorization and a confirmed installed build.
Only explicitly isolated CD-Live-* domains and new unique fixture paths.
1. Record build and domain IDs; capture queue/remote inventory before writes.
2. Native Finder copy/move (files, directories, mixed) + cold read; actual
   Download Now/Remove Download and Quick Action ignore enable/disable.
3. Multi-select rename/delete, deep tree, old placeholder retirement without
   opening it; verify stable IDs, remote encrypted paths/hashes and no revival.
4. Historical upload/move recovery: exact receipt and identity, no duplicate
   writes, fresh same-name replacement unchanged; retain unresolved outcomes.
5. Single-vault scan button / full and incremental checkpoints; distinguish
   local metadata from actual Finder/remote byte validation.
6. Phase-three concurrency matrix of isolated fixtures; capture ordering,
   same-slot versions, independent paths, failures, and physical inventory.
7. Cache-first directory browsing, offline retention, local incremental changes,
   eventual external removal/reappearance with verified new identity and hashes.
8. Fixed-download/inherited policy, repeated independent native copy, cancel
   waiting transfer, and verify one successful terminal state or retained error.
See docs/testing/README.md and docs/testing/finder-native-automation-runbook.md.
Use scripts/run-finder-operation-matrix.py only with explicit disposable-domain
and ciphertext-root authorization; mounted CLI operations are not GUI gestures.
Use scripts/run-mounted-mixed-regression.py with an explicit 12-domain fixture manifest
for the full encrypted + plaintext six-protocol mixed matrix. All 12 cases must
pass before release; this does not replace required native GUI gesture checks.
Use scripts/report-finder-operation-coverage.py for evidence, not optimistic status.
PLAN
}
if [[ "$mode" = live ]]; then live_plan; exit 0; fi

if [[ $dry = 0 ]]; then
  mkdir -p .build
  report=$(mktemp -d "$(pwd)/.build/reliability-gates.XXXXXX")
  printf 'Gate evidence directory: %s\n' "$report"
  printf 'mode=%s started_utc=%s\n' "$mode" "$(date -u +%FT%TZ)" > "$report/summary.log"
  git rev-parse HEAD > "$report/revision.txt"
  git status --short > "$report/worktree.txt"
  trap 'rc=$?; printf "exit=%s finished_utc=%s\n" "$rc" "$(date -u +%FT%TZ)" >> "$report/summary.log"; printf "Evidence retained: %s\n" "$report"; exit "$rc"' EXIT
else
  report='<new-unique-report-dir>'
fi

run_gate() {
  local label=$1; shift
  printf '[%s]' "$label"; printf ' %q' "$@"; printf '\n'
  if [[ $dry = 1 ]]; then return 0; fi
  # The underlying isolated test.sh retains a failed fixture; this wrapper
  # preserves every stdout/stderr and exit status (including protocol logs).
  local rc=0
  "$@" 2>&1 | tee "$report/$label.log" || rc=$?
  printf '%s exit=%s\n' "$label" "$rc" >> "$report/summary.log"
  return "$rc"
}

core() {
  # RegressionCatalog.select makes --regression-only a strict subset of --all
  # (omits Smoke). Prefer an explicit full run with each admission configuration
  # instead of rebuilding/running essentially the same default plan twice.
  run_gate core-default env CLOUDDRIVE_TEST_FILE_SLOT_TIMELINE=0 CLOUDDRIVE_TEST_DIRECTORY_MOVE=0 scripts/test.sh --all
  run_gate core-timeline env CLOUDDRIVE_TEST_FILE_SLOT_TIMELINE=1 CLOUDDRIVE_TEST_DIRECTORY_MOVE=1 scripts/test.sh --all
  run_gate file-provider scripts/test.sh --file-provider-state-only
  run_gate directory-relocation-admission env CLOUDDRIVE_TEST_FILE_SLOT_TIMELINE=1 CLOUDDRIVE_TEST_DIRECTORY_MOVE=1 \
    scripts/test.sh --suite DirectoryRelocationAdmission
  run_gate namespace-dependencies scripts/test.sh --wal-namespace-dependencies-only
  run_gate identity-handoff scripts/test.sh --queue-identity-handoff-only
  run_gate queue-timeline-property scripts/test.sh --queue-timeline-property-only
  run_gate vault-consistency scripts/test.sh --vault-consistency-scan-only
  run_gate download-resume scripts/test.sh --remote-download-resume-only
  run_gate activity-audit scripts/test.sh --audit-activity-only
  run_gate webdav-error-audit scripts/test.sh --webdav-error-audit-only
  run_gate stability scripts/test.sh --stability-only
  run_gate localization env PYTHONDONTWRITEBYTECODE=1 python3 scripts/test-localization.py
  run_gate diagnostics-parser env PYTHONDONTWRITEBYTECODE=1 python3 scripts/test-fileprovider-diagnostics.py
  run_gate finder-matrix-verifier env PYTHONDONTWRITEBYTECODE=1 python3 scripts/test-finder-live-matrix-regression.py
  run_gate mixed-mode-matrix-verifier env PYTHONDONTWRITEBYTECODE=1 python3 scripts/test-mounted-mixed-regression.py
  run_gate native-copy-matrix-verifier env PYTHONDONTWRITEBYTECODE=1 python3 scripts/test-finder-native-copy-matrix-regression.py
  run_gate native-smoke-verifier env PYTHONDONTWRITEBYTECODE=1 python3 scripts/test-finder-native-smoke-regression.py
  run_gate concurrent-matrix-evidence env PYTHONDONTWRITEBYTECODE=1 python3 scripts/test-concurrent-matrix-evidence.py
  run_gate fault-window-evidence env PYTHONDONTWRITEBYTECODE=1 python3 scripts/test-live-fp-fault-window-evidence.py
  run_gate fixture-queue-history env PYTHONDONTWRITEBYTECODE=1 python3 scripts/test-live-fixture-queue-history.py
  run_gate namespace-admission-policy scripts/test-namespace-admission-policy.sh
}
protocol() {
  # Do not inherit caller settings that silently restrict the full protocol matrix.
  run_gate protocol env -u CD_TEST_DOWNLOAD_ONLY -u CD_TEST_STRESS_ONLY -u CD_TEST_DIRECTORY_MOVE_ONLY \
    CD_TEST_DEEP=1 CD_TEST_VFS=1 CD_TEST_SANDBOX=1 \
    "CD_TRANSFER_REPORT_DIR=$report/protocol" scripts/test-transfer-contract.sh
  # Plaintext and encrypted providers share the protocol contract; never
  # silently omit the plaintext provider from release regression.
  run_gate direct-mapping env -u CD_TEST_DOWNLOAD_ONLY -u CD_TEST_STRESS_ONLY -u CD_TEST_DIRECTORY_MOVE_ONLY \
    CD_TEST_SANDBOX=1 "CD_NAS_REPORT=$report/direct-mapping-detail.log" scripts/test-direct-mapping.sh all
  run_gate webdav-move-loopback scripts/test-webdav-move-loopback.sh
  # Directory pointer moves and historical pendingMove no-op safety have a
  # distinct live-server probe entry; full transfer contract does not select it.
  run_gate directory-move env -u CD_TEST_DOWNLOAD_ONLY -u CD_TEST_STRESS_ONLY \
    CD_TEST_DEEP=1 CD_TEST_VFS=1 CD_TEST_SANDBOX=1 CD_TEST_DIRECTORY_MOVE_ONLY=1 \
    "CD_NAS_REPORT=$report/directory-move-detail.log" scripts/test-storage-protocols.sh all
}
localization_layout() {
  run_gate localization-layout scripts/test-localization-layout.sh
  if [[ -n "${CD_TEST_RELEASE_APP:-}" ]]; then
    run_gate localization-bundle env PYTHONDONTWRITEBYTECODE=1 python3 scripts/test-localization.py "$CD_TEST_RELEASE_APP"
  fi
}
case "$mode" in
  core) core;;
  protocol) protocol;;
  localization) run_gate localization env PYTHONDONTWRITEBYTECODE=1 python3 scripts/test-localization.py; localization_layout;;
  all) core; localization_layout; protocol;;
esac
if [[ "$dry" = 1 ]]; then printf 'DRY RUN ONLY: no gate was executed.\n'; else
  printf 'Selected automated gates passed. Installed-app live checks NOT RUN.\n'
fi
