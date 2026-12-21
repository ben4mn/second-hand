import Foundation
import SecondHandProtocol
import Synchronization

/// Looks up API keys. The default reads the Keychain; tests inject a fixed map.
public protocol APIKeyResolver: Sendable {
    /// The key for `reference`, or nil if none is stored.
    func apiKey(for reference: APIKeyReference) throws -> String?
}

/// Reads keys from `KeychainStore` by account name.
public struct KeychainKeyResolver: APIKeyResolver {
    public let store: KeychainStore
    public init(store: KeychainStore = KeychainStore()) { self.store = store }
    public func apiKey(for reference: APIKeyReference) throws -> String? {
        try store.get(account: reference.keychainAccount)
    }
}

/// A fixed account → key map. For tests and for keys handed over at runtime.
public struct StaticKeyResolver: APIKeyResolver {
    private let keys: [String: String]
    public init(_ keys: [String: String]) { self.keys = keys }
    public func apiKey(for reference: APIKeyReference) throws -> String? { keys[reference.keychainAccount] }
}

/// Keeps each account's key after its first successful read, for this resolver's life
/// (one task), so later reads cost no Keychain access. It does not merge reads that are
/// in flight at the same time: two first reads of one account both go to the Keychain.
/// The runtime's key check reads every provider's key once, one after another, before
/// the role sessions start together, so those starts find the key here. A missing key
/// is looked up again. The key stays in memory no longer than the sessions that use it.
public final class OnceKeyResolver: APIKeyResolver {
    private let base: any APIKeyResolver
    private let found = Mutex<[String: String]>([:])

    public init(_ base: any APIKeyResolver) { self.base = base }

    public func apiKey(for reference: APIKeyReference) throws -> String? {
        if let k = found.withLock({ $0[reference.keychainAccount] }) { return k }
        let k = try base.apiKey(for: reference)
        if let k, !k.isEmpty { found.withLock { $0[reference.keychainAccount] = k } }
        return k
    }
}
