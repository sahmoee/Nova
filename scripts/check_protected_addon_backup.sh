#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
scratch=$(mktemp -d -t nova-protected-addons)
trap 'rm -rf "$scratch"' EXIT
# AddonModels also references these unrelated network/catalog types. Isolate
# the backup tests from app boot, third-party packages, Keychain, and networking.
cat > "$scratch/deps.swift" <<'SWIFT'
import Foundation
enum AppNetworking { static let shared = URLSession.shared }
enum ContentType { case movie, series, tv }
struct ContentID {
    init(imdb: String, type: ContentType) {}
    init(addonItemID: String, type: ContentType) {}
}
struct CatalogItem {
    init(contentID: ContentID, title: String, overview: String?, posterURL: URL?, backdropURL: URL?, year: Int?, rating: Double?, genres: [String]) {}
}
SWIFT
cat > "$scratch/main.swift" <<'SWIFT'
import Foundation

func expectFailure(_ name: String, _ work: () throws -> Void) {
    do { try work(); fatalError("Expected failure: \(name)") }
    catch is ProtectedAddonBackup.Failure {}
    catch { fatalError("Unexpected failure type: \(name)") }
}

let passphrase = "Synthetic Purple Jellyfish 84"
let endpoint = URL(string: "https://safe.example/fake-sensitive-token/manifest.json?secret=never-real")!
let source = InstalledAddon(manifestURL: endpoint, name: "Synthetic Configured")
let publicAddon = InstalledAddon(manifestURL: URL(string: "https://public.example/manifest.json")!, name: "Public")
let entries = [
    ProtectedAddonBackup.Entry(addon: source.storageRecord, endpoint: endpoint),
    ProtectedAddonBackup.Entry(addon: publicAddon, endpoint: nil)
]
let first = try ProtectedAddonBackup.seal(entries, passphrase: passphrase)
let second = try ProtectedAddonBackup.seal(entries, passphrase: passphrase)
let diskText = String(decoding: first, as: UTF8.self)
precondition(first != second)
for secret in ["fake-sensitive-token", "never-real", "safe.example", "Synthetic Configured", passphrase] {
    precondition(!diskText.contains(secret))
}
let roundTrip = try ProtectedAddonBackup.open(first, passphrase: passphrase)
precondition(roundTrip.map(\.addon) == entries.map(\.addon))
precondition(roundTrip.map(\.endpoint) == entries.map(\.endpoint))
let ordinary = try JSONEncoder().encode(entries.map(\.addon))
precondition(!String(decoding: ordinary, as: UTF8.self).contains("fake-sensitive-token"))
let metadataOnly = try ProtectedAddonBackup.seal(entries.map { .init(addon: $0.addon, endpoint: nil) }, passphrase: passphrase)
let metadataOpened = try ProtectedAddonBackup.open(metadataOnly, passphrase: passphrase)
precondition(metadataOpened.allSatisfy { $0.endpoint == nil })
for encodedField in ["salt", "ciphertext"] {
    var modified = try JSONSerialization.jsonObject(with: first) as! [String: Any]
    var tampered = Data(base64Encoded: modified[encodedField] as! String)!
    tampered[tampered.startIndex] ^= 1
    modified[encodedField] = tampered.base64EncodedString()
    let edited = try JSONSerialization.data(withJSONObject: modified)
    expectFailure(encodedField) { _ = try ProtectedAddonBackup.open(edited, passphrase: passphrase) }
}
var unknown = try JSONSerialization.jsonObject(with: first) as! [String: Any]
unknown["version"] = 2
let unknownBytes = try JSONSerialization.data(withJSONObject: unknown)
expectFailure("unknown version") { _ = try ProtectedAddonBackup.open(unknownBytes, passphrase: passphrase) }
expectFailure("wrong passphrase") { _ = try ProtectedAddonBackup.open(first, passphrase: "Synthetic Wrong Jellyfish 19") }
expectFailure("weak passphrase") { _ = try ProtectedAddonBackup.seal(entries, passphrase: "short") }
expectFailure("oversized passphrase") { _ = try ProtectedAddonBackup.seal(entries, passphrase: String(repeating: "K", count: 1025)) }
expectFailure("oversized file") {
    _ = try ProtectedAddonBackup.open(Data(count: ProtectedAddonBackup.maximumFileBytes + 1), passphrase: passphrase)
}
expectFailure("oversized payload count") {
    _ = try ProtectedAddonBackup.seal(Array(repeating: entries[0], count: 501), passphrase: passphrase)
}
let queryFixture = InstalledAddon(manifestURL: URL(string: "https://safe.example/profile/manifest.json?path=/manifest.json")!, name: "Configured")
precondition(URLComponents(url: queryFixture.baseURL, resolvingAgainstBaseURL: false)?.path == "/profile")
precondition(URLComponents(url: queryFixture.baseURL, resolvingAgainstBaseURL: false)?.query == "path=/manifest.json")
print("Protected backup fixture checks passed.")
SWIFT
xcrun swiftc -swift-version 6 Nova/Models/AddonModels.swift "$scratch/deps.swift" "$scratch/main.swift" -o "$scratch/check"
"$scratch/check"
