import Foundation
import SecondHandProtocol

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
