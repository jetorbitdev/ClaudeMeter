import Foundation
import os
import SweetCookieKit

/// Reads cookie stores and records; `BrowserCookieClient` in the app, a fake in tests.
protocol BrowserCookieReading: Sendable {
    func stores(for browser: Browser) -> [BrowserCookieStore]
    func records(matching query: BrowserCookieQuery, in store: BrowserCookieStore) throws -> [BrowserCookieRecord]
    /// True when the browser keeps data on this Mac that macOS privacy protection
    /// (Full Disk Access) stops ClaudeMeter from listing, so `stores(for:)` comes back empty.
    func isBlockedByPrivacyProtection(_ browser: Browser) -> Bool
}

extension BrowserCookieClient: BrowserCookieReading {
    func records(matching query: BrowserCookieQuery, in store: BrowserCookieStore) throws -> [BrowserCookieRecord] {
        try records(matching: query, in: store, logger: nil)
    }

    func isBlockedByPrivacyProtection(_ browser: Browser) -> Bool {
        BrowserDataProtection
            .dataRoots(for: browser, homeDirectories: configuration.homeDirectories)
            .contains(where: BrowserDataProtection.isBlocked)
    }
}

/// Detects browser data folders that exist but that macOS will not let ClaudeMeter list.
///
/// Recent macOS releases protect the data of Chrome, Edge, Brave and Firefox like Safari's:
/// without Full Disk Access the folder can be seen but not opened, and SweetCookieKit
/// silently reports no cookie stores.
enum BrowserDataProtection {
    static func dataRoots(for browser: Browser, homeDirectories: [URL]) -> [URL] {
        if browser.usesChromiumProfileStore {
            return ChromiumProfileLocator.roots(for: [browser], homeDirectories: homeDirectories).map(\.url)
        }
        if browser == .firefox {
            return homeDirectories.map {
                $0.appendingPathComponent("Library/Application Support/Firefox/Profiles", isDirectory: true)
            }
        }
        return []
    }

    static func isBlocked(_ directory: URL) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            return false
        }
        do {
            _ = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            return false
        } catch {
            return isPermissionError(error as NSError)
        }
    }

    static func isPermissionError(_ error: NSError) -> Bool {
        if error.domain == NSCocoaErrorDomain, error.code == NSFileReadNoPermissionError {
            return true
        }
        if error.domain == NSPOSIXErrorDomain, error.code == Int(EPERM) || error.code == Int(EACCES) {
            return true
        }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
            return isPermissionError(underlying)
        }
        return false
    }
}

