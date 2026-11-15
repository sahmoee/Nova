import Foundation
import Security

// Stand-ins keep this test out of the live Keychain.
enum NovaIdentifiers { static let keychainService = "test-only" }

@main
struct KeychainCacheChecks {
    static func main() {
        var time = Date(timeIntervalSince1970: 1000)
        let cache = KeychainReadCache(ttl: 60, now: { time })
        for code in [errSecUserCanceled, errSecAuthFailed, errSecInteractionNotAllowed] {
            let account = "account-\(code)"
            cache.store(.failure(.unexpectedStatus(code)), for: account)
            guard case .failure(.unexpectedStatus(let cached))? = cache.value(for: account), cached == code else {
                fatalError("Interaction failure was not throttled")
            }
            precondition(cache.value(for: "another-account") == nil)
        }
        cache.store(.failure(.unexpectedStatus(errSecNotAvailable)), for: "transient")
        precondition(cache.value(for: "transient") == nil)
        cache.store(.success("fixture"), for: "saved")
        cache.invalidate("saved")
        precondition(cache.value(for: "saved") == nil)
        time.addTimeInterval(60)
        precondition(cache.value(for: "account-\(errSecUserCanceled)") == nil)
        cache.store(.failure(.itemNotFound), for: "missing")
        cache.invalidateAll()
        precondition(cache.value(for: "missing") == nil)
        let shared = KeychainReadCache.shared
        shared.store(.failure(.unexpectedStatus(errSecUserCanceled)), for: "test-only|first")
        shared.store(.failure(.unexpectedStatus(errSecAuthFailed)), for: "test-only|second")
        KeychainStore.shared.retryRead(for: "first")
        precondition(shared.value(for: "test-only|first") == nil)
        guard case .failure(.unexpectedStatus(let retained))? = shared.value(for: "test-only|second"), retained == errSecAuthFailed else {
            fatalError("Explicit retry invalidated another account")
        }
        shared.invalidateAll()
        print("Passed Keychain cache isolation, retry, and invalidation checks")
    }
}
