import Darwin
import Foundation
import SecondHandProtocol
import SecondHandProviders
import Security
import Synchronization

// The OpenAI-compatible server's kind and its key. One rule, used by the missing-key
// check, onboarding, the pre-run check, the key editors, the screen line and the
// captions: what kind of server it is (this Mac, the local network, elsewhere), and a
// key bound to one server (scheme, host and port), sent only to that server and never
// over plain http unless the server is on this Mac. See docs/model-setups.md.

// MARK: - What kind of server

/// Where an OpenAI-compatible server is, read from its address (never from a name's
/// prefix: "127.example.com" and "10.example.com" are names elsewhere).
public enum ServerKind: String, Hashable, Sendable {
    /// Loopback: `localhost`, 127.0.0.0/8, `::1` (and `::ffff:127.x.x.x`). No key is needed.
    case thisMac
    /// A `.local` name, a private IPv4 range (10/8, 172.16/12, 192.168/16), link-local
    /// (169.254/16, `fe80::/10`) or unique local IPv6 (`fc00::/7`). A key is optional.
    case localNetwork
    /// Anything else. A key is needed.
    case elsewhere

    public static func of(_ url: URL) -> ServerKind { of(host: url.host(percentEncoded: false) ?? "") }

    public static func of(host raw: String) -> ServerKind {
        var h = raw.lowercased()
        if h.hasPrefix("["), h.hasSuffix("]") { h = String(h.dropFirst().dropLast()) }
        if h.hasSuffix("."), h.count > 1 { h.removeLast() } // "localhost." is the same name
        guard !h.isEmpty else { return .elsewhere }
        if h == "localhost" { return .thisMac }
        var v4 = in_addr()
        if inet_pton(AF_INET, h, &v4) == 1 { return of(ipv4: UInt32(bigEndian: v4.s_addr)) }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, h, &v6) == 1 { return of(ipv6: withUnsafeBytes(of: v6) { Array($0) }) }
        if h.hasSuffix(".local"), h.count > ".local".count { return .localNetwork }
        return .elsewhere
    }

    static func of(ipv4 a: UInt32) -> ServerKind {
        let b0 = a >> 24, b1 = (a >> 16) & 0xFF
        if b0 == 127 { return .thisMac }
        if b0 == 10 || (b0 == 172 && (16...31).contains(b1)) || (b0 == 192 && b1 == 168) || (b0 == 169 && b1 == 254) {
            return .localNetwork
        }
        return .elsewhere
    }

    static func of(ipv6 b: [UInt8]) -> ServerKind {
        guard b.count == 16 else { return .elsewhere }
        if b[0..<15].allSatisfy({ $0 == 0 }) && b[15] == 1 { return .thisMac }
        if b[0..<10].allSatisfy({ $0 == 0 }) && b[10] == 0xFF && b[11] == 0xFF { // ::ffff:a.b.c.d
            return of(ipv4: UInt32(b[12]) << 24 | UInt32(b[13]) << 16 | UInt32(b[14]) << 8 | UInt32(b[15]))
        }
        if b[0] & 0xFE == 0xFC { return .localNetwork }
        if b[0] == 0xFE && b[1] & 0xC0 == 0x80 { return .localNetwork }
        return .elsewhere
    }
}

// MARK: - The server a key belongs to

/// Scheme, host and port: the one server a saved key or a key command belongs to.
/// `https://gateway.example.com` and `https://gateway.example.com:443` are the same
/// server; `http://gateway.example.com` and `https://gateway.example.com:8443` are not.
public struct ServerBinding: Hashable, Sendable, CustomStringConvertible {
    /// `http` or `https`.
    public let scheme: String
    /// Lowercased; an IPv6 address in brackets.
    public let host: String
    public let port: Int

    public init?(_ url: URL) {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              var h = url.host(percentEncoded: false)?.lowercased(), !h.isEmpty else { return nil }
        if h.hasPrefix("["), h.hasSuffix("]") { h = String(h.dropFirst().dropLast()) }
        if h.contains(":") { h = "[\(h)]" }
        self.scheme = scheme
        host = h
        port = url.port ?? (scheme == "https" ? 443 : 80)
    }

    /// From `description` (a saved setting or a Keychain account), nil if it is not one.
    public init?(string: String) {
        guard let url = URL(string: string), let b = ServerBinding(url), b.description == string else { return nil }
        self = b
    }

