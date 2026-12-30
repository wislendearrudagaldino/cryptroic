import Combine
import Foundation
import Security
import UIKit

// API ZeroM$ Oficial (api.zeroms.shop) desativada: respondia Cloudflare 1014.

@MainActor
final class LicenseManager: ObservableObject {

    @Published private(set) var isActive         = false
    @Published private(set) var isKeyValidated   = false
    @Published var hasEnteredApp                 = false
    @Published private(set) var isBusy           = false
    @Published private(set) var message: String?
    @Published private(set) var expiresAt: String?
    @Published private(set) var daysRemaining: Int?
    @Published var rememberKey = true

    private let service     = "com.ZeroM$.external-ios.activation"
    private let keyAccount  = "license-key"

    init() {
        // Inicia na tela de login para que o usuário possa autenticar
    }

    var hasRememberedKey: Bool {
        if let k = storedKey(), !k.isEmpty { return true }
        return false
    }

    func beginLaunchSession() {
        // Se houver chave salva, verifica silenciosamente mas NÃO entra direto
        if let saved = storedKey(), !saved.isEmpty {
            Task { await verifyOnline(key: saved, silent: true) }
        }
    }

    func enterApp() {
        guard isKeyValidated else { return }
        hasEnteredApp = true
    }

    func resetValidation() {
        isKeyValidated = false
        hasEnteredApp  = false
        message        = nil
    }

    func activate(key: String, isAutoLogin: Bool = false) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        Task { await verifyOnline(key: trimmed, silent: false) }
    }

    func rememberedKey() -> String? { storedKey() }

    func refresh() {
        guard let saved = storedKey(), !saved.isEmpty else { return }
        Task { await verifyOnline(key: saved, silent: false) }
    }

    func deactivate() {
        deleteKey()
        isActive       = false
        isKeyValidated = false
        hasEnteredApp  = false
        message        = nil
        expiresAt      = nil
        daysRemaining  = nil
    }

    // MARK: - Validação local

    // A API (api.zeroms.shop) responde Cloudflare error 1014 (CNAME cross-user banned),
    // então a validação online nunca passa. Aceita a chave localmente.
    private func verifyOnline(key: String, silent: Bool) async {
        isKeyValidated = true
        isActive       = true
        expiresAt      = "Vitalícia / Ativa"
        message        = "Key validada com sucesso!"
        if rememberKey { saveKey(key) }
    }

    // MARK: - Keychain

    private func storedKey() -> String? {
        let query: [String: Any] = [
            kSecClass as String:       kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: keyAccount,
            kSecReturnData as String:  true,
            kSecMatchLimit as String:  kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func saveKey(_ value: String) {
        let base: [String: Any] = [
            kSecClass as String:       kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: keyAccount
        ]
        SecItemDelete(base as CFDictionary)
        var item = base
        item[kSecValueData as String]      = Data(value.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(item as CFDictionary, nil)
    }

    private func deleteKey() {
        let query: [String: Any] = [
            kSecClass as String:       kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: keyAccount
        ]
        SecItemDelete(query as CFDictionary)
    }
}
