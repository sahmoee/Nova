#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
cat > "$scratch/main.swift" <<'SWIFT'
import Foundation

enum NovaIdentifiers { enum WorkerPath { static let health = "health"; static let titles = "titles" } }

let hosted = NovaWorkerConfiguration.defaultBaseURL
precondition(NovaWorkerConfiguration.credentialEndpoint("") == hosted)
precondition(NovaWorkerConfiguration.credentialEndpoint("https://FRAMETV-AI-WORKER.STOCKED.WORKERS.DEV/nova/") == hosted)
precondition(NovaWorkerConfiguration.credentialEndpoint("https://frametv-ai-worker.stocked.workers.dev:8443/") != hosted)
precondition(NovaWorkerConfiguration.credentialEndpoint("https://frametv-ai-worker.stocked.workers.dev/custom") != hosted)
precondition(NovaWorkerConfiguration.credentialEndpoint("http://worker.example") == nil)
precondition(NovaWorkerConfiguration.credentialEndpoint("https://u:p@worker.example/ai") == nil)
precondition(NovaWorkerConfiguration.credentialEndpoint("https://worker.example/ai?token=abc") == nil)
let endpoint = NovaWorkerConfiguration.credentialEndpoint("https://WORKER.example:443/one/")!
let binding = NovaWorkerCredential(endpoint: endpoint, token: "test-bearer-only")
precondition(binding.token(for: URL(string: "https://worker.example/one")!) == "test-bearer-only")
precondition(binding.token(for: URL(string: "https://worker.example/two")!) == nil)
precondition(binding.token(for: URL(string: "https://other.example/one")!) == nil)
precondition(NovaWorkerCredential(endpoint: endpoint, token: "a\r\nb").token(for: URL(string: endpoint)!) == nil)
precondition(NovaWorkerConfiguration.healthEndpoint(base: URL(string: hosted)!).absoluteString == hosted + "/health")
let enrollment = try NovaFamilyAccess.unlockRequest(code: " 0137 ")
precondition(enrollment.url?.absoluteString == hosted + "/family/unlock")
precondition(enrollment.httpMethod == "POST" && enrollment.value(forHTTPHeaderField: "Authorization") == nil)
let body = try JSONDecoder().decode([String: String].self, from: enrollment.httpBody!)
precondition(body == ["code": "0137"])
for bad in ["123", "12345", "１２３４", "1 23", "abcd"] {
    precondition((try? NovaFamilyAccess.unlockRequest(code: bad)) == nil)
}
let protectedAddress = "https://private.example/nova"
precondition(NovaWorkerConfiguration.routingBase(savedAddress: protectedAddress, boundEndpoint: nil, preferHosted: false).absoluteString == hosted)
precondition(NovaWorkerConfiguration.routingBase(savedAddress: protectedAddress, boundEndpoint: protectedAddress, preferHosted: false).absoluteString == protectedAddress)
precondition(NovaWorkerConfiguration.routingBase(savedAddress: protectedAddress, boundEndpoint: protectedAddress, preferHosted: true).absoluteString == hosted)
precondition(NovaWorkerConfiguration.routingBase(savedAddress: protectedAddress, boundEndpoint: "https://other.example/nova", preferHosted: false).absoluteString == hosted)
let search = try NovaWorkerConfiguration.titlesRequest(base: URL(string: hosted)!, query: " space movies ", mode: nil, count: nil,
    headers: ["Authorization": "Bearer synthetic-only"])
precondition(search.url?.absoluteString == hosted + "/titles")
precondition(search.httpMethod == "POST" && search.cachePolicy == .reloadIgnoringLocalCacheData)
precondition(search.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-only")
let searchBody = try JSONDecoder().decode([String: String].self, from: search.httpBody!)
precondition(searchBody == ["query": "space movies"])
let collection = try NovaWorkerConfiguration.titlesRequest(base: URL(string: hosted)!, query: "two", mode: "collections", count: 500, headers: [:])
let collectionBody = try JSONSerialization.jsonObject(with: collection.httpBody!) as? [String: Any]
precondition(collectionBody?["mode"] as? String == "collections" && collectionBody?["count"] as? Int == 8)
for invalid in [" ", String(repeating: "🎬", count: 1_001)] {
    precondition((try? NovaWorkerConfiguration.titlesRequest(base: URL(string: hosted)!, query: invalid, mode: nil, count: nil, headers: [:])) == nil)
}
let granted = Data("""
{"token":"example-test-only-token","expiresAt":"2027-01-01T00:00:00.123Z"}
""".utf8)
let now = Date(timeIntervalSince1970: 1_700_000_000)
let session = try NovaFamilyAccess.readGrant(data: granted, status: 200, now: now)
precondition(session.token(for: URL(string: hosted)!, now: now) == "example-test-only-token")
precondition(session.token(for: URL(string: "https://example.com/nova")!, now: now) == nil)
precondition(session.token(for: URL(string: hosted)!, now: .distantFuture) == nil)
for (status, expected): (Int, NovaFamilyAccess.Error) in [(401, .invalidCode), (429, .tryLater), (404, .unavailable)] {
    do {
        _ = try NovaFamilyAccess.readGrant(data: granted, status: status, now: now)
        preconditionFailure("unexpected grant")
    } catch let error as NovaFamilyAccess.Error {
        precondition(error == expected)
    }
}
print("Nova Worker URL, credential binding, and family unlock contract checks passed")
SWIFT
swiftc Nova/Services/NovaWorkerConfiguration.swift "$scratch/main.swift" -o "$scratch/checks"
"$scratch/checks"

python3 - <<'PYKEYCHAIN'
from pathlib import Path
store = Path("Nova/Services/KeychainStore.swift").read_text()
ai = Path("Nova/Services/AISearchService.swift").read_text()
assert "query[kSecUseDataProtectionKeychain as String] = true" in store
assert ("#if os(macOS)" in store and "KeychainStore.familyAccessAccount" in ai)
assert store.count("localQuery(for: account)") >= 2
print("Family grants use the device-only Keychain on native macOS, without moving legacy entries")
PYKEYCHAIN