/// Imports Claude session keys from local browser cookies.
actor SessionKeyImportService: SessionKeyImportServiceProtocol {
    private static let logger = Logger(subsystem: "com.claudemeter", category: "SessionKeyImportService")
    private static let sessionCookieName = "sessionKey"

    /// Browsers first, then the Claude desktop app, which keeps its own claude.ai session.
    static let defaultImportOrder: [Browser] = Browser.defaultImportOrder + [.claudeDesktop]

    private let cookieReader: BrowserCookieReading
    private let browserImportOrder: [Browser]
    private let now: @Sendable () -> Date

    init(
        cookieReader: BrowserCookieReading = BrowserCookieClient(),
        browserImportOrder: [Browser] = SessionKeyImportService.defaultImportOrder,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.cookieReader = cookieReader
        self.browserImportOrder = browserImportOrder
        self.now = now
    }

    func availableBrowsers() async -> [SessionImportBrowser] {
        // Browsers macOS blocks stay listed: choosing one explains how to grant access,
        // where hiding it left people wondering why Chrome was missing.
        browserImportOrder
            .filter { !cookieReader.stores(for: $0).isEmpty || cookieReader.isBlockedByPrivacyProtection($0) }
            .map { SessionImportBrowser(id: $0.rawValue, displayName: $0.importDisplayName) }
    }

    func sessionKeyCandidates(in importBrowser: SessionImportBrowser) async throws -> [ImportedSessionKey] {
        guard let browser = Browser(rawValue: importBrowser.id) else {
            throw SessionKeyImportError.noSessionKeyFoundInBrowser(importBrowser.displayName)
        }

        let stores = cookieReader.stores(for: browser)
        guard !stores.isEmpty else {
            if cookieReader.isBlockedByPrivacyProtection(browser) {
                throw SessionKeyImportError.fullDiskAccessRequired(browser.importDisplayName)
            }
            throw SessionKeyImportError.noSessionKeyFoundInBrowser(browser.importDisplayName)
        }

        let query = BrowserCookieQuery(
            domains: ["claude.ai"],
            domainMatch: .suffix,
            includeExpired: false,
            referenceDate: now()
        )
        var profileNames = ChromiumProfileNames()
        var candidates: [Candidate] = []
        var sawAccessDenied = false

        // Read each profile on its own: one broken or locked profile must not hide the others.
        for store in stores {
            let records: [BrowserCookieRecord]
            do {
                records = try cookieReader.records(matching: query, in: store)
            } catch let error as BrowserCookieError {
                Self.logger.debug("Cookie read failed for \(store.label, privacy: .public): \(error.localizedDescription, privacy: .public)")
                if case .accessDenied = error {
                    // Keychain key and Full Disk Access are browser-wide; asking per profile
                    // would only repeat the macOS prompt the user just declined.
                    sawAccessDenied = true
                    break
                }
                continue
            } catch {
                Self.logger.debug("Cookie read failed for \(store.label, privacy: .public): \(error.localizedDescription, privacy: .public)")
                continue
            }

            let source = profileNames.sourceDescription(for: store)
            for record in records where record.name == Self.sessionCookieName {
                guard let sessionKey = try? SessionKey(record.value) else {
                    Self.logger.debug("Ignoring malformed sessionKey cookie in \(store.label, privacy: .public)")
                    continue
                }
                candidates.append(Candidate(value: sessionKey.value, expires: record.expires, source: source))
            }
        }

        let ordered = Self.orderedUnique(candidates)
        if !ordered.isEmpty {
            return ordered.map { ImportedSessionKey(value: $0.value, sourceDescription: $0.source) }
        }

        if sawAccessDenied {
            if browser == .safari {
                throw SessionKeyImportError.safariAccessDenied
            }
            if browser.usesKeychainForCookieDecryption {
                throw SessionKeyImportError.browserKeychainAccessDenied(browser.importDisplayName)
            }
            throw SessionKeyImportError.accessDenied
        }
        throw SessionKeyImportError.noSessionKeyFoundInBrowser(browser.importDisplayName)
    }

    // MARK: - Ordering

    struct Candidate: Equatable {
        let value: String
        let expires: Date?
        let source: String
    }

    /// Drops duplicate keys and puts the longest-lived first: claude.ai sets the expiry
    /// at sign-in, so the latest expiry is the most recently issued session.
    static func orderedUnique(_ candidates: [Candidate]) -> [Candidate] {
        var bestByValue: [String: (index: Int, candidate: Candidate)] = [:]
        for (index, candidate) in candidates.enumerated() {
            if let existing = bestByValue[candidate.value],
               expiryRank(existing.candidate.expires) >= expiryRank(candidate.expires) {
                continue
            }
            let firstIndex = bestByValue[candidate.value]?.index ?? index
            bestByValue[candidate.value] = (firstIndex, candidate)
        }

        return bestByValue.values
            .sorted { lhs, rhs in
                let lhsRank = expiryRank(lhs.candidate.expires)
                let rhsRank = expiryRank(rhs.candidate.expires)
                if lhsRank != rhsRank {
                    return lhsRank > rhsRank
                }
                return lhs.index < rhs.index
            }
            .map(\.candidate)
    }

    /// Session cookies (no expiry) live as long as the browser is open, so rank them first.
    private static func expiryRank(_ date: Date?) -> Date {
        date ?? .distantFuture
    }
}

// MARK: - Chromium profile names

/// Maps Chromium profile folders ("Profile 1") to the names shown in the browser ("Work").
struct ChromiumProfileNames {
    private var namesByRoot: [String: [String: String]] = [:]

    mutating func sourceDescription(for store: BrowserCookieStore) -> String {
        let browserName = store.browser.importDisplayName
        guard store.browser.usesChromiumProfileStore else {
            return store.label
        }
        if store.browser == .claudeDesktop {
            return browserName
        }

        let profileDirectory = URL(fileURLWithPath: store.profile.id)
        let folderName = store.profile.name
        let root = profileDirectory.deletingLastPathComponent().path
        let names = namesByRoot[root] ?? Self.loadProfileNames(root: root)
        namesByRoot[root] = names

        guard let displayName = names[folderName], !displayName.isEmpty, displayName != folderName else {
            return "\(browserName) (\(folderName))"
        }
        return "\(browserName) (\(displayName))"
    }

    static func loadProfileNames(root: String) -> [String: String] {
        let localState = URL(fileURLWithPath: root).appendingPathComponent("Local State")
        guard let data = try? Data(contentsOf: localState) else { return [:] }
        return parseProfileNames(localStateData: data)
    }

    static func parseProfileNames(localStateData data: Data) -> [String: String] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let profile = json["profile"] as? [String: Any],
              let infoCache = profile["info_cache"] as? [String: Any] else {
            return [:]
        }

        var names: [String: String] = [:]
        for (folder, info) in infoCache {
            if let info = info as? [String: Any], let name = info["name"] as? String {
                names[folder] = name
            }
        }
        return names
    }
}

// MARK: - Browser helpers

extension Browser {
    /// Name used in ClaudeMeter UI; "Google Chrome" matches how people find the app.
    var importDisplayName: String {
        switch self {
        case .chrome: return "Google Chrome"
        case .chromeBeta: return "Google Chrome Beta"
        case .chromeCanary: return "Google Chrome Canary"
        case .chromeDev: return "Google Chrome Dev"
        case .claudeDesktop: return "Claude Desktop"
        default: return displayName
        }
    }

    /// Chromium browsers (and the Electron Claude app) encrypt cookies with a Keychain key.
    var usesKeychainForCookieDecryption: Bool {
        usesChromiumProfileStore
    }
}
