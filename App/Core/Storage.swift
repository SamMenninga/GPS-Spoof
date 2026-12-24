import Foundation
import Security

enum Storage {
    /// Private to the app: holds the pairing keys, the developer image and sign-in state.
    static let folder: URL = {
        var url = URL.applicationSupportDirectory.appending(path: "Elsewhere", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        return url
    }()

    static let pairingFile = folder.appending(path: "pairing.plist")
    static let signInState = folder.appending(path: "signin", directoryHint: .isDirectory)

    static var isPaired: Bool {
        FileManager.default.fileExists(atPath: pairingFile.path)
    }

    static func load<T: Decodable>(_ key: String, default value: T) -> T {
        guard let data = UserDefaults.standard.data(forKey: key),
              let decoded = try? JSONDecoder().decode(T.self, from: data) else { return value }
        return decoded
    }

    static func save<T: Encodable>(_ value: T, as key: String) {
        UserDefaults.standard.set(try? JSONEncoder().encode(value), forKey: key)
    }
}

/// The Apple Account used for refreshing. Kept in the keychain of this device only.
struct Credentials: Codable, Equatable {
    var appleId: String
    var password: String

    private static let query: [CFString: Any] = [
        kSecClass: kSecClassGenericPassword,
        kSecAttrService: "app.elsewhere.account",
        kSecAttrAccount: "apple",
    ]

    static func load() -> Credentials? {
        var query = query
        query[kSecReturnData] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(Credentials.self, from: data)
    }

    func save() throws {
        Self.delete()
        var query = Self.query
        query[kSecValueData] = try JSONEncoder().encode(self)
        query[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw CoreError(code: "keychain", message: "Could not save the account (\(status)).")
        }
    }

    static func delete() {
        SecItemDelete(query as CFDictionary)
    }
}
