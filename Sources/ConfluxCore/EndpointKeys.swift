import CryptoKit
import Foundation
import Security

// Paid endpoints are served from a Mac: an iPad runs no gateway.
#if os(macOS)
/// A paid endpoint's bearer key. It prints as `<key>`, never as itself, so
/// it can't reach a log, `/health` or the window by being described.
public struct EndpointKey: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible,
                           CustomReflectable {
    let value: String

    public init(_ value: String) {
        self.value = value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var description: String { "<key>" }
    public var debugDescription: String { "<key>" }
    public var customMirror: Mirror { Mirror(self, children: []) }

    /// SHA-256 of the key, so a self-check's result is remembered against
    /// the key it ran with, without keeping the key.
    var digest: String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// The text with the key taken out, for an upstream answer that echoes it.
    func redact(_ text: String) -> String {
        value.isEmpty ? text : text.replacingOccurrences(of: value, with: "<key>")
    }

    /// An answer's body with the key taken out wherever it's echoed: as
    /// sent, with `/` escaped as `\/`, as many JSON encoders write it, or in
    /// a JSON string written any other way, `\uXXXX` escapes included. A
    /// body that holds none is returned as it came.
    func redact(_ body: Data) -> Data {
        guard !value.isEmpty else { return body }
        var body = body
        // Read as JSON, every escape is undone: a string holding the key
        // has it taken out, and the body is written again.
        if let object = try? JSONSerialization.jsonObject(with: body, options: .fragmentsAllowed) {
            let (redacted, changed) = redactStrings(object)
            if changed, let data = try? JSONSerialization.data(withJSONObject: redacted,
                                                                options: [.fragmentsAllowed, .withoutEscapingSlashes]) {
                body = data
            }
        }
        for form in [value, value.replacingOccurrences(of: "/", with: "\\/")]
        where body.range(of: Data(form.utf8)) != nil {
            body = Data(String(decoding: body, as: UTF8.self).replacingOccurrences(of: form, with: "<key>").utf8)
        }
        return body
    }

    private func redactStrings(_ object: Any) -> (Any, Bool) {
        switch object {
        case let text as String:
            return text.contains(value) ? (redact(text), true) : (text, false)
        case let array as [Any]:
            let items = array.map(redactStrings)
            return (items.map(\.0), items.contains { $0.1 })
        case let dictionary as [String: Any]:
            var changed = false
            var redacted: [String: Any] = [:]
            for (name, item) in dictionary {
                let (value, itemChanged) = redactStrings(item)
                let key = name.contains(self.value) ? redact(name) : name
                changed = changed || itemChanged || key != name
                redacted[key] = value
            }
            return (redacted, changed)
        default:
            return (object, false)
        }
    }
}

/// Where paid endpoints' keys are kept: in the keychain, as a generic
/// password this device only, readable after the first unlock so the
/// gateway can read one while the Mac is locked; or, for `conflux serve`,
/// which has no keychain, in a file only the user can read.
public enum EndpointKeys {
    static let service = "conflux.endpoint-key"

    public enum Problem: Error, Equatable, CustomStringConvertible {
        case missing(String)
        case readableByOthers(String)
        case unreadable(String)
        case noKeychain
        case keychain(OSStatus)

        public var description: String {
            switch self {
            case .missing(let name): "no key for \(name): add one"
            case .readableByOthers(let path):
                "the key file \(path) can be read by other users; make it yours alone (chmod 600)"
            case .unreadable(let path): "can't read the key file \(path)"
            case .noKeychain: "this build has no keychain; give the endpoint a key_file"
            case .keychain(let status):
                "the keychain refused the key: \(SecCopyErrorMessageString(status, nil) as String? ?? "\(status)")"
            }
        }
    }

    /// The endpoint's key, or nil for one that takes none.
    public static func key(for endpoint: Endpoint) throws(Problem) -> EndpointKey? {
        guard endpoint.usesKey else { return nil }
        if let file = endpoint.keyFile { return try read(file: file) }
        guard let key = try keychainKey(for: endpoint.id) else { throw .missing(endpoint.name) }
        return key
    }

    /// From a file only its owner can read or write.
    public static func read(file path: String) throws(Problem) -> EndpointKey {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let mode = (attributes[.posixPermissions] as? NSNumber)?.intValue else { throw .unreadable(path) }
        guard mode & 0o077 == 0 else { throw .readableByOthers(path) }
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { throw .unreadable(path) }
        let key = EndpointKey(text)
        guard !key.value.isEmpty else { throw .unreadable(path) }
        return key
    }

    private static func query(_ id: UUID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: id.uuidString,
         kSecAttrSynchronizable as String: false,
         kSecUseDataProtectionKeychain as String: true]
    }

    static func keychainKey(for id: UUID) throws(Problem) -> EndpointKey? {
        var result: CFTypeRef?
        var search = query(id)
        search[kSecReturnData as String] = true
        switch SecItemCopyMatching(search as CFDictionary, &result) {
        case errSecSuccess:
            return (result as? Data).map { EndpointKey(String(decoding: $0, as: UTF8.self)) }
        case errSecItemNotFound: return nil
        case errSecMissingEntitlement: throw .noKeychain
        case let status: throw .keychain(status)
        }
    }

    /// Whether the keychain holds a key for the endpoint, for the window,
    /// which never shows the key itself.
    public static func hasKey(for id: UUID) -> Bool {
        var search = query(id)
        search[kSecReturnAttributes as String] = true
        return SecItemCopyMatching(search as CFDictionary, nil) == errSecSuccess
    }

    /// Keeps a key in the keychain, replacing the endpoint's last.
    public static func save(_ key: String, for id: UUID) throws(Problem) {
        let key = EndpointKey(key)
        guard !key.value.isEmpty else { throw .missing("the endpoint") }
        SecItemDelete(query(id) as CFDictionary)
        var item = query(id)
        item[kSecValueData as String] = Data(key.value.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        item[kSecAttrLabel as String] = "conflux endpoint key"
        switch SecItemAdd(item as CFDictionary, nil) {
        case errSecSuccess: return
        case errSecMissingEntitlement: throw .noKeychain
        case let status: throw .keychain(status)
        }
    }

    public static func delete(for id: UUID) {
        SecItemDelete(query(id) as CFDictionary)
    }
}

/// Each paid model's self-check result, remembered against a hash of what
/// it checked: the URL, the fields, the model's settings and the key. A
/// check costs money, so it runs when one of those changes, not at every
/// launch (docs/design.md, *Checking a paid model*).
public final class EndpointChecks: @unchecked Sendable {
    public struct Result: Sendable, Equatable, Codable {
        public var passed: Bool
        public var reason: String?
        public var at: Date
        /// Its owner chose to serve the model though the check failed, for
        /// what `reason` says. Nil in results from before it could.
        public var servedAnyway: Bool?

        public init(passed: Bool, reason: String? = nil, at: Date, servedAnyway: Bool? = nil) {
            self.passed = passed
            self.reason = reason
            self.at = at
            self.servedAnyway = servedAnyway
        }

        /// Whether the model is served: it passed, or its owner chose to
        /// serve it though it didn't.
        public var serves: Bool { passed || servedAnyway == true }
    }

    public let url: URL
    private let lock = NSLock()
    private var results: [String: Result]

    public init(url: URL = EndpointChecks.defaultURL) {
        self.url = url
        results = (try? JSONDecoder().decode([String: Result].self, from: Data(contentsOf: url))) ?? [:]
    }

    public static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "conflux/endpoint-checks.json")
    }

    public func result(for hash: String) -> Result? { lock.withLock { results[hash] } }

    public func remember(_ result: Result, for hash: String) {
        write { results in
            results[hash] = result
            // The latest hundred are plenty: older settings rarely come back.
            if results.count > 100 {
                for old in results.sorted(by: { $0.value.at < $1.value.at }).prefix(results.count - 100) {
                    results[old.key] = nil
                }
            }
        }
    }

    /// Forgets a result, so the next start checks again.
    public func forget(_ hash: String) {
        write { $0[hash] = nil }
    }

    private func write(_ change: (inout [String: Result]) -> Void) {
        let data = lock.withLock { () -> Data? in
            change(&results)
            return try? JSONEncoder().encode(results)
        }
        guard let data else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    /// What a check's result depends on, hashed: not the endpoint's name,
    /// limits or slots, nor when a model answers, which don't change what's
    /// sent. A model's settings are hashed as they were before `answers`,
    /// so remembered results still hold, and changing it costs no check.
    static func hash(_ endpoint: Endpoint, _ model: EndpointModel, key: EndpointKey?) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        encoder.userInfo[EndpointModel.forSelfCheck] = true
        let parts = [endpoint.url, (try? encoder.encode(endpoint.fields)).map { String(decoding: $0, as: UTF8.self) } ?? "",
                     (try? encoder.encode(model)).map { String(decoding: $0, as: UTF8.self) } ?? "",
                     key?.digest ?? "no key"]
        return SHA256.hash(data: Data(parts.joined(separator: "\n").utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
#endif
