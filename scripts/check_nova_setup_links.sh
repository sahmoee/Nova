#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
cat > "$scratch/main.swift" <<'SWIFT'
import Foundation

enum AppTab: Equatable { case home, discover, library, movies, series, settings }

let key = Data(repeating: 247, count: 32).base64EncodedString()
let code = "ABCDE234~" + key
let link = DeepLink.setupURL(for: code)!
precondition(link.scheme == "nova" && link.host == "setup" && link.query == nil)
precondition(DeepLink.setupCode(from: link) == code)
precondition(DeepLink.setupURL(for: "abcde234~" + key).flatMap(DeepLink.setupCode(from:)) == code)
precondition(DeepLink.setupURL(for: "ABCDE234") == nil)
precondition(DeepLink.setupURL(for: "ABCDE234~bad") == nil)
for rejected in [
    "nova://setup?code=x#\(code)", "nova://admin@setup#\(code)", "https://setup#\(code)",
    "nova://setup.invalid#\(code)", "nova://setup/more#\(code)", "nova://setup:96#\(code)",
] {
    precondition(DeepLink.setupCode(from: URL(string: rejected)!) == nil)
}
print("11 Nova setup-link checks passed")
SWIFT
swiftc Nova/App/DeepLink.swift "$scratch/main.swift" -o "$scratch/checks"
"$scratch/checks"
