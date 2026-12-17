import Foundation
@testable import ClaudeMeter

actor SessionKeyImportServiceStub: SessionKeyImportServiceProtocol {
    let browsers: [SessionImportBrowser]
    let resultsByBrowserID: [String: Result<[ImportedSessionKey], Error>]
    private(set) var searchedBrowserIDs: [String] = []

    init(
        browsers: [SessionImportBrowser],
        resultsByBrowserID: [String: Result<[ImportedSessionKey], Error>]
    ) {
        self.browsers = browsers
        self.resultsByBrowserID = resultsByBrowserID
    }

    /// One browser holding a single imported key, or failing with an error.
    init(result: Result<ImportedSessionKey, Error>) {
        let chrome = SessionImportBrowser(id: "chrome", displayName: "Google Chrome")
        self.init(browsers: [chrome], resultsByBrowserID: [chrome.id: result.map { [$0] }])
    }

    func availableBrowsers() async -> [SessionImportBrowser] {
        browsers
    }

    func sessionKeyCandidates(in browser: SessionImportBrowser) async throws -> [ImportedSessionKey] {
        searchedBrowserIDs.append(browser.id)
        switch resultsByBrowserID[browser.id] {
        case .success(let keys)?:
            return keys
        case .failure(let error)?:
            throw error
        case nil:
            throw SessionKeyImportError.noSessionKeyFoundInBrowser(browser.displayName)
        }
    }
}
