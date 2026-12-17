//
//  UsageServiceStub.swift
//  ClaudeMeterTests
//
//  Created by Edd on 2026-01-09.
//

import Foundation
@testable import ClaudeMeter

actor UsageServiceStub: UsageServiceProtocol {
    let fetchUsageResult: Result<UsageData, Error>
    let isSessionKeyValid: Bool
    let organizations: [Organization]
    /// When set, only these key values validate; otherwise `isSessionKeyValid` applies to every key.
    let validSessionKeyValues: Set<String>?

    init(
        fetchUsageResult: Result<UsageData, Error>,
        organizations: [Organization] = [],
        isSessionKeyValid: Bool = true,
        validSessionKeyValues: Set<String>? = nil
    ) {
        self.fetchUsageResult = fetchUsageResult
        self.organizations = organizations
        self.isSessionKeyValid = isSessionKeyValid
        self.validSessionKeyValues = validSessionKeyValues
    }

    func fetchUsage(forceRefresh: Bool) async throws -> UsageData {
        switch fetchUsageResult {
        case .success(let data):
            return data
        case .failure(let error):
            throw error
        }
    }

    func fetchOrganizations() async throws -> [Organization] {
        organizations
    }

    func fetchOrganizations(sessionKey: SessionKey) async throws -> [Organization] {
        organizations
    }

    func validateSessionKey(_ sessionKey: SessionKey) async throws -> Bool {
        validSessionKeyValues?.contains(sessionKey.value) ?? isSessionKeyValid
    }
}
