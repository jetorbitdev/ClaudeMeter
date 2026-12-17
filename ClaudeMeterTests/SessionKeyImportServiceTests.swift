import XCTest
@testable import ClaudeMeter

final class SessionKeyImportServiceTests: XCTestCase {
    private typealias Candidate = SessionKeyImportService.Candidate

    func test_orderedUnique_putsMostRecentlyIssuedSessionFirst() {
        let older = Candidate(value: "sk-ant-old", expires: Date(timeIntervalSince1970: 1_000), source: "Default")
        let newer = Candidate(value: "sk-ant-new", expires: Date(timeIntervalSince1970: 2_000), source: "Work")

        let ordered = SessionKeyImportService.orderedUnique([older, newer])

        XCTAssertEqual(ordered.map(\.value), ["sk-ant-new", "sk-ant-old"])
    }

    func test_orderedUnique_dropsDuplicateKeysKeepingLatestExpiry() {
        let fromPrimaryStore = Candidate(value: "sk-ant-same", expires: Date(timeIntervalSince1970: 1_000), source: "Default")
        let fromNetworkStore = Candidate(value: "sk-ant-same", expires: Date(timeIntervalSince1970: 3_000), source: "Default")
        let other = Candidate(value: "sk-ant-other", expires: Date(timeIntervalSince1970: 2_000), source: "Work")

        let ordered = SessionKeyImportService.orderedUnique([fromPrimaryStore, other, fromNetworkStore])

        XCTAssertEqual(ordered.map(\.value), ["sk-ant-same", "sk-ant-other"])
        XCTAssertEqual(ordered.first?.expires, Date(timeIntervalSince1970: 3_000))
    }

    func test_orderedUnique_keepsDiscoveryOrderForEqualExpiry() {
        let expiry = Date(timeIntervalSince1970: 1_000)
        let first = Candidate(value: "sk-ant-first", expires: expiry, source: "Default")
        let second = Candidate(value: "sk-ant-second", expires: expiry, source: "Profile 1")

        let ordered = SessionKeyImportService.orderedUnique([first, second])

        XCTAssertEqual(ordered.map(\.value), ["sk-ant-first", "sk-ant-second"])
    }

    func test_orderedUnique_ranksSessionCookiesFirst() {
        let persistent = Candidate(value: "sk-ant-persistent", expires: Date(timeIntervalSince1970: 1_000), source: "Default")
        let sessionOnly = Candidate(value: "sk-ant-session", expires: nil, source: "Work")

        let ordered = SessionKeyImportService.orderedUnique([persistent, sessionOnly])

        XCTAssertEqual(ordered.map(\.value), ["sk-ant-session", "sk-ant-persistent"])
    }

    func test_parseProfileNames_readsChromeProfileNamesFromLocalState() throws {
        let localState = """
        {
          "profile": {
            "info_cache": {
              "Default": { "name": "Personal" },
              "Profile 1": { "name": "Work" },
              "Profile 2": { "gaia_name": "No display name" }
            }
          }
        }
        """

        let names = ChromiumProfileNames.parseProfileNames(localStateData: Data(localState.utf8))

        XCTAssertEqual(names, ["Default": "Personal", "Profile 1": "Work"])
    }

    func test_parseProfileNames_returnsEmptyForUnexpectedJSON() {
        XCTAssertEqual(ChromiumProfileNames.parseProfileNames(localStateData: Data("[]".utf8)), [:])
        XCTAssertEqual(ChromiumProfileNames.parseProfileNames(localStateData: Data("not json".utf8)), [:])
    }

    func test_expiredSessionsError_namesWhereTheSessionWasFound() {
        let error = SessionKeyImportError.expiredBrowserSessions(["Google Chrome (Work)"])

        XCTAssertEqual(
            error.errorDescription,
            "Claude rejected the session found in Google Chrome (Work). Sign in to claude.ai again in that browser, then retry."
        )
    }
}
