import AppKit
import Foundation
import Observation

/// Main application model for SwiftUI-first architecture.
@MainActor
@Observable
final class AppModel {
    // MARK: - Published State

    var settings: AppSettings = .default {
        didSet {
            guard hasLoadedSettings else { return }
            scheduleSettingsSave(previous: oldValue)
        }
    }

    var usageData: UsageData?
    var isLoading: Bool = false
    var isRefreshing: Bool = false
    var errorMessage: String?
    var isSetupComplete: Bool = false
    var isReady: Bool = false
    /// Browsers offered in the "Import from Browser" menu.
    var importableBrowsers: [SessionImportBrowser] = []

    // MARK: - Dependencies

    @ObservationIgnored private let settingsRepository: SettingsRepositoryProtocol
    @ObservationIgnored private let keychainRepository: KeychainRepositoryProtocol
    @ObservationIgnored private let usageService: UsageServiceProtocol
    @ObservationIgnored private let notificationService: NotificationServiceProtocol
    @ObservationIgnored private let sessionKeyImportService: SessionKeyImportServiceProtocol

    // MARK: - Private

    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var settingsSaveTask: Task<Void, Never>?
    @ObservationIgnored private var wakeTask: Task<Void, Never>?
    @ObservationIgnored private var hasLoadedSettings: Bool = false
    @ObservationIgnored private let refreshClock = ContinuousClock()

    // MARK: - Initialization

    init(
        settingsRepository: SettingsRepositoryProtocol = SettingsRepository(),
        keychainRepository: KeychainRepositoryProtocol = KeychainRepository(),
        usageService: UsageServiceProtocol? = nil,
        notificationService: NotificationServiceProtocol? = nil,
        sessionKeyImportService: SessionKeyImportServiceProtocol = SessionKeyImportService()
    ) {
        self.settingsRepository = settingsRepository
        self.keychainRepository = keychainRepository
        self.sessionKeyImportService = sessionKeyImportService

        let networkService = NetworkService()
        let cacheRepository = CacheRepository()
        let usageService = usageService ?? UsageService(
            networkService: networkService,
            cacheRepository: cacheRepository,
            keychainRepository: keychainRepository,
            settingsRepository: settingsRepository
        )
        self.usageService = usageService
        self.notificationService = notificationService ?? NotificationService(
            settingsRepository: settingsRepository
        )

        self.notificationService.setupDelegate()
    }

    // MARK: - Lifecycle

    func bootstrap() async {
        guard !isReady else { return }
        settings = await settingsRepository.load()
        hasLoadedSettings = true

        isSetupComplete = await keychainRepository.exists(account: "default")
        isReady = true

        if isSetupComplete {
            await refreshUsage(forceRefresh: true)
            startRefreshLoop()
        }

        startWakeObserver()
    }

    // MARK: - Usage