    /// `https://gateway.example.com:443`: the port always written.
    public var description: String { "\(scheme)://\(host):\(port)" }

    public var isHTTPS: Bool { scheme == "https" }

    public var kind: ServerKind { ServerKind.of(host: host) }

    /// A key may go to this server: over https, or to this Mac (loopback never leaves it).
    public var mayCarryKey: Bool { isHTTPS || kind == .thisMac }

    /// `gateway.example.com`, or `gateway.example.com:8443` when the port is not the
    /// scheme's own: the name the key field shows ("Key for gateway.example.com").
    public var displayHost: String {
        port == (isHTTPS ? 443 : 80) ? host : "\(host):\(port)"
    }

    /// The Keychain account of the OpenAI-compatible key saved for this server.
    public var keychainAccount: String { "\(Self.accountPrefix)\(description)" }

    /// The reference sessions ask for this server's key with.
    public var keyReference: APIKeyReference { APIKeyReference(keychainAccount: keychainAccount) }

    /// Every bound OpenAI-compatible account starts with this.
    public static let accountPrefix = "\(ProviderKind.openAICompatible.keychainAccount)|"

    /// The server of a bound account, nil for any other account.
    public init?(keychainAccount account: String) {
        guard account.hasPrefix(Self.accountPrefix) else { return nil }
        self.init(string: String(account.dropFirst(Self.accountPrefix.count)))
    }

    /// A key command saved before keys were bound to the scheme (a host and an optional
    /// port): it was only ever run over https.
    public static func legacy(hostKey: String) -> ServerBinding? {
        ServerBinding(string: hostKey.contains("://") ? hostKey : "https://\(hostKey)")
            ?? URL(string: "https://\(hostKey)").flatMap(ServerBinding.init)
    }
}

/// What a server's key is for, from its kind and its scheme.
public enum ServerKeyUse: Hashable, Sendable {
    /// This Mac: no key is needed; a key saved for it is sent.
    case notNeeded
    /// The local network, over https: a key is optional.
    case optional
    /// Elsewhere, over https: a key is needed.
    case required
    /// Plain http to a server that is not on this Mac: no key is ever sent. `blocksRun`
    /// when the server is elsewhere (it would need a key, and none can go).
    case notOverHTTP(blocksRun: Bool)

    public init(_ b: ServerBinding) {
        switch (b.kind, b.isHTTPS) {
        case (.thisMac, _): self = .notNeeded
        case (.localNetwork, true): self = .optional
        case (.elsewhere, true): self = .required
        case (.localNetwork, false): self = .notOverHTTP(blocksRun: false)
        case (.elsewhere, false): self = .notOverHTTP(blocksRun: true)
        }
    }

    /// The key editors are offered (a key can be sent to this server).
    public var acceptsKey: Bool {
        if case .notOverHTTP = self { return false }
        return true
    }
}

extension ServerAddress {
    /// The server a key for this address belongs to (nil only for an address without a host).
    public var binding: ServerBinding? { ServerBinding(url) }
    public var kind: ServerKind { ServerKind.of(url) }
    public var keyUse: ServerKeyUse { binding.map(ServerKeyUse.init) ?? .notOverHTTP(blocksRun: true) }
}

/// The words the key rule shows, in one place.
public enum ServerKeyText {
    /// Where the address is shown, for an http server that is not on this Mac.
    public static let httpRefusal = "Second Hand does not send a key over http. Use https, or a server on this Mac."
    /// A server elsewhere over plain http: why no run starts (Settings, the command bar,
    /// the welcome guide, the CLI).
    public static let httpBlocked = "This setup cannot run until the address is https. Second Hand does not send a key over http."
    /// A server on the local network over plain http: what will really happen.
    public static let networkWithoutKey = "This server is on your network. It will be used without a key, because Second Hand does not send a key over http."
    /// A server on the local network with no key saved for it.
    public static let optionalNoKey = "No key saved for this server. Add one if it needs it."
    /// A server on this Mac with no key saved for it.
    public static let thisMacNoKey = "A server on this Mac needs no key."
    /// The key field's label.
    public static func keyFor(_ b: ServerBinding) -> String { "Key for \(b.displayHost)" }
    /// The API Keys tab's footer: true for both kinds of key, and for every server.
    public static func keysFooter(commandActive: Bool) -> String {
        "Saved keys are stored only in your macOS Keychain. Each is sent only to its provider; an OpenAI-compatible key only to the server it was saved for."
            + (commandActive ? " A key from a command is kept in memory only." : "")
    }
    /// The CLI's line on stderr before a run that sends the key.
    public static func cliSending(_ b: ServerBinding) -> String { "Sending the OpenAI-compatible key to \(b.displayHost)." }
}

