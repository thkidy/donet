import Foundation
import Security
import CryptoKit

public enum CloudKeyPresence: Equatable, Sendable { case saved, missing, inaccessible }

protocol KeyVault: Sendable {
    func presence(_ settings: AISettings) -> CloudKeyPresence
    func contains(_ settings: AISettings) -> Bool
    func read(_ settings: AISettings) throws -> String
    func save(_ key: String, for settings: AISettings) throws
}

extension KeyVault {
    func presence(_ settings: AISettings) -> CloudKeyPresence { contains(settings) ? .saved : .missing }
}

/// Non-production profiles have no read/write access to the user's real keys.
struct DisabledKeyVault: KeyVault {
    func contains(_ settings: AISettings) -> Bool { false }
    func read(_ settings: AISettings) throws -> String { throw AIError.key }
    func save(_ key: String, for settings: AISettings) throws { throw AIError.key }
}

struct MacKeychain: KeyVault {
    func account(_ settings: AISettings) throws -> String {
        guard let target = settings.cloudURL else { throw AIError.settings }
        let scope = settings.provider.rawValue + "|" + target.absoluteString
        return SHA256.hash(data: Data(scope.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func query(_ settings: AISettings) throws -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrAccount as String: try account(settings),
         kSecAttrService as String: "app.aura.inference.api-key",
         kSecAttrSynchronizable as String: false]
    }

    func contains(_ settings: AISettings) -> Bool {
        presence(settings) == .saved
    }

    func presence(_ settings: AISettings) -> CloudKeyPresence {
        guard let query = try? query(settings) else { return .inaccessible }
        switch SecItemCopyMatching(query as CFDictionary, nil) {
        case errSecSuccess: return .saved
        case errSecItemNotFound: return .missing
        default: return .inaccessible
        }
    }

    func read(_ settings: AISettings) throws -> String {
        var request = try query(settings)
        request[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data, let key = String(data: data, encoding: .utf8),
              Self.valid(key) else { throw AIError.key }
        return key
    }

    static func valid(_ key: String) -> Bool {
        (1...4096).contains(key.utf8.count) && key.utf8.allSatisfy { (33...126).contains($0) }
    }

    func save(_ key: String, for settings: AISettings) throws {
        let base = try query(settings)
        if key.isEmpty {
            let status = SecItemDelete(base as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw AIError.key }
            return
        }
        guard Self.valid(key) else { throw AIError.key }
        let values = [kSecValueData as String: Data(key.utf8)]
        let status = SecItemUpdate(base as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            let item = base.merging(values) { _, new in new }
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw AIError.key }
        } else if status != errSecSuccess { throw AIError.key }
    }
}

enum Privacy {
    // A second, deliberately conservative boundary. User confirmation is still mandatory.
    static func sensitive(_ prompt: String) -> Bool {
        let pattern = #"(?i)(?:\b(?:password|пароль|секретный ключ|api[_ -]?key|authorization|token|токен)\s*[:=]|bearer\s+\S{6,}|sk-[a-z0-9_\-]{12,}|gh[pousr]_\w{16,}|github_pat_\w{16,}|-----BEGIN [^\n]*PRIVATE KEY-----|\bAKIA[A-Z0-9]{16})"#
        return prompt.range(of: pattern, options: .regularExpression) != nil
    }
}
