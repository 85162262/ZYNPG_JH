import Foundation
import Security

/// WorkBuddy 的账号凭据。账号与令牌都只存在本机（Keychain 优先），
/// 不经过任何中转服务——车载端只负责把语音指令转成请求。
struct WorkBuddyAccount: Codable, Equatable {
    var account = ""
    var token = ""
    var nickname = ""
    /// OpenAI 兼容的 AI 网关，例如 `https://api.example.com/v1`。留空则只做本机指令。
    var gateway = ""
    var model = ""

    var loggedIn: Bool { !account.isEmpty && !token.isEmpty }
    var hasGateway: Bool { gateway.hasPrefix("http") }

    var displayName: String {
        if !nickname.isEmpty { return nickname }
        guard account.count > 4 else { return account }
        return String(account.prefix(3)) + "****" + String(account.suffix(2))
    }

    var chatModel: String { model.isEmpty ? "gpt-4o-mini" : model }

    /// 兼容用户只填到域名、或多填了 `/chat/completions` 两种写法。
    func chatEndpoint() -> URL? {
        var base = gateway.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        guard !base.isEmpty else { return nil }
        if base.hasSuffix("/chat/completions") { return URL(string: base) }
        if !base.contains("/v1") { base += "/v1" }
        return URL(string: base + "/chat/completions")
    }
}

/// Keychain 存 JSON；模拟器或未签名环境写 Keychain 失败时退回 UserDefaults，
/// 保证侧载调试时登录态至少不会每次重启都丢。
enum WorkBuddyAccountStore {
    private static let service = "local.zynpg.jh.workbuddy"
    private static let key = "default"
    private static let fallbackKey = "workbuddyAccountJSON"

    static func load() -> WorkBuddyAccount? {
        if let data = keychainRead(), let account = try? JSONDecoder().decode(WorkBuddyAccount.self, from: data) {
            return account
        }
        if let data = UserDefaults.standard.data(forKey: fallbackKey),
           let account = try? JSONDecoder().decode(WorkBuddyAccount.self, from: data) {
            return account
        }
        return nil
    }

    @discardableResult
    static func save(_ account: WorkBuddyAccount) -> Bool {
        guard let data = try? JSONEncoder().encode(account) else { return false }
        if keychainWrite(data) {
            UserDefaults.standard.removeObject(forKey: fallbackKey)
        } else {
            UserDefaults.standard.set(data, forKey: fallbackKey)
        }
        return true
    }

    static func clear() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        SecItemDelete(query as CFDictionary)
        UserDefaults.standard.removeObject(forKey: fallbackKey)
    }

    private static func keychainRead() -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
    }

    private static func keychainWrite(_ data: Data) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        if SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess {
            return SecItemUpdate(query as CFDictionary, attributes as CFDictionary) == errSecSuccess
        }
        var insert = query
        insert.merge(attributes) { _, new in new }
        return SecItemAdd(insert as CFDictionary, nil) == errSecSuccess
    }
}
