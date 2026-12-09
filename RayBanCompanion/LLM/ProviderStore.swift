import Foundation
import Observation
import Security

/// Where API keys are kept. The app uses the Keychain; tests use an in-memory store.
protocol APIKeyStore {
  func key(for providerID: UUID) -> String?
  func setKey(_ key: String?, for providerID: UUID)
}

struct KeychainAPIKeyStore: APIKeyStore {
  private let service = "GlassesCompanion.LLMKeys"

  func key(for providerID: UUID) -> String? {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: providerID.uuidString,
      kSecReturnData as String: true,
      kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var result: AnyObject?
    guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
      let data = result as? Data
    else { return nil }
    return String(data: data, encoding: .utf8)
  }

  func setKey(_ key: String?, for providerID: UUID) {
    let base: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: providerID.uuidString,
    ]
    SecItemDelete(base as CFDictionary)
    guard let key, !key.isEmpty else { return }
    var add = base
    add[kSecValueData as String] = Data(key.utf8)
    add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    SecItemAdd(add as CFDictionary, nil)
  }
}

final class InMemoryAPIKeyStore: APIKeyStore {
  private var keys: [UUID: String] = [:]
  func key(for providerID: UUID) -> String? { keys[providerID] }
  func setKey(_ key: String?, for providerID: UUID) { keys[providerID] = key }
}

/// The user's list of assistants and voice-routing options, saved in UserDefaults.
@Observable
final class ProviderStore {
  private static let providersKey = "llm.providers.v1"
  private static let defaultProviderKey = "llm.defaultProvider.v1"
  private static let requireTriggerKey = "llm.requireTrigger.v1"

  var providers: [LLMProvider] { didSet { save() } }
  /// Used when an utterance matches no trigger and `requireTrigger` is off.
  var defaultProviderID: UUID? { didSet { save() } }
  /// When on, speech without a trigger phrase is ignored (safer for always-on listening).
  var requireTrigger: Bool { didSet { save() } }

  private let defaults: UserDefaults
  let keyStore: any APIKeyStore

  init(defaults: UserDefaults = .standard, keyStore: any APIKeyStore = KeychainAPIKeyStore()) {
    self.defaults = defaults
    self.keyStore = keyStore
    if let data = defaults.data(forKey: Self.providersKey),
      let saved = try? JSONDecoder().decode([LLMProvider].self, from: data)
    {
      providers = saved
    } else {
      providers = LLMProvider.defaults
    }
    defaultProviderID = defaults.string(forKey: Self.defaultProviderKey).flatMap(UUID.init(uuidString:))
    requireTrigger = defaults.object(forKey: Self.requireTriggerKey) as? Bool ?? true
  }

  var defaultProvider: LLMProvider? {
    providers.first { $0.id == defaultProviderID && $0.isEnabled } ?? providers.first { $0.isEnabled }
  }

  var router: VoiceRouter {
    VoiceRouter(
      providers: providers.filter(\.isEnabled),
      fallback: requireTrigger ? nil : defaultProvider)
  }

  func apiKey(for provider: LLMProvider) -> String { keyStore.key(for: provider.id) ?? "" }
  func setAPIKey(_ key: String, for provider: LLMProvider) {
    keyStore.setKey(key.trimmingCharacters(in: .whitespacesAndNewlines), for: provider.id)
  }

  func upsert(_ provider: LLMProvider) {
    if let index = providers.firstIndex(where: { $0.id == provider.id }) {
      providers[index] = provider
    } else {
      providers.append(provider)
    }
  }

  func delete(_ provider: LLMProvider) {
    providers.removeAll { $0.id == provider.id }
    keyStore.setKey(nil, for: provider.id)
  }

  private func save() {
    if let data = try? JSONEncoder().encode(providers) {
      defaults.set(data, forKey: Self.providersKey)
    }
    defaults.set(defaultProviderID?.uuidString, forKey: Self.defaultProviderKey)
    defaults.set(requireTrigger, forKey: Self.requireTriggerKey)
  }
}