// MARK: - Keys bound to the server

/// Every provider's key from `base`, except the OpenAI-compatible one, which is asked
/// for under the account of exactly `server` (`ServerBinding.keyReference`), and only
/// when a key may go there. A key saved for another server is never read.
public struct ServerBoundKeys: APIKeyResolver {
    public let server: ServerBinding?
    public let base: any APIKeyResolver

    public init(server: ServerBinding?, base: any APIKeyResolver) {
        self.server = server
        self.base = base
    }

    public func apiKey(for reference: APIKeyReference) throws -> String? {
        guard reference.keychainAccount == ProviderKind.openAICompatible.keychainAccount else { return try base.apiKey(for: reference) }
        guard let server, server.mayCarryKey else { return nil }
        return try base.apiKey(for: server.keyReference)
    }
}

extension ProviderKind {
    /// The provider a key account belongs to: its own account, or (OpenAI-compatible) an
    /// account bound to a server.
    public static func owning(account: String) -> ProviderKind? {
        if account.hasPrefix(ServerBinding.accountPrefix) { return .openAICompatible }
        return allCases.first { $0.keychainAccount == account }
    }
}

// MARK: - Where saved keys live

/// Saved secrets by account. The app uses the Keychain; tests use fakes.
///
/// Only `get` returns a secret. macOS asks the owner before it hands an item's data to
/// a build with another signature than the one that saved it, so what the UI shows
/// ("is a key saved?") reads names only (`accounts`), and `get` runs only when a run or
/// a check is about to send that key, never on the main thread.
public protocol SecretStore: Sendable {
    /// The secret. The only call that reads secret data.
    func get(account: String) throws -> String?
    func set(_ secret: String, account: String) throws
    func delete(account: String) throws
    /// The accounts with a secret whose name starts with `prefix`: attributes only, no
    /// secret data, so macOS never asks.
    func accounts(prefix: String) throws -> [String]
}

extension KeychainStore: SecretStore {
    public func accounts(prefix: String) throws -> [String] {
        // kSecReturnAttributes without kSecReturnData: names only, no secret, no prompt.
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else { throw KeychainError.unexpectedStatus(status) }
        let items = result as? [[String: Any]] ?? []
        return items.compactMap { $0[kSecAttrAccount as String] as? String }.filter { $0.hasPrefix(prefix) }.sorted()
    }
}

/// Secrets in memory, for tests and previews.
public final class MemorySecretStore: SecretStore {
    private let items: Mutex<[String: String]>
    public init(_ items: [String: String] = [:]) { self.items = Mutex(items) }
    public func get(account: String) throws -> String? { items.withLock { $0[account] } }
    public func set(_ secret: String, account: String) throws { items.withLock { $0[account] = secret } }
    public func delete(account: String) throws { _ = items.withLock { $0.removeValue(forKey: account) } }
    public func accounts(prefix: String) throws -> [String] { items.withLock { $0.keys.filter { $0.hasPrefix(prefix) }.sorted() } }
    public var all: [String: String] { items.withLock { $0 } }
}

/// Which keys are saved, by name only (`SecretStore.accounts`): what the API Keys tab,
/// the welcome guide and the missing-key check show. Building it never reads a secret.
public struct SavedKeyIndex: Hashable, Sendable {
    /// Providers other than the OpenAI-compatible one with a key saved.
    public var providers: Set<ProviderKind>
    /// Servers with an OpenAI-compatible key saved under their own account.
    public var servers: Set<ServerBinding>
    /// The one OpenAI-compatible key saved before keys were bound to a server, not moved
    /// yet (`CompatibleKeyMigration`).
    public var hasOldCompatibleKey: Bool

    public init(providers: Set<ProviderKind> = [], servers: Set<ServerBinding> = [], hasOldCompatibleKey: Bool = false) {
        self.providers = providers
        self.servers = servers
        self.hasOldCompatibleKey = hasOldCompatibleKey
    }

    public static let empty = SavedKeyIndex()

