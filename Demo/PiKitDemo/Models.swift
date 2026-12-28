import Foundation
import PiKit
import Security

/// Keeps API keys in the Keychain, in the format PiKit reads.
final class APIKeys: AgentCredentials {
  private struct APIKey: Codable {
    var type = "api_key"
    var key: String
  }

  func key(for provider: String) -> String {
    let saved = credential(for: provider).flatMap { try? JSONDecoder().decode(APIKey.self, from: Data($0.utf8)) }
    return saved?.key ?? ""
  }

  func save(key: String, for provider: String) {
    let credential = key.isEmpty ? nil : JSONValue(APIKey(key: key)).quotedString
    saveCredential(credential, for: provider)
  }

  // MARK: AgentCredentials

  func credential(for provider: String) -> String? {
    var query = item(provider)
    query[kSecReturnData as String] = true
    var data: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &data) == errSecSuccess else { return nil }
    return (data as? Data).map { String(decoding: $0, as: UTF8.self) }
  }

  func saveCredential(_ credential: String?, for provider: String) {
    SecItemDelete(item(provider) as CFDictionary)
    guard let credential else { return }
    var item = item(provider)
    item[kSecValueData as String] = Data(credential.utf8)
    // Readable while the device is unlocked, and never moved to another one.
    item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
    SecItemAdd(item as CFDictionary, nil)
  }

  private func item(_ provider: String) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: "PiKitDemo",
      kSecAttrAccount as String: provider,
    ]
  }
}

extension AgentModel {
  /// Of OpenAI's models, the picker has the GPT-6 family without its healthcare versions.
  var isOffered: Bool {
    guard provider == "openai" || id.contains("openai/") else { return true }
    return id.contains("gpt-6") && !id.contains("healthcare")
  }
}

/// The model each prompt goes to.
struct ModelChoice: Codable, Hashable {
  var provider: String
  var id: String
  var name: String
  var reasoning: String

  /// The choice from last time.
  static var saved: ModelChoice? {
    get {
      UserDefaults.standard.data(forKey: "model").flatMap { try? JSONDecoder().decode(ModelChoice.self, from: $0) }
    }
    set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: "model") }
  }
}

extension ModelChoice {
  init(_ model: AgentModel) {
    let reasoning = model.reasoning.contains("low") ? "low" : model.reasoning.first ?? "none"
    self.init(provider: model.provider, id: model.id, name: model.name, reasoning: reasoning)
  }
}
