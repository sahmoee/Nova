#!/usr/bin/env python3
"""Run Nova's actual Discover request methods against controlled providers."""
from pathlib import Path
import subprocess
import tempfile

source = (
    Path(__file__).resolve().parents[1] / "Nova/Views/Catalog/DiscoverView.swift"
).read_text()
marker = "    private func beginSearchRequest()"
request_methods = source[source.index(marker):source.rfind("}")]
suggestion_methods = source[
    source.index("    private func debounceSuggest("):
    source.index("    private var hint:")
]
fixture = r'''
import Foundation

@MainActor
final class Gate {
    var pending: [String: [CheckedContinuation<[String], Error>]] = [:]
    func search(_ query: String) async throws -> [String] {
        try await withCheckedThrowingContinuation { pending[query, default: []].append($0) }
    }
    func wait(for query: String) async {
        await checkEventually("request started: \(query)") { !(pending[query]?.isEmpty ?? true) }
    }
    func finish(_ query: String, _ result: Result<[String], Error>) {
        precondition(!(pending[query]?.isEmpty ?? true), "Missing request: \(query)")
        let ready = pending[query]!.removeFirst()
        ready.resume(with: result)
    }
    var outstanding: Int { pending.values.reduce(0) { $0 + $1.count } }
}

@MainActor
final class Catalog {
    let gate = Gate()
    // Deliberately ignores cancellation until explicitly released.
    func search(_ query: String) async -> [String] { (try? await gate.search(query)) ?? [] }
}
struct TMDB { var hasKey = true }
enum SearchCorrector {
    static func corrections(for query: String) -> [String] { query == "typo" ? ["corrected"] : [] }
}
enum AISearchService { static var isConfigured: Bool { true } }
struct FixtureError: LocalizedError { var errorDescription: String? { "Old AI failed" } }

@MainActor
func checkEventually(_ name: String, condition: () -> Bool) async {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: .seconds(2))
    while !condition() && clock.now < deadline { await Task.yield() }
    precondition(condition(), name)
}
@MainActor
func allowTaskToResume() async { try? await Task.sleep(for: .milliseconds(10)) }

@MainActor
final class Fixture {
    enum State { case idle, searching, results, empty, noKey }
    @MainActor struct Environment { let catalog = Catalog(); let aiSearch = Gate(); let tmdb = TMDB() }
    let env = Environment()
    var query = ""
    var results: [String] = []
    var suggestions: [String] = []
    var correctedQuery: String?
    var searchTask: Task<Void, Never>?
    var suggestTask: Task<Void, Never>?
    var searchRequestID = UUID()
    var searchFocused = false
    var aiSearching = false
    var aiError: String?
    var state = State.idle
    func rememberSearch(_ title: String) {}

    func check() async {
        let catalog = env.catalog.gate
        let ai = env.aiSearch
        query = "old"; triggerSearch()
        await catalog.wait(for: "old")
        query = "new"; triggerSearch()
        await catalog.wait(for: "new")
        catalog.finish("new", .success(["New result"]))
        await checkEventually("new manual result") { results == ["New result"] }
        catalog.finish("old", .success(["Stale result"]))
        await allowTaskToResume()
        precondition(results == ["New result"], "Old manual result replaced new result")

        query = "typo"; triggerSearch()
        await catalog.wait(for: "typo")
        catalog.finish("typo", .success([]))
        await catalog.wait(for: "corrected")
        query = "fresh"; triggerSearch()
        await catalog.wait(for: "fresh")
        catalog.finish("fresh", .success(["Fresh result"]))
        await checkEventually("fresh search") { results == ["Fresh result"] }
        catalog.finish("corrected", .success(["Stale correction"]))
        await allowTaskToResume()
        precondition(results == ["Fresh result"] && correctedQuery == nil, "Stale correction mutated state")

        query = "typed"; debounceSearch()
        await catalog.wait(for: "typed") // Predictive request precedes full search.
        query = "submitted"; triggerSearch()
        await catalog.wait(for: "submitted")
        catalog.finish("submitted", .success(["Submitted result"]))
        await checkEventually("explicit search supersedes debounce") { results == ["Submitted result"] }
        catalog.finish("typed", .success(["Stale suggestion"]))
        await allowTaskToResume()
        precondition(suggestions.isEmpty, "Stale prediction was displayed")

        query = "AI old"; triggerAISearch()
        await ai.wait(for: "AI old")
        query = "AI latest"; triggerAISearch()
        await ai.wait(for: "AI latest")
        ai.finish("AI old", .failure(FixtureError()))
        await allowTaskToResume()
        precondition(aiSearching && aiError == nil, "Stale AI failure stopped the latest request")
        ai.finish("AI latest", .success(["Latest AI result"]))
        await checkEventually("latest AI search") { results == ["Latest AI result"] && !aiSearching }

        query = "clear me"; triggerSearch()
        await catalog.wait(for: "clear me")
        query = ""; _ = beginSearchRequest(); results = []; state = .idle
        catalog.finish("clear me", .success(["Cleared result"]))
        await allowTaskToResume()
        precondition(results.isEmpty && state == .idle, "Cleared search repopulated")
        precondition(catalog.outstanding == 0 && ai.outstanding == 0)
        print("PASS: manual, correction, predictive, AI and clear request ordering")
    }
'''
with tempfile.TemporaryDirectory(prefix="nova-discover-fixture-") as root:
    scratch = Path(root)
    swift = scratch / "DiscoverFixture.swift"
    swift.write_text(
        fixture + suggestion_methods + request_methods
        + "\n}\n@main struct Run { @MainActor static func main() async { await Fixture().check() } }\n",
        encoding="utf-8",
    )
    binary = scratch / "check"
    subprocess.run(["swiftc", "-parse-as-library", str(swift), "-o", str(binary)], check=True)
    subprocess.run([str(binary)], check=True)
