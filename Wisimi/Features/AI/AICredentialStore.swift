import Foundation
import Security
import WisimiCore

struct AICredentialStore {
    private let service: String
    private let operations: KeychainOperations

    init(service: String = "wisimi.ai", operations: KeychainOperations = .live) {
        self.service = service
        self.operations = operations
    }

    private func item(for providerID: AIProviderID) -> KeychainItem {
        KeychainItem(
            service: service,
            account: providerID.rawValue,
            accessibility: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            synchronizable: false,
            operations: operations
        )
    }

    func isConfigured(for providerID: AIProviderID) -> Bool {
        do {
            return try load(for: providerID)?.isEmpty == false
        } catch {
            return false
        }
    }

    func load(for providerID: AIProviderID) throws -> String? {
        guard let data = try mapped({ try item(for: providerID).load() }) else { return nil }
        guard let token = String(data: data, encoding: .utf8) else {
            throw AICredentialStoreError.keychain(errSecDecode)
        }
        return token
    }

    func prepareForBackgroundAccess() throws {
        // Update existing items while unlocked, without asking for tokens again.
        try mapped {
            for providerID in AIProviderID.allCases {
                let keychainItem = item(for: providerID)
                if let data = try keychainItem.load() {
                    try keychainItem.save(data)
                }
            }
        }
    }

    func save(_ token: String, for providerID: AIProviderID) throws {
        let normalized = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { throw AICredentialStoreError.emptyToken }
        try mapped { try item(for: providerID).save(Data(normalized.utf8)) }
    }

    func delete(for providerID: AIProviderID) throws {
        try mapped { try item(for: providerID).delete() }
    }

    private func mapped<T>(_ operation: () throws -> T) throws -> T {
        do {
            return try operation()
        } catch let error as KeychainError {
            throw AICredentialStoreError.keychain(error.status)
        }
    }
}

enum AICredentialStoreError: LocalizedError {
    case emptyToken
    case keychain(OSStatus)

    var errorDescription: String? {
        switch self {
        case .emptyToken: "API Key 不能为空"
        case .keychain: "无法访问本机 Keychain"
        }
    }
}
