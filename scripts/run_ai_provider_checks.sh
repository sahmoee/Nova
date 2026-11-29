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
func check(_ stored: String?, _ legacy: Bool, _ support: Bool, _ expected: AIProvider) {
    precondition(AIProvider.selection(storedValue: stored, legacyEndpointConfigured: legacy,
                                     chatGPTSignInSupported: support) == expected)
}
check(nil, false, false, .local)
check(nil, false, true, .chatGPT)
check(nil, true, false, .worker)
check(nil, true, true, .worker)
check("local", true, true, .local)
check("worker", false, false, .worker)
check("chatGPT", true, false, .chatGPT)
check("unknown", true, false, .local)
print("8 Nova AI provider selection checks passed")
""")
PY
swiftc "$scratch/main.swift" -o "$scratch/checks"
"$scratch/checks"
