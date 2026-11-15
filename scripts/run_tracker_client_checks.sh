#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
task_tmp_dir=$(mktemp -d)
trap 'rm -rf "$task_tmp_dir"' EXIT
python3 - "$task_tmp_dir/TrackingProvider.swift" <<'PY'
from pathlib import Path
import sys
source = Path('Nova/Services/Tracking/TrackingProvider.swift').read_text()
source = source[:source.index('// MARK: - New-episode availability notifier')]
start = source.index('// MARK: - Trakt conformance')
end = source.index('// MARK: - Nova Tracker', start)
source = source[:start] + source[end:]
Path(sys.argv[1]).write_text(source)
PY
swiftc "$task_tmp_dir/TrackingProvider.swift" scripts/TrackerClientChecks.swift -o "$task_tmp_dir/checks"
"$task_tmp_dir/checks"
