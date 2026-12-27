import Foundation
import Observation
import SwiftData
import os.log

extension Notification.Name {
    /// 账号变更通知（切换、登入、登出）
    /// 各 Store 监听此通知以清理自身内存状态并重新加载数据
    static let accountDidChange = Notification.Name("PixivAccountDidChange")
}

/// 导航请求类型
enum NavigationRequest: Equatable {
    case userDetail(String)
    case illustDetail(Illusts)
}

/// 账号资料的非敏感备份，仅用于 SwiftData 账号记录丢失时恢复；令牌始终只保存在 Keychain。
nonisolated private struct AccountProfileBackup: Codable, Sendable {
    let userId: String
    let userImage: String
    let deviceToken: String
    let name: String
    let account: String
    let mailAddress: String
    let isPremium: Int
    let xRestrict: Int
    let isMailAuthorized: Int
    let webPHPSESSID: String?
    let webYuidB: String?
    let webPAbDId: String?
    let webPAbId: String?
    let webPAbId2: String?
}

/// 账户状态管理
@MainActor
@Observable
final class AccountStore: AuthSessionProtocol {
    static let shared = AccountStore()

    var currentAccount: AccountPersist?
    var accounts: [AccountPersist] = []
    var isLoggedIn: Bool = false
    var isLoading: Bool = false
    var error: AppError?
    var isLoaded: Bool = false
    var showTokenRefreshFailedToast: Bool = false
    var tokenRefreshErrorMessage: String = ""
    private(set) var accountGeneration: UInt = 0
    private(set) var needsCredentialReloadOnActive: Bool = false
    private var cachedTokenExpiry: Date?
    /// 启动时从钥匙串恢复登录态但缺少账号资料时，标记需要主动刷新补全昵称和头像
    private var needsProfileRefreshAfterRecovery: Bool = false

    /// 获取当前用户 ID，未登录时返回 "guest"
    var currentUserId: String {
        currentAccount?.userId ?? "guest"
    }

