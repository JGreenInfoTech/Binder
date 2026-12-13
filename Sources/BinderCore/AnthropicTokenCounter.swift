import Foundation
import Security

/// Stores and retrieves the optional Anthropic API key in the macOS Keychain.
public enum KeychainHelper {
    private static let service = "com.jgreeninfotech.binder"
    private static let anthropicAccount = "anthropic-api-key"

    public static func saveAnthropicAPIKey(_ key: String) throws {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            deleteAnthropicAPIKey()
            return
        }
        let data = Data(trimmed.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: anthropicAccount
        ]
        SecItemDelete(query as CFDictionary)
        var addQuery = query
        addQuery[kSecValueData as String] = data
        let status = SecItemAdd(addQuery as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw BinderError.ioFailed("Keychain save failed (OSStatus \(status))")
        }
    }

    public static func loadAnthropicAPIKey() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: anthropicAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let key = String(data: data, encoding: .utf8),
              !key.isEmpty else {
            return nil
        }
        return key
    }

    public static func deleteAnthropicAPIKey() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: anthropicAccount
        ]
        SecItemDelete(query as CFDictionary)
    }
}

/// Optional precise token counter backed by Anthropic's `/v1/messages/count_tokens` endpoint
/// and cached in `.binder/index.sqlite` by `(contentHash, model)`.
public struct AnthropicTokenCounter: Sendable {
    public static let defaultModel = "claude-sonnet-4-5"
    private static let endpoint = URL(string: "https://api.anthropic.com/v1/messages/count_tokens")!

    public let apiKey: String
    public let model: String
    public let cache: SQLiteSearchIndex?

    public init(apiKey: String, model: String = AnthropicTokenCounter.defaultModel, cache: SQLiteSearchIndex? = nil) {
        self.apiKey = apiKey
        self.model = model
        self.cache = cache
    }

    public func countText(_ text: String) async throws -> Int {
        guard !text.isEmpty else { return 0 }
        let hash = BinderUtilities.contentHash(for: Data(text.utf8))
        if let cached = cache?.cachedTokenCount(contentHash: hash, model: model) {
            return cached
        }
        let body: [String: Any] = [
            "model": model,
            "messages": [
                ["role": "user", "content": text]
            ]
        ]
        let tokens = try await postCountRequest(body: body)
        try? cache?.storeTokenCount(contentHash: hash, model: model, tokens: tokens)
        return tokens
    }

    public func countMedia(data: Data, mimeType: String, isPDF: Bool) async throws -> Int {
        let hash = BinderUtilities.contentHash(for: data)
        if let cached = cache?.cachedTokenCount(contentHash: hash, model: model) {
            return cached
        }
        let blockType = isPDF ? "document" : "image"
        let body: [String: Any] = [
            "model": model,
            "messages": [
                [
                    "role": "user",
                    "content": [
                        [
                            "type": blockType,
                            "source": [
                                "type": "base64",
                                "media_type": mimeType,
                                "data": data.base64EncodedString()
                            ]
                        ]
                    ]
                ]
            ]
        ]
        let tokens = try await postCountRequest(body: body)
        try? cache?.storeTokenCount(contentHash: hash, model: model, tokens: tokens)
        return tokens
    }

    private func postCountRequest(body: [String: Any]) async throws -> Int {
        var req = URLRequest(url: Self.endpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = 15
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            let msg = String(data: data, encoding: .utf8) ?? ""
            throw BinderError.ioFailed("Anthropic count_tokens failed (HTTP \(code)): \(msg.prefix(200))")
        }

        struct Resp: Decodable { let input_tokens: Int }
        let decoded = try JSONDecoder().decode(Resp.self, from: data)
        return decoded.input_tokens
    }
}
