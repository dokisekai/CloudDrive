#!/bin/bash
# Isolated SwiftUI/AppKit static layout fixtures. Never launches CloudDrive or reads vaults.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
work=.build/localization-layout-verification
mkdir -p "$work"
python3 - "$work" <<'PY'
import pathlib,sys,json
work=pathlib.Path(sys.argv[1]);root=pathlib.Path('Sources/CloudDriveSupport/Localization').resolve()
locales=sorted(p.name[:-6] for p in root.glob('*.lproj'));assert len(locales)>=82,len(locales)
d={'root':str(root),'locales':locales,
'settings':['tab_general','ui.transfers.71b553436f','ui.storage.5f47159f09','tab_ignore_rules','ui.diagnostic_logs.5a425381b9','tab_about'],
'sidebar':['ui.overview.8d76c09249','ui.encrypted_vaults.32abedbbd8','ui.direct_mounts.9a506e752b','sidebar_drives','ui.transfers.5c518d1800','conflict_center_title','ui.activity_log.3cc3b357ca','ui.settings.8d4d0d8541'],
'heading':['ui.transfer_center.21c342dc95','ui.processing_1_tasks_2_operations.a5cc5f6bce','ui.1_tasks_2_operations_pending.940805fb64','ui.1_tasks_need_attention.99166c49c4','ui.no_active_transfers.58f0fa8559'],
 'tiles':['ui.active.651d93f503','ui.completed_transfers.3f35a82636','ui.current_issues.cc7b13be61','ui.past_read_errors.4e721f0718']}
(work/'input.json').write_text(json.dumps(d,ensure_ascii=False))
PY
swiftc -parse-as-library scripts/localization-layout-probe.swift Sources/CloudDrive/Presentation/LocalizedLayoutMetrics.swift -o "$work/layout-probe"
"$work/layout-probe" "$work/input.json" "$work/report.json"
swiftc -parse-as-library scripts/localization-summary-probe.swift -o "$work/summary-probe"
"$work/summary-probe" "$work/input.json" "$work/summary-report.json"
echo 'Synthetic SwiftUI layout measurements only; actual installed App/Finder and VoiceOver verification remain separate.'