    /// 当前账号是否已配置 Ajax Web 会话
    var hasAjaxSession: Bool {
        guard let session = currentAccount?.webPHPSESSID else { return false }
        return !session.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private struct AjaxCookieState {
        let phpSessId: String?
        let yuidB: String?
        let pAbDId: String?
        let pAbId: String?
        let pAbId2: String?
    }

    private var currentAjaxCookies: AjaxCookieState {
        AjaxCookieState(
            phpSessId: currentAccount?.webPHPSESSID,
            yuidB: currentAccount?.webYuidB,
            pAbDId: currentAccount?.webPAbDId,
            pAbId: currentAccount?.webPAbId,
            pAbId2: currentAccount?.webPAbId2
        )
    }

    private let lastUserIdKey = "last_active_user_id"
    private let accountBackupKey = "account_profile_backup_v1"

    /// 标记用户已尝试过登录（用于游客模式判断）
    private(set) var hasAttemptedLogin: Bool = false

    /// 是否为游客模式（未登录但可以浏览公开内容）
    var isGuestMode: Bool {
        !isLoggedIn && hasAttemptedLogin
    }

    /// Web API 是否已经登录（包含有效的 PHPSESSID）
    var isWebLoggedIn: Bool {
        currentAccount?.webPHPSESSID?.contains("_") == true
    }

    /// 导航请求：用于从 Sheet 中请求主页面进行导航
    var navigationRequest: NavigationRequest?

    private let dataContainer = DataContainer.shared

    private init() {
    }

    @MainActor
    func loadAccounts() {
        let context = dataContainer.mainContext
        do {
            let descriptor = FetchDescriptor<AccountPersist>()
            self.accounts = try context.fetch(descriptor)
            updateCurrentAccountFromAccounts()
            self.isLoaded = true
        } catch {
            self.error = AppError.databaseError("无法加载账户: \(error)")
            self.isLoaded = true
        }
    }

    func loadAccountsAsync() async {
        let backgroundContext = dataContainer.createBackgroundContext()
        do {
            let descriptor = FetchDescriptor<AccountPersist>()
            let fetched = try backgroundContext.fetch(descriptor)
            let ids = fetched.map { $0.persistentModelID }

            await MainActor.run {
                let mainContext = dataContainer.mainContext
                var loaded = ids.compactMap { mainContext.model(for: $0) as? AccountPersist }

                // 后台读到的记录没能全部交到主线程时，直接在主线程重新读取，避免把登录状态误判为丢失。
                if loaded.count != ids.count {
                    let refetched = (try? mainContext.fetch(FetchDescriptor<AccountPersist>())) ?? []
                    AppLog.auth.error("启动时账号记录交接不完整: 后台读取 \(ids.count) 条, 主线程取回 \(loaded.count) 条, 重新读取 \(refetched.count) 条")
                    if !refetched.isEmpty {
                        loaded = refetched
                    }
                }

                // 上次登录过的账号这次一条都没读到：再直接读一次；读不到也要留下记录，不能不声不响地退出登录。
                if loaded.isEmpty, let lastUserId = UserDefaults.standard.string(forKey: self.lastUserIdKey), !lastUserId.isEmpty {
                    let refetched = (try? mainContext.fetch(FetchDescriptor<AccountPersist>())) ?? []
                    AppLog.auth.error("启动时未读到上次登录的账号记录, 重新读取 \(refetched.count) 条")
                    loaded = refetched
                    if loaded.isEmpty,
                       let recovered = self.recoverAccountFromKeychainIfPossible(userId: lastUserId, context: mainContext) {
                        loaded = [recovered]
                    }
                }

                AppLog.auth.debug("启动时读取账号记录 \(ids.count) 条, 可用 \(loaded.count) 条")
                self.accounts = loaded
                updateCurrentAccountFromAccounts()
                self.isLoaded = true
            }
        } catch {
            await MainActor.run {
                self.error = AppError.databaseError("无法加载账户: \(error)")
                self.isLoaded = true
            }
        }
    }

    @MainActor
    private func updateCurrentAccountFromAccounts() {
        let lastUserId = UserDefaults.standard.string(forKey: lastUserIdKey)
        let accountToUse: AccountPersist?

        if let savedAccount = accounts.first(where: { $0.userId == lastUserId }) {
            accountToUse = savedAccount
        } else if let firstAccount = accounts.first {
            accountToUse = firstAccount
            UserDefaults.standard.set(firstAccount.userId, forKey: lastUserIdKey)
        } else {
            accountToUse = nil
        }

        if let account = accountToUse {
            // 从 Keychain 加载令牌
            let loadResult = loadTokensFromKeychain(for: account)

            if !account.refreshToken.isEmpty || !account.accessToken.isEmpty {
                self.currentAccount = account
                self.isLoggedIn = true
                self.needsCredentialReloadOnActive = false
                saveAccountBackup(for: account)
                PixivAPI.shared.setAccessToken(account.accessToken)
                PixivAPI.shared.setAjaxSessionCookies(
                    phpSessId: account.webPHPSESSID,
                    yuidB: account.webYuidB,
                    pAbDId: account.webPAbDId,
                    pAbId: account.webPAbId,
                    pAbId2: account.webPAbId2
                )
            } else if loadResult.isProtectedDataUnavailable {
                // iOS 首次解锁前系统预热可能暂时无法访问 Keychain，保留登录态并在解锁/激活后重载凭证。
                self.currentAccount = account
                self.isLoggedIn = true
                self.needsCredentialReloadOnActive = true
                saveAccountBackup(for: account)
                AppLog.auth.debug("设备尚未首次解锁，延迟加载账号凭证: \(account.userId, privacy: .public)")
                PixivAPI.shared.setAccessToken("")
                PixivAPI.shared.setAjaxSessionCookies(
                    phpSessId: account.webPHPSESSID,
                    yuidB: account.webYuidB,
                    pAbDId: account.webPAbDId,
                    pAbId: account.webPAbId,
                    pAbId2: account.webPAbId2
                )
            } else {
                // SwiftData 中仍有账户资料不代表凭证可用。令牌确实缺失时保留账户列表，
                // 但不要把应用标记为已登录，否则后续请求会以空令牌运行并表现为“自动掉线”。
                self.currentAccount = nil
                self.isLoggedIn = false
                self.needsCredentialReloadOnActive = false
                AppLog.auth.error("账户凭证缺失，需要重新登录: \(account.userId, privacy: .public)")
                PixivAPI.shared.setAccessToken("")
                PixivAPI.shared.setAjaxSessionCookies(phpSessId: nil, yuidB: nil, pAbDId: nil, pAbId: nil, pAbId2: nil)
            }
        } else {
            self.currentAccount = nil
            self.isLoggedIn = false
            self.needsCredentialReloadOnActive = false
            self.cachedTokenExpiry = nil
            PixivAPI.shared.setAccessToken("")
            PixivAPI.shared.setAjaxSessionCookies(phpSessId: nil, yuidB: nil, pAbDId: nil, pAbId: nil, pAbId2: nil)
        }
    }

    /// 设备解锁或回到前台后重新加载此前受保护的凭证
    func reloadCredentialsIfNeeded() {
        guard let account = currentAccount else { return }
        guard needsCredentialReloadOnActive || (account.refreshToken.isEmpty && account.accessToken.isEmpty) else { return }

        let loadResult = loadTokensFromKeychain(for: account)
        guard !account.refreshToken.isEmpty || !account.accessToken.isEmpty else {
            if !loadResult.isProtectedDataUnavailable {
                needsCredentialReloadOnActive = false
                removePlaceholderAccountIfNeeded(account)
                currentAccount = nil
                isLoggedIn = false
                AppLog.auth.error("账户凭证缺失，需要重新登录: \(account.userId, privacy: .public)")
                PixivAPI.shared.setAccessToken("")
                PixivAPI.shared.setAjaxSessionCookies(phpSessId: nil, yuidB: nil, pAbDId: nil, pAbId: nil, pAbId2: nil)
            }
            return
        }

        needsCredentialReloadOnActive = false
        isLoggedIn = true
        saveAccountBackup(for: account)
        PixivAPI.shared.setAccessToken(account.accessToken)
        PixivAPI.shared.setAjaxSessionCookies(
            phpSessId: account.webPHPSESSID,
            yuidB: account.webYuidB,
            pAbDId: account.webPAbDId,
            pAbId: account.webPAbId,
            pAbId2: account.webPAbId2
        )
    }

    @discardableResult
    private func loadTokensFromKeychain(for account: AccountPersist) -> AuthCredentialLoadResult {
        let result = AuthCredentialStorage.loadTokens(userId: account.userId)
        if let snapshot = result.snapshot {
            account.accessToken = snapshot.accessToken
            account.refreshToken = snapshot.refreshToken
            if let phpsessid = snapshot.phpSessId {
                account.webPHPSESSID = phpsessid
            }
            cachedTokenExpiry = snapshot.tokenExpiryISO8601.flatMap { ISO8601DateFormatter().date(from: $0) }
        } else {
            cachedTokenExpiry = nil
        }
        return result
    }

    // MARK: - 账号资料备份与钥匙串恢复

    private func isPlaceholderAccount(_ account: AccountPersist) -> Bool {
        account.name.isEmpty && account.account.isEmpty && account.userImage.isEmpty
    }

    private func makeAccountBackup(from account: AccountPersist) -> AccountProfileBackup {
        AccountProfileBackup(
            userId: account.userId,
            userImage: account.userImage,
            deviceToken: account.deviceToken,
            name: account.name,
            account: account.account,
            mailAddress: account.mailAddress,
            isPremium: account.isPremium,
            xRestrict: account.xRestrict,
            isMailAuthorized: account.isMailAuthorized,
            webPHPSESSID: account.webPHPSESSID,
            webYuidB: account.webYuidB,
            webPAbDId: account.webPAbDId,
            webPAbId: account.webPAbId,
            webPAbId2: account.webPAbId2
        )
    }

    private func makeAccount(from backup: AccountProfileBackup) -> AccountPersist {
        AccountPersist(
            userId: backup.userId,
            userImage: backup.userImage,
            accessToken: "",
            refreshToken: "",
            deviceToken: backup.deviceToken,
            name: backup.name,
            account: backup.account,
            mailAddress: backup.mailAddress,
            passWord: "",
            isPremium: backup.isPremium,
            xRestrict: backup.xRestrict,
            isMailAuthorized: backup.isMailAuthorized,
            webPHPSESSID: backup.webPHPSESSID,
            webYuidB: backup.webYuidB,
            webPAbDId: backup.webPAbDId,
            webPAbId: backup.webPAbId,
            webPAbId2: backup.webPAbId2
        )
    }

    private func loadAccountBackups() -> [String: AccountProfileBackup] {
        guard let data = UserDefaults.standard.data(forKey: accountBackupKey) else { return [:] }
        return (try? JSONDecoder().decode([String: AccountProfileBackup].self, from: data)) ?? [:]
    }

    private func persistAccountBackups(_ backups: [String: AccountProfileBackup]) {
        if backups.isEmpty {
            UserDefaults.standard.removeObject(forKey: accountBackupKey)
            return
        }
        guard let data = try? JSONEncoder().encode(backups) else {
            AppLog.auth.error("保存账号资料备份失败: 编码失败")
            return
        }
        UserDefaults.standard.set(data, forKey: accountBackupKey)
    }

    private func saveAccountBackup(for account: AccountPersist) {
        guard !isPlaceholderAccount(account) else { return }
        var backups = loadAccountBackups()
        backups[account.userId] = makeAccountBackup(from: account)
        persistAccountBackups(backups)
    }

    private func removeAccountBackup(userId: String) {
        var backups = loadAccountBackups()
        guard backups.removeValue(forKey: userId) != nil else { return }
        persistAccountBackups(backups)
    }

    private func recoverAccountFromKeychainIfPossible(userId: String, context: ModelContext) -> AccountPersist? {
        let loadResult = AuthCredentialStorage.loadTokens(userId: userId)
        let snapshot = loadResult.snapshot
        guard snapshot != nil || loadResult.isProtectedDataUnavailable else {
            AppLog.auth.error("启动时未读到上次登录的账号记录，钥匙串中也没有可用凭证")
            return nil
        }

        let backup = loadAccountBackups()[userId]
        let account: AccountPersist
        if let backup {
            account = makeAccount(from: backup)
        } else {
            account = AccountPersist(
                userId: userId,
                userImage: "",
                accessToken: "",
                refreshToken: "",
                deviceToken: "",
                name: "",
                account: "",
                mailAddress: "",
                passWord: "",
                isPremium: 0,
                xRestrict: 0,
                isMailAuthorized: 0
            )
        }

        if let snapshot {
            account.accessToken = snapshot.accessToken
            account.refreshToken = snapshot.refreshToken
            if let phpsessid = snapshot.phpSessId, !phpsessid.isEmpty {
                account.webPHPSESSID = phpsessid
            }
        }

        context.insert(account)
        do {
            try context.save()
        } catch {
            AppLog.auth.error("从钥匙串恢复登录态时写回账号记录失败: \(error.localizedDescription, privacy: .public)")
        }

        let hasBackup = backup != nil
        needsProfileRefreshAfterRecovery = !hasBackup || (backup?.name.isEmpty ?? true)
        AppLog.auth.error("启动时从钥匙串恢复登录态 (含备份=\(hasBackup)) 令牌可用=\(snapshot != nil) 钥匙串暂时不可用=\(loadResult.isProtectedDataUnavailable)")
        return account
    }

    private func removePlaceholderAccountIfNeeded(_ account: AccountPersist) {
        guard isPlaceholderAccount(account) else { return }
        let placeholderUserId = account.userId
        accounts.removeAll { $0.userId == placeholderUserId }
        let context = dataContainer.mainContext
        context.delete(account)
        try? context.save()
        if UserDefaults.standard.string(forKey: lastUserIdKey) == placeholderUserId {
            UserDefaults.standard.removeObject(forKey: lastUserIdKey)
        }
        AppLog.auth.error("钥匙串中无可用凭证，已清理启动时恢复的空壳账号记录")
    }

    @discardableResult
    private func saveTokensToKeychain(for account: AccountPersist, expiresIn: Int = 3600) -> Bool {
        let saved = AuthCredentialStorage.saveTokens(
            userId: account.userId,
            accessToken: account.accessToken,
            refreshToken: account.refreshToken,
            phpSessId: account.webPHPSESSID,
            expiresIn: expiresIn
        )
        if saved {
            cachedTokenExpiry = Date().addingTimeInterval(TimeInterval(expiresIn))
        } else {
            AppLog.auth.error("保存令牌到钥匙串失败，本次仅在内存生效: \(account.userId, privacy: .public)")
        }
        return saved
    }

    private func deleteTokensFromKeychain(userId: String) {
        AuthCredentialStorage.deleteTokens(userId: userId)
    }

    /// 主动刷新缓冲时间，提前刷新避免边缘情况
    private static let tokenRefreshBuffer: TimeInterval = 300

    /// 标记用户已尝试过登录（启动时调用）
    func markLoginAttempted() {
        hasAttemptedLogin = true
    }

    /// 启动或回到前台时检查 token 是否已过期，过期则主动刷新
    func refreshTokenIfExpired() async {
        reloadCredentialsIfNeeded()
        guard let account = currentAccount, !account.refreshToken.isEmpty else { return }
        let needsProfileRefresh = (needsProfileRefreshAfterRecovery || isPlaceholderAccount(account))
            && (account.name.isEmpty || account.account.isEmpty)
        guard isTokenExpired() || needsProfileRefresh else {
            AppLog.token.debug("token 仍有效，跳过主动刷新")
            return
        }

        AppLog.token.debug(needsProfileRefresh ? "恢复后的账号资料为空，主动刷新以补全用户信息..." : "token 已过期，主动刷新...")

        do {
            try await SessionManager.shared.refreshTokenIfNeeded(force: true)
            if !account.name.isEmpty, !account.account.isEmpty {
                needsProfileRefreshAfterRecovery = false
            }
        } catch {
            // 静默失败 — NetworkClient 的失败重试兜底
            AppLog.token.debug("主动刷新失败，后续请求将自动重试: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// 判断存储的 token 是否已过期
    func isTokenExpired() -> Bool {
        guard let account = currentAccount else { return true }
        guard !account.accessToken.isEmpty else { return true }
        guard let expiryDate = cachedTokenExpiry else {
            // 无过期时间 → 按已过期处理
            return true
        }
        // 提前 buffer 时间刷新，避免边缘情况
        return Date() >= expiryDate.addingTimeInterval(-Self.tokenRefreshBuffer)
    }

    /// 请求导航到指定目标
    @MainActor
    func requestNavigation(_ request: NavigationRequest) {
        self.navigationRequest = request
    }

    /// 使用 refresh_token 登录
    func loginWithRefreshToken(_ refreshToken: String) async {
        isLoading = true
        error = nil

        do {
            let (accessToken, newRefreshToken, user, expiresIn) = try await PixivAPI.shared.loginWithRefreshToken(refreshToken)

            // 创建新账户
            let account = AccountPersist(
                user: user,
                accessToken: accessToken,
                refreshToken: newRefreshToken,
                deviceToken: ""
            )

            try await saveAccount(account, expiresIn: expiresIn)
            isLoading = false
        } catch {
            self.error = AppError.networkError("登录失败: \(error.localizedDescription)")
            isLoading = false
        }
    }

    /// 使用 code 登录
    func loginWithCode(_ code: String, codeVerifier: String) async {
        isLoading = true
        error = nil

        do {
            let (accessToken, refreshToken, user, expiresIn) = try await PixivAPI.shared.loginWithCode(code, codeVerifier: codeVerifier)

            // 创建新账户
            let account = AccountPersist(
                user: user,
                accessToken: accessToken,
                refreshToken: refreshToken,
                deviceToken: ""
            )

            try await saveAccount(account, expiresIn: expiresIn)
            isLoading = false
        } catch {
            self.error = AppError.networkError("登录失败: \(error.localizedDescription)")
            isLoading = false
        }
    }

    /// 保存新账户
    func saveAccount(_ account: AccountPersist, expiresIn: Int = 3600) async throws {
        let context = dataContainer.mainContext
        let targetUserId = account.userId

        // 保存到 Keychain
        guard saveTokensToKeychain(for: account, expiresIn: expiresIn) else {
            throw AppError.databaseError("无法将登录凭证保存到钥匙串，请检查系统钥匙串权限后重试")
        }

        // 检查是否已存在
        let descriptor = FetchDescriptor<AccountPersist>(
            predicate: #Predicate { $0.userId == targetUserId }
        )
        if let existing = try context.fetch(descriptor).first {
            // 更新已存在的账户
            existing.accessToken = account.accessToken
            existing.refreshToken = account.refreshToken
            existing.deviceToken = account.deviceToken
            existing.userImage = account.userImage
            existing.name = account.name
            existing.account = account.account
            existing.mailAddress = account.mailAddress
            existing.isPremium = account.isPremium
            existing.xRestrict = account.xRestrict
            existing.isMailAuthorized = account.isMailAuthorized
            if let webPHPSESSID = account.webPHPSESSID {
                existing.webPHPSESSID = webPHPSESSID
            }
        } else {
            // 添加新账户
            context.insert(account)
        }

        try context.save()
        UserDefaults.standard.set(account.userId, forKey: lastUserIdKey)

        // 重新加载账户列表
        loadAccounts()

        // 设置为重新加载后的托管对象，避免继续持有刚创建的非托管对象。
        if let savedAccount = accounts.first(where: { $0.userId == targetUserId }) {
            self.currentAccount = savedAccount
            saveAccountBackup(for: savedAccount)
        } else {
            self.currentAccount = account
            saveAccountBackup(for: account)
        }
        self.isLoggedIn = true

        // 清理缓存并重新加载数据
        await onAccountChanged()
    }

    /// 删除账户
    func deleteAccount(_ account: AccountPersist) throws {
        let context = dataContainer.mainContext
        let targetUserId = account.userId

        let descriptor = FetchDescriptor<AccountPersist>(
            predicate: #Predicate { $0.userId == targetUserId }
        )
        if let existing = try context.fetch(descriptor).first {
            context.delete(existing)
            try context.save()
        }

        // 从 Keychain 和本地备份中删除，避免主动登出后又被自动恢复
        deleteTokensFromKeychain(userId: targetUserId)
        removeAccountBackup(userId: targetUserId)

        loadAccounts()
    }

    /// 更新账户信息
    func updateAccount(_ account: AccountPersist, expiresIn: Int = 3600) throws {
        let context = dataContainer.mainContext
        let targetUserId = account.userId

        let descriptor = FetchDescriptor<AccountPersist>(
            predicate: #Predicate { $0.userId == targetUserId }
        )
        if let existing = try context.fetch(descriptor).first {
            existing.accessToken = account.accessToken
            existing.refreshToken = account.refreshToken
            existing.userImage = account.userImage
            existing.name = account.name
            existing.account = account.account
            existing.mailAddress = account.mailAddress
            existing.isPremium = account.isPremium
            existing.xRestrict = account.xRestrict
            existing.isMailAuthorized = account.isMailAuthorized
            try context.save()
            // 同步保存到 Keychain，确保下次启动时加载的是最新 token
            guard saveTokensToKeychain(for: existing, expiresIn: expiresIn) else {
                throw AppError.databaseError("无法更新钥匙串中的登录凭证")
            }
            saveAccountBackup(for: existing)
        }
    }

    /// 切换当前账户
    func switchAccount(_ account: AccountPersist) async throws(AppError) {
        guard !isLoggedIn || currentAccount?.userId != account.userId else { return }
        let previousTokenExpiry = cachedTokenExpiry
        let credentials = loadTokensFromKeychain(for: account)
        guard let snapshot = credentials.snapshot, !snapshot.refreshToken.isEmpty else {
            cachedTokenExpiry = previousTokenExpiry
            if credentials.isProtectedDataUnavailable {
                throw .authenticationError(String(localized: "请解锁设备后再切换账号"))
            }
            throw .authenticationError(String(localized: "目标账号缺少登录凭证，请重新登录"))
        }
        self.currentAccount = account
        self.isLoggedIn = true
        self.needsCredentialReloadOnActive = false
        PixivAPI.shared.setAccessToken(account.accessToken)
        PixivAPI.shared.setAjaxSessionCookies(
            phpSessId: account.webPHPSESSID,
            yuidB: account.webYuidB,
            pAbDId: account.webPAbDId,
            pAbId: account.webPAbId,
            pAbId2: account.webPAbId2
        )
        UserDefaults.standard.set(account.userId, forKey: lastUserIdKey)
        saveAccountBackup(for: account)

        await onAccountChanged()
        guard isTokenExpired() else { return }
        do {
            try await SessionManager.shared.refreshTokenIfNeeded()
        } catch NetworkError.httpError(let statusCode) where statusCode == 400 || statusCode == 401 {
            throw .authenticationError(String(localized: "目标账号的登录凭证已失效，请重新登录"))
        } catch {
            throw .networkError(String(localized: "目标账号的会话刷新失败，请稍后重试"))
        }
    }

    /// 登出
    func logout() async throws {
        hasAttemptedLogin = true
        if let current = currentAccount {
            try deleteAccount(current)

            // 如果登出后没有当前账号了（说明刚才删除的是最后一个账号）
            if currentAccount == nil {
                UserDefaults.standard.removeObject(forKey: lastUserIdKey)
                PixivAPI.shared.setAccessToken("")
                PixivAPI.shared.setAjaxSessionCookies(phpSessId: nil, yuidB: nil, pAbDId: nil, pAbId: nil, pAbId2: nil)
            }
        }

        await onAccountChanged()
    }

    /// 当账号变动（切换、登入、登出）时调用
    private func onAccountChanged() async {
        accountGeneration &+= 1

        // 1. 清理内存缓存
        CacheManager.shared.clearAll()

        // 2. 通知各 Store 清理内存状态并重新加载数据
        NotificationCenter.default.post(name: .accountDidChange, object: nil)

        // 3. 重置导航或其他全局状态
        self.navigationRequest = nil
    }

    /// 更新当前账号的 Ajax Web 会话（PHPSESSID）
    func updateCurrentAccountPHPSESSID(_ phpsessid: String?) {
        updateCurrentAccountAjaxCookies(
            phpSessId: phpsessid,
            yuidB: currentAjaxCookies.yuidB,
            pAbDId: currentAjaxCookies.pAbDId,
            pAbId: currentAjaxCookies.pAbId,
            pAbId2: currentAjaxCookies.pAbId2
        )
    }

    /// 更新当前账号的 Ajax Web 会话 cookies
    func updateCurrentAccountAjaxCookies(
        phpSessId: String?,
        yuidB: String?,
        pAbDId: String?,
        pAbId: String?,
        pAbId2: String?
    ) {
        guard let current = currentAccount else { return }

        current.webPHPSESSID = normalizeCookieValue(phpSessId)
        current.webYuidB = normalizeCookieValue(yuidB)
        current.webPAbDId = normalizeCookieValue(pAbDId)
        current.webPAbId = normalizeCookieValue(pAbId)
        current.webPAbId2 = normalizeCookieValue(pAbId2)

        do {
            try dataContainer.save()
            saveAccountBackup(for: current)
        } catch {
            self.error = AppError.databaseError("无法保存 Ajax 会话: \(error)")
        }

        // 同步保存 PHPSESSID 到 Keychain，确保下次启动时能恢复
        AuthCredentialStorage.savePHPSESSID(userId: current.userId, phpSessId: current.webPHPSESSID)

        PixivAPI.shared.setAjaxSessionCookies(
            phpSessId: current.webPHPSESSID,
            yuidB: current.webYuidB,
            pAbDId: current.webPAbDId,
            pAbId: current.webPAbId,
            pAbId2: current.webPAbId2
        )
    }

    /// 清除当前账号的 Ajax Web 会话
    func clearCurrentAccountPHPSESSID() {
        updateCurrentAccountAjaxCookies(
            phpSessId: nil,
            yuidB: nil,
            pAbDId: nil,
            pAbId: nil,
            pAbId2: nil
        )
    }

    private func normalizeCookieValue(_ value: String?) -> String? {
        let normalized = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let normalized, !normalized.isEmpty {
            return normalized
        }
        return nil
    }

    /// 更新用户信息
    func updateUserInfo(_ userImage: String) throws {
        guard let current = currentAccount else { return }

        current.userImage = userImage
        try dataContainer.save()
        saveAccountBackup(for: current)
    }

    /// 刷新当前账户信息
    func refreshCurrentAccount() async {
        reloadCredentialsIfNeeded()
        guard let account = currentAccount, !account.refreshToken.isEmpty else { return }

        do {
            try await SessionManager.shared.refreshTokenIfNeeded(force: true)
        } catch {
            AppLog.auth.error("刷新账户信息失败: \(error.localizedDescription, privacy: .public)")
        }
    }
}
