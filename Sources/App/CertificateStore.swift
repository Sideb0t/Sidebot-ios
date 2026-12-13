import Foundation
import Security

struct CertificateInfo: Equatable {
    var teamID: String? = nil
    var expiresAt: Date? = nil
    var subject: String? = nil

    var daysRemaining: Int? {
        guard let expiresAt else { return nil }
        return Calendar.current.dateComponents([.day], from: Date(), to: expiresAt).day
    }
}

/// The signing certificate guests are signed with. Kept in the Keychain (the p12 and its password in separate
/// items) and injected into the vendored LiveContainer signer on launch.
final class CertificateStore {
    static let shared = CertificateStore()

    private let service = "com.sidebot.ios"
    private let p12Account = "signing.p12"
    private let passwordAccount = "signing.password"

    private(set) var p12: Data?
    private(set) var password: String?
    private(set) var info: CertificateInfo?

    private init() {
        load()
    }

    var isConfigured: Bool { p12 != nil }

    /// Reads the Keychain and hands the certificate to the runtime. Also called on every launch.
    func load() {
        p12 = read(account: p12Account)
        password = read(account: passwordAccount).flatMap { String(data: $0, encoding: .utf8) }
        SideBotLCRuntime.setCertificateData(p12, password: password)
    }

    /// Validates the p12 with ZSign and only then stores it. Returns the certificate's team id.
    @discardableResult
    func importCertificate(p12Data: Data, password: String) throws -> CertificateInfo {
        SideBotLCRuntime.setCertificateData(p12Data, password: password)
        guard let teamID = SideBotLCRuntime.teamID(forCertificate: p12Data, password: password), !teamID.isEmpty else {
            SideBotLCRuntime.setCertificateData(self.p12, password: self.password)
            throw CertificateError.invalid(password: password)
        }
        try write(p12Data, account: p12Account)
        try write(Data(password.utf8), account: passwordAccount)
        self.p12 = p12Data
        self.password = password
        var certificate = info ?? CertificateInfo()
        certificate.teamID = teamID
        info = certificate
        return certificate
    }

    func remove() {
        delete(account: p12Account)
        delete(account: passwordAccount)
        p12 = nil
        password = nil
        info = nil
        SideBotLCRuntime.setCertificateData(nil, password: nil)
    }

    /// Expiry through ZSign (needs the p12 already injected).
    func validate() async -> CertificateInfo? {
        guard p12 != nil else { return nil }
        let result = await withCheckedContinuation { (continuation: CheckedContinuation<(Int32, TimeInterval, String?), Never>) in
            SideBotLCRuntime.validateCertificate { status, expiresAt, message in
                continuation.resume(returning: (status, expiresAt, message))
            }
        }
        var certificate = info ?? CertificateInfo()
        if result.0 == 0 {
            certificate.expiresAt = result.1 > 0 ? Date(timeIntervalSince1970: result.1) : nil
            certificate.subject = result.2
            info = certificate
        }
        return info
    }

    enum CertificateError: LocalizedError {
        case invalid(password: String)

        var errorDescription: String? {
            switch self {
            case .invalid:
                return L10n.t("Не вдалося прочитати .p12. Перевірте пароль і сам файл сертифіката.",
                              "Could not read the .p12. Check the password and the certificate file.")
            }
        }
    }

    // MARK: Keychain

    private func write(_ data: Data, account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        var attributes = query
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw NSError(domain: "SideBot.Keychain", code: Int(status),
                          userInfo: [NSLocalizedDescriptionKey: "Keychain write failed (\(status))"])
        }
    }

    private func read(account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
    }

    private func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
