import Foundation
import os.log

/// 单个账号的认证凭证快照
struct AuthTokenSnapshot {
    var accessToken: String
    var refreshToken: String
    var phpSessId: String?
    var tokenExpiryISO8601: String?
}

/// 凭证加载结果
struct AuthCredentialLoadResult {
    let snapshot: AuthTokenSnapshot?
    let isProtectedDataUnavailable: Bool
}

/// 认证凭证存储：仅使用 Keychain
enum AuthCredentialStorage {
    private static let migrationKeyPrefix = "auth_keychain_accessibility_migrated_v1_"

    /// 保存完整认证凭证到 Keychain
    @discardableResult
    static func saveTokens(
        userId: String,
        accessToken: String,
        refreshToken: String,
        phpSessId: String?,
        expiresIn: Int
    ) -> Bool {
        let expiryDate = Date().addingTimeInterval(TimeInterval(expiresIn))
        let expiryString = ISO8601DateFormatter().string(from: expiryDate)
        AppLog.token.debug("服务端返回 expires_in=\(expiresIn)s (\(Double(expiresIn) / 60) 分钟)")
        AppLog.token.debug("token 过期时间: \(expiryString, privacy: .public)")

        let snapshot = AuthTokenSnapshot(
            accessToken: accessToken,
            refreshToken: refreshToken,
            phpSessId: phpSessId,
            tokenExpiryISO8601: expiryString
        )

        let keychainSaved = saveSnapshotToKeychain(snapshot, userId: userId)
        if keychainSaved {
            UserDefaults.standard.set(true, forKey: migrationKeyPrefix + userId)
        }
        return keychainSaved
    }

    /// 单独更新 Web API PHPSESSID
    static func savePHPSESSID(userId: String, phpSessId: String?) {
        do {
            if let phpSessId {
                try KeychainHelper.save(
                    phpSessId,
                    service: KeychainHelper.Service.authTokens,
                    account: KeychainHelper.accountKey(userId: userId, type: .phpsessid)
                )
            } else {
                try KeychainHelper.delete(
                    service: KeychainHelper.Service.authTokens,
                    account: KeychainHelper.accountKey(userId: userId, type: .phpsessid)
                )
            }
        } catch {
            AppLog.auth.error("Failed to save Web API session to keychain for \(userId, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    /// 加载账号凭证，并识别首次解锁前 Keychain 不可访问或临时读取失败的状态
    static func loadTokens(userId: String) -> AuthCredentialLoadResult {
        var keychainUnavailable = false
        var loadedFromFallback = false

        func loadKeychainItem(_ type: KeychainHelper.AuthTokenType) -> String? {
            let services = KeychainHelper.Service.authTokenSearchOrder
            for (index, service) in services.enumerated() {
                for attempt in 0..<2 {
                    do {
                        if let value = try KeychainHelper.load(
                            service: service,
                            account: KeychainHelper.accountKey(userId: userId, type: type)
                        ) {
                            if index > 0 { loadedFromFallback = true }
                            return value
                        }
                        break
                    } catch let error as KeychainError where error.isTransientReadFailure {
                        if attempt == 0 {
                            Thread.sleep(forTimeInterval: 0.1)
                            continue
                        }
                        keychainUnavailable = true
                        AppLog.auth.error("Keychain temporarily unavailable for \(userId, privacy: .public) (\(type.rawValue, privacy: .public)): \(error.localizedDescription, privacy: .public)")
                        return nil
                    } catch {
                        keychainUnavailable = true
                        AppLog.auth.error("Failed to load keychain item \(type.rawValue, privacy: .public) for \(userId, privacy: .public): \(error.localizedDescription, privacy: .public)")
                        return nil
                    }
                }
            }
            return nil
        }

        let keychainAccessToken = loadKeychainItem(.accessToken)
        let keychainRefreshToken = loadKeychainItem(.refreshToken)
        let keychainPHPSESSID = loadKeychainItem(.phpsessid)
        let keychainExpiry = loadKeychainItem(.tokenExpiry)

        let hasRefreshToken = !(keychainRefreshToken ?? "").isEmpty
        let hasAccessToken = !(keychainAccessToken ?? "").isEmpty
        if hasRefreshToken || hasAccessToken {
            let snapshot = AuthTokenSnapshot(
                accessToken: keychainAccessToken ?? "",
                refreshToken: keychainRefreshToken ?? "",
                phpSessId: keychainPHPSESSID,
                tokenExpiryISO8601: keychainExpiry
            )

            if loadedFromFallback || !UserDefaults.standard.bool(forKey: migrationKeyPrefix + userId) {
                if saveSnapshotToKeychain(snapshot, userId: userId) {
                    UserDefaults.standard.set(true, forKey: migrationKeyPrefix + userId)
                }
            }

            return AuthCredentialLoadResult(snapshot: snapshot, isProtectedDataUnavailable: false)
        }

        return AuthCredentialLoadResult(
            snapshot: nil,
            isProtectedDataUnavailable: keychainUnavailable
        )
    }

    /// 删除指定账号的 Keychain 凭证
    static func deleteTokens(userId: String) {
        do {
            try KeychainHelper.delete(service: KeychainHelper.Service.authTokens, account: KeychainHelper.accountKey(userId: userId, type: .accessToken))
            try KeychainHelper.delete(service: KeychainHelper.Service.authTokens, account: KeychainHelper.accountKey(userId: userId, type: .refreshToken))
            try KeychainHelper.delete(service: KeychainHelper.Service.authTokens, account: KeychainHelper.accountKey(userId: userId, type: .phpsessid))
            try KeychainHelper.delete(service: KeychainHelper.Service.authTokens, account: KeychainHelper.accountKey(userId: userId, type: .tokenExpiry))
        } catch {
            AppLog.auth.error("Failed to delete tokens from keychain for \(userId, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }

        UserDefaults.standard.removeObject(forKey: migrationKeyPrefix + userId)
    }

    // MARK: - Private Helpers

    @discardableResult
    private static func saveSnapshotToKeychain(_ snapshot: AuthTokenSnapshot, userId: String) -> Bool {
        for attempt in 0..<2 {
            do {
                try KeychainHelper.save(snapshot.accessToken, service: KeychainHelper.Service.authTokens, account: KeychainHelper.accountKey(userId: userId, type: .accessToken))
                try KeychainHelper.save(snapshot.refreshToken, service: KeychainHelper.Service.authTokens, account: KeychainHelper.accountKey(userId: userId, type: .refreshToken))
                if let phpSessId = snapshot.phpSessId {
                    try KeychainHelper.save(phpSessId, service: KeychainHelper.Service.authTokens, account: KeychainHelper.accountKey(userId: userId, type: .phpsessid))
                } else {
                    try KeychainHelper.delete(service: KeychainHelper.Service.authTokens, account: KeychainHelper.accountKey(userId: userId, type: .phpsessid))
                }
                if let expiry = snapshot.tokenExpiryISO8601 {
                    try KeychainHelper.save(expiry, service: KeychainHelper.Service.authTokens, account: KeychainHelper.accountKey(userId: userId, type: .tokenExpiry))
                }
                return true
            } catch {
                AppLog.auth.error("Failed to save tokens to keychain (attempt \(attempt + 1)/2) for \(userId, privacy: .public): \(error.localizedDescription, privacy: .public)")
                if attempt == 0 {
                    Thread.sleep(forTimeInterval: 0.1)
                }
            }
        }
        return false
    }
}
