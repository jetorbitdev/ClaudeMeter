import Foundation

/// A browser on this Mac with cookie stores ClaudeMeter can read, or that macOS blocks until
/// ClaudeMeter has Full Disk Access.
struct SessionImportBrowser: Equatable, Hashable, Identifiable, Sendable {
    /// Stable identifier (the SweetCookieKit `Browser` raw value, e.g. `chrome`).
    let id: String
    let displayName: String
}

/// Browser import result for a Claude session key.
struct ImportedSessionKey: Equatable, Sendable {
    let value: String
    let sourceDescription: String
}

/// Errors that can occur while importing a session key from browser cookies.
enum SessionKeyImportError: LocalizedError, Equatable {
    case noSessionKeyFound
    case noSessionKeyFoundInBrowser(String)
    case accessDenied
    case safariAccessDenied
    /// macOS privacy protection hides the browser's data until ClaudeMeter has Full Disk Access.
    case fullDiskAccessRequired(String)
    case browserKeychainAccessDenied(String)
    /// Sessions were found but Claude rejected all of them (signed out or expired).
    case expiredBrowserSessions([String])

    var errorDescription: String? {
        switch self {
        case .noSessionKeyFound:
            return "No Claude browser session found. Sign in to claude.ai and try again."
        case .noSessionKeyFoundInBrowser(let browserName):
            return "No Claude session found in \(browserName). Open claude.ai in \(browserName), sign in, then try again."
        case .accessDenied:
            return "ClaudeMeter could not access browser cookies. Allow the macOS prompt or paste your session."
        case .safariAccessDenied:
            return "Safari needs Full Disk Access to import cookies. Turn on ClaudeMeter in Full Disk Access, or paste your session."
        case .fullDiskAccessRequired(let browserName):
            return "macOS is blocking access to \(browserName) data. Turn on ClaudeMeter in Full Disk Access, reopen ClaudeMeter, then retry."
        case .browserKeychainAccessDenied(let browserName):
            return "Allow \(browserName) Safe Storage in Keychain, or paste your session."
        case .expiredBrowserSessions(let sources):
            let list = sources.prefix(3).joined(separator: ", ")
            return "Claude rejected the session found in \(list). Sign in to claude.ai again in that browser, then retry."
        }
    }

    var offersFullDiskAccessSettings: Bool {
        switch self {
        case .safariAccessDenied, .fullDiskAccessRequired:
            return true
        default:
            return false
        }
    }
}

/// Protocol for importing Claude session keys from local browser data.
protocol SessionKeyImportServiceProtocol: Actor {
    /// Browsers with cookie stores (readable, or blocked until Full Disk Access is granted),
    /// in the order an automatic import tries them.
    func availableBrowsers() async -> [SessionImportBrowser]

    /// All distinct Claude session keys stored by one browser, most recently issued first.
    ///
    /// Each profile is read on its own, so one unreadable profile does not hide the others.
    /// Throws a `SessionKeyImportError` when the browser holds no usable session.
    func sessionKeyCandidates(in browser: SessionImportBrowser) async throws -> [ImportedSessionKey]
}