    func refreshUsage(forceRefresh: Bool = false) async {
        guard isSetupComplete else {
            usageData = nil
            return
        }
        guard !isRefreshing else { return }

        if usageData == nil {
            isLoading = true
        }
        isRefreshing = true
        errorMessage = nil

        defer {
            isLoading = false
            isRefreshing = false
        }

        do {
            let data = try await usageService.fetchUsage(forceRefresh: forceRefresh)
            usageData = data
            await notificationService.evaluateThresholds(
                usageData: data,
                settings: settings
            )
        } catch is CancellationError {
            // A refresh superseded by a newer one is not a failure worth showing.
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Session Key

    func loadSessionKey() async -> String? {
        do {
            return try await keychainRepository.retrieve(account: "default")
        } catch KeychainError.notFound {
            return nil
        } catch {
            return nil
        }
    }

    func validateAndSaveSessionKey(_ rawValue: String) async throws -> Bool {
        let sessionKey = try SessionKey(rawValue)
        let isValid = try await usageService.validateSessionKey(sessionKey)

        guard isValid else {
            return false
        }

        try await saveValidatedSessionKey(sessionKey)
        return true
    }

    func refreshImportableBrowsers() async {
        importableBrowsers = await sessionKeyImportService.availableBrowsers()
    }

    /// Imports a Claude session from one browser, or from every browser when `browser` is nil.
    ///
    /// Every session found is checked with Claude before it is saved, so a signed-out
    /// session left in one browser (or profile) no longer hides a working one in another.
    func importAndSaveSessionKey(from browser: SessionImportBrowser? = nil) async throws -> ImportedSessionKey {
        let browsers: [SessionImportBrowser]
        if let browser {
            browsers = [browser]
        } else {
            browsers = await sessionKeyImportService.availableBrowsers()
            importableBrowsers = browsers
        }

        var lookupErrors: [SessionKeyImportError] = []
        var rejectedSources: [String] = []
        var networkError: Error?

        for candidateBrowser in browsers {
            let candidates: [ImportedSessionKey]
            do {
                candidates = try await sessionKeyImportService.sessionKeyCandidates(in: candidateBrowser)
            } catch let error as SessionKeyImportError {
                lookupErrors.append(error)
                continue
            } catch {
                lookupErrors.append(.accessDenied)
                continue
            }

            for candidate in candidates {
                guard let sessionKey = try? SessionKey(candidate.value) else { continue }
                do {
                    if try await usageService.validateSessionKey(sessionKey) {
                        try await saveValidatedSessionKey(sessionKey)
                        return candidate
                    }
                    rejectedSources.append(candidate.sourceDescription)
                } catch let error as AppError {
                    throw error
                } catch {
                    // Offline or Claude unreachable: keep looking, report it if nothing works.
                    networkError = networkError ?? error
                }
            }
        }

        if let networkError {
            throw networkError
        }
        throw Self.importFailure(
            requestedBrowser: browser,
            rejectedSources: rejectedSources,
            lookupErrors: lookupErrors
        )
    }

    /// Picks the error that tells the user the most about why nothing was imported.
    nonisolated static func importFailure(
        requestedBrowser: SessionImportBrowser?,
        rejectedSources: [String],
        lookupErrors: [SessionKeyImportError]
    ) -> SessionKeyImportError {
        if !rejectedSources.isEmpty {
            return .expiredBrowserSessions(rejectedSources)
        }
        // Full Disk Access first: it is the one fix that unblocks Chrome, Edge, Brave and Firefox.
        for error in lookupErrors {
            if case .fullDiskAccessRequired = error { return error }
        }
        for error in lookupErrors {
            if case .browserKeychainAccessDenied = error { return error }
        }
        if lookupErrors.contains(.safariAccessDenied) {
            return .safariAccessDenied
        }
        if lookupErrors.contains(.accessDenied) {
            return .accessDenied
        }
        if let requestedBrowser {
            return .noSessionKeyFoundInBrowser(requestedBrowser.displayName)
        }
        return .noSessionKeyFound
    }

    private func saveValidatedSessionKey(_ sessionKey: SessionKey) async throws {
        let organizations = try await usageService.fetchOrganizations(sessionKey: sessionKey)
        guard let firstOrg = organizations.first,
              let orgUUID = firstOrg.organizationUUID else {
            throw AppError.organizationNotFound
        }

        try await keychainRepository.save(sessionKey: sessionKey.value, account: "default")

        settings.cachedOrganizationId = orgUUID
        settings.isFirstLaunch = false
        isSetupComplete = true

        await refreshUsage(forceRefresh: true)
        startRefreshLoop()
    }

    func clearSessionKey() async throws {
        try await keychainRepository.delete(account: "default")
        settings.cachedOrganizationId = nil
        settings.isFirstLaunch = true
        isSetupComplete = false
        usageData = nil
        errorMessage = nil
        refreshTask?.cancel()
    }

    // MARK: - Notifications

    func requestNotificationPermissionIfNeeded() async {
        let hasPermission = await notificationService.checkNotificationPermissions()
        if !hasPermission {
            _ = try? await notificationService.requestAuthorization()
        }
    }

    func checkNotificationPermissions() async -> Bool {
        await notificationService.checkNotificationPermissions()
    }

    func sendTestNotification() async throws {
        try await notificationService.sendThresholdNotification(
            percentage: 85.0,
            threshold: .warning,
            resetTime: Date().addingTimeInterval(3600)
        )
    }

    // MARK: - Private

    private func scheduleSettingsSave(previous: AppSettings) {
        settingsSaveTask?.cancel()
        settingsSaveTask = Task {
            try? await settingsRepository.save(settings)
        }

        if previous.refreshInterval != settings.refreshInterval {
            startRefreshLoop()
        }
    }

    private func startRefreshLoop() {
        refreshTask?.cancel()
        guard isSetupComplete else { return }

        let interval = Duration.seconds(Int(settings.refreshInterval))
        refreshTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                try? await self.refreshClock.sleep(for: interval)
                await self.refreshUsage()
            }
        }
    }

    private func startWakeObserver() {
        wakeTask?.cancel()
        wakeTask = Task { [weak self] in
            guard let self else { return }
            for await _ in NSWorkspace.shared.notificationCenter.notifications(named: NSWorkspace.didWakeNotification) {
                await self.refreshUsage(forceRefresh: true)
            }
        }
    }

    // MARK: - Demo Mode

    #if DEBUG
    /// Applies demo state for App Store screenshots.
    /// Skips normal bootstrap and sets state directly.
    func applyDemoState(
        usageData: UsageData?,
        isSetupComplete: Bool,
        errorMessage: String?,
        isLoading: Bool
    ) {
        self.usageData = usageData
        self.isSetupComplete = isSetupComplete
        self.errorMessage = errorMessage
        self.isLoading = isLoading
        self.isReady = true
        self.hasLoadedSettings = true
        // Don't start refresh loop or wake observer in demo mode
    }
    #endif

}
