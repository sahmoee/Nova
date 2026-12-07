#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
python3 - "$scratch/main.swift" <<'PY'
from pathlib import Path
import sys
source = Path('Nova/Services/AISearchService.swift').read_text()
policy = source[source.index('enum AIProvider:'):source.index('enum AISearchError:')]
Path(sys.argv[1]).write_text(policy + """
func check(_ stored: String?, _ grant: Bool, _ custom: Bool, _ expected: AIProvider) {
    precondition(AIProvider.selection(storedValue: stored, hasFamilyAccess: grant,
                                     hasCustomWorker: custom) == expected)
}
check(nil, false, false, .local)
check(nil, true, false, .worker)
check(nil, false, true, .worker)
check("local", true, true, .local)
check("worker", false, false, .worker)
check("chatGPT", false, true, .local)
check("chatGPT", true, true, .worker)
check("unknown", true, true, .local)
print("8 Nova AI provider selection checks passed")
""")
PY
swiftc "$scratch/main.swift" -o "$scratch/checks"
"$scratch/checks"

python3 - <<'PYROUTING'
from pathlib import Path
service = Path("Nova/Services/AISearchService.swift").read_text()
assert "ChatGPTSession" not in service
assert "NovaWorkerTransport.session.data(for: request)" in service
assert "guard !SafeMode.isOn, provider == .worker, base == workerURL" in service
assert "if Self.isConfigured" in service and "return localKeywordMatch(query, in: items)" in service
print("Worker-only online search, request invalidation, and local library fallback wired")
PYROUTING
