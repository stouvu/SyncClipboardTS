import Foundation
import Security
import CryptoKit

/// WebDAV 密码安全存储：
/// 1. 优先写入系统 Keychain（kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly，支持后台无解锁运行期间访问）；
/// 2. 若特定 TrollStore/越狱环境因缺少 Apple 签名标识导致 Keychain 不可用，自动降级为 AES-256-GCM 受保护本地加密文件，
///    确保密码绝不以明文落盘至 config.json。
enum CredentialStore {
    private static let service = "com.troll.syncclipboard.webdav"
    private static let account = "webdav_password"

    private static var fallbackCipherURL: URL {
        SharedContainer.directoryURL().appendingPathComponent(".webdav_credential.enc")
    }

    private static var fallbackKeyURL: URL {
        SharedContainer.directoryURL().appendingPathComponent(".webdav_credential.key")
    }

    static func savePassword(_ password: String) {
        if password.isEmpty {
            deleteKeychainPassword()
            deleteFallbackFiles()
            return
        }

        if saveToKeychain(password) {
            deleteFallbackFiles()
            return
        }

        saveToEncryptedFallback(password)
    }

    static func loadPassword() -> String? {
        if let kc = loadFromKeychain() {
            return kc
        }
        return loadFromEncryptedFallback()
    }

    // MARK: - Keychain 读写

    private static func baseKeychainQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    private static func saveToKeychain(_ password: String) -> Bool {
        let data = Data(password.utf8)
        let query = baseKeychainQuery()
        let attrsToUpdate: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attrsToUpdate as CFDictionary)
        if updateStatus == errSecSuccess {
            return true
        }
        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            return addStatus == errSecSuccess
        }
        return false
    }

    private static func loadFromKeychain() -> String? {
        var query = baseKeychainQuery()
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    private static func deleteKeychainPassword() {
        let query = baseKeychainQuery()
        SecItemDelete(query as CFDictionary)
    }

    // MARK: - AES-256-GCM 降级加密存储（仅当 Keychain 不可用时启用）

    private static func loadOrCreateFallbackKey() -> SymmetricKey? {
        let keyURL = fallbackKeyURL
        if let existingData = try? Data(contentsOf: keyURL), existingData.count == 32 {
            return SymmetricKey(data: existingData)
        }

        let newKey = SymmetricKey(size: .bits256)
        let rawKeyData = newKey.withUnsafeBytes { Data($0) }
        do {
            try rawKeyData.write(to: keyURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyURL.path)
            return newKey
        } catch {
            return nil
        }
    }

    private static func saveToEncryptedFallback(_ password: String) {
        guard let key = loadOrCreateFallbackKey() else { return }
        do {
            let sealed = try AES.GCM.seal(Data(password.utf8), using: key)
            guard let combined = sealed.combined else { return }
            let cipherURL = fallbackCipherURL
            try combined.write(to: cipherURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: cipherURL.path)
        } catch {
            // 保持静默，不以明文落盘
        }
    }

    private static func loadFromEncryptedFallback() -> String? {
        let keyURL = fallbackKeyURL
        let cipherURL = fallbackCipherURL
        guard let keyData = try? Data(contentsOf: keyURL), keyData.count == 32,
              let cipherData = try? Data(contentsOf: cipherURL) else {
            return nil
        }
        let key = SymmetricKey(data: keyData)
        guard let sealedBox = try? AES.GCM.SealedBox(combined: cipherData),
              let plainData = try? AES.GCM.open(sealedBox, using: key) else {
            return nil
        }
        return String(data: plainData, encoding: .utf8)
    }

    private static func deleteFallbackFiles() {
        let fm = FileManager.default
        if fm.fileExists(atPath: fallbackCipherURL.path) {
            try? fm.removeItem(at: fallbackCipherURL)
        }
        if fm.fileExists(atPath: fallbackKeyURL.path) {
            try? fm.removeItem(at: fallbackKeyURL)
        }
    }
}
