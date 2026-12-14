import Foundation
import Security

/// Where the device token is kept. It is the one secret the app holds.
public protocol TokenVault: Sendable {
    func read() -> String?
    func write(_ token: String)
    func clear()
}

/// The keychain: encrypted at rest, out of backups that are not, gone with the app.
public struct KeychainVault: TokenVault {
    private let service: String
    private let account = "device-token"

    public init(service: String = "com.unrealjune.bindery") {
        self.service = service
    }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    public func read() -> String? {
        var query = query
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func write(_ token: String) {
        SecItemDelete(query as CFDictionary)
        var item = query
        item[kSecValueData as String] = Data(token.utf8)
        // Background refresh runs while the device is locked.
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(item as CFDictionary, nil)
    }

    public func clear() {
        SecItemDelete(query as CFDictionary)
    }
}

public final class MemoryVault: TokenVault, @unchecked Sendable {
    private let lock = NSLock()
    private var token: String?

    public init(_ token: String? = nil) { self.token = token }
    public func read() -> String? { lock.withLock { token } }
    public func write(_ token: String) { lock.withLock { self.token = token } }
    public func clear() { lock.withLock { token = nil } }
}

/// Where books and covers live on the device.
public struct BookFiles: Sendable {
    public let root: URL
    private var books: URL { root.appending(path: "books", directoryHint: .isDirectory) }
    private var covers: URL { root.appending(path: "covers", directoryHint: .isDirectory) }

    public init(root: URL) {
        self.root = root
        for directory in [root.appending(path: "books"), root.appending(path: "covers")] {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
    }

    public func epub(_ id: String) -> URL { books.appending(path: "\(id).epub") }
    public func partial(_ id: String) -> URL { books.appending(path: "\(id).epub.part") }
    public func cover(_ id: String) -> URL { covers.appending(path: id) }
    public func coverPartial(_ id: String) -> URL { covers.appending(path: "\(id).part") }

    public func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    public func delete(_ url: URL) { try? FileManager.default.removeItem(at: url) }

    public func remove(_ id: String) {
        [epub(id), partial(id), cover(id), coverPartial(id)].forEach(delete)
    }

    public func clear() {
        for directory in [books, covers] {
            for file in (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [] { delete(file) }
        }
    }

    /// Replace in one step: a reader with the old file open keeps reading the old file.
    public func move(_ partial: URL, into target: URL) throws {
        if exists(target) {
            _ = try FileManager.default.replaceItemAt(target, withItemAt: partial)
        } else {
            try FileManager.default.moveItem(at: partial, to: target)
        }
    }
}