    /// One names-only query. A store that cannot be read gives an empty index.
    public static func load(_ store: any SecretStore) -> SavedKeyIndex {
        let accounts = (try? store.accounts(prefix: "apikey.")) ?? []
        var out = SavedKeyIndex()
        for a in accounts {
            if a == CompatibleKeyMigration.oldAccount {
                out.hasOldCompatibleKey = true
            } else if let b = ServerBinding(keychainAccount: a) {
                out.servers.insert(b)
            } else if let p = ProviderKind.owning(account: a), p != .openAICompatible {
                out.providers.insert(p)
            }
        }
        return out
    }

    /// The servers a key is saved for, the old key counted for the server in Settings
    /// (`oldKeyServer`): it moves there when it is first needed.
    public func servers(oldKeyServer: ServerBinding?) -> Set<ServerBinding> {
        guard hasOldCompatibleKey, let b = oldKeyServer else { return servers }
        return servers.union([b])
    }
}

/// The saved keys a run or a check reads. It asks the store only for a key the index
/// says is saved, so a setup with no saved key for its server (on this Mac, say) or one
/// that takes its key from a command never touches it. The old OpenAI-compatible key
/// moves to its server here, once, the first time that server's key is needed. Reads
/// happen where the sessions start, off the main thread.
public final class SavedKeyReader: APIKeyResolver, Sendable {
    public let store: any SecretStore
    public let index: SavedKeyIndex
    /// The address in Settings now: the old key belongs to its server.
    public let settingsAddress: String
    private let moved = Mutex(false)

    public init(store: any SecretStore, index: SavedKeyIndex, settingsAddress: String) {
        self.store = store
        self.index = index
        self.settingsAddress = settingsAddress
    }

    /// The server the old key moves to.
    public var oldKeyServer: ServerBinding? {
        guard case .success(let a) = ServerAddress.parse(settingsAddress, source: .settings) else { return nil }
        return a.binding
    }

    public func apiKey(for reference: APIKeyReference) throws -> String? {
        let account = reference.keychainAccount
        if let server = ServerBinding(keychainAccount: account) {
            if !index.servers.contains(server) {
                guard index.hasOldCompatibleKey, server == oldKeyServer else { return nil }
                moveOldKeyOnce()
            }
            return try store.get(account: account)
        }
        guard let p = ProviderKind.owning(account: account), p != .openAICompatible, index.providers.contains(p) else { return nil }
        return try store.get(account: account)
    }

    private func moveOldKeyOnce() {
        let first = moved.withLock { done -> Bool in
            defer { done = true }
            return !done
        }
        if first { _ = CompatibleKeyMigration.run(store: store, settingsAddress: settingsAddress) }
    }
}

// MARK: - Moving the old key

/// Before keys were bound to a server, one OpenAI-compatible key was saved under
/// `apikey.openai-compatible` and sent to whatever server a setup named. It belongs to
/// the server in the global address setting at the moment of the move: it moves there
/// once, and nothing is kept under the old account. The move reads the old secret, so it
/// never runs at launch: only when that server's key is first needed for a run or a
/// check (`SavedKeyReader`), off the main thread. While the address is not valid the old
/// key stays where it is, unused (nothing reads the old account), until it is.
public enum CompatibleKeyMigration {
    public enum Outcome: Hashable, Sendable {
        case nothingToMove
        case moved(to: ServerBinding)
        /// The address in Settings is not valid: the key waits under the old account.
        case waitingForAddress
        /// The Keychain refused a read or a write; nothing changed.
        case failed
    }

    public static var oldAccount: String { ProviderKind.openAICompatible.keychainAccount }

    public static func run(store: any SecretStore, settingsAddress: String) -> Outcome {
        let old: String?
        do { old = try store.get(account: oldAccount) } catch { return .failed }
        guard let key = old, !key.isEmpty else {
            if old != nil { try? store.delete(account: oldAccount) }
            return .nothingToMove
        }
        guard case .success(let server) = ServerAddress.parse(settingsAddress, source: .settings), let binding = server.binding else {
            return .waitingForAddress
        }
        do {
            if ((try store.get(account: binding.keychainAccount)) ?? "").isEmpty {
                try store.set(key, account: binding.keychainAccount)
            }
            try store.delete(account: oldAccount)
        } catch {
            return .failed
        }
        return .moved(to: binding)
    }
}
