// MARK: - ClaudeUsageResponseTests.swift
// Verifies the Claude usage response maps to overall-weekly + Fable-weekly when a Fable quota is reported.

import XCTest
@testable import AgentLimits

final class ClaudeUsageResponseTests: XCTestCase {
    private func snapshot(_ json: String) throws -> UsageSnapshot {
        let response = try JSONDecoder().decode(ClaudeUsageResponse.self, from: Data(json.utf8))
        return response.toSnapshot(fetchedAt: Date()) { ISO8601DateFormatter().date(from: $0) }
    }

    func testFableQuotaBecomesSecondWindow() throws {
        let result = try snapshot("""
        {"five_hour": null,
         "seven_day": {"utilization": 17.0, "resets_at": "2026-12-17T23:00:00Z"},
         "limits": [
           {"kind": "weekly_all", "percent": 17, "resets_at": "2026-12-17T23:00:00Z", "scope": null},
           {"kind": "weekly_scoped", "percent": 32, "percent_precise": 31.9, "resets_at": "2026-12-17T23:00:00Z",
            "scope": {"model": {"id": null, "display_name": "Fable"}, "surface": null}}
         ]}
        """)
        XCTAssertEqual(result.primaryWindow?.usedPercent, 17)
        XCTAssertEqual(result.primaryWindow?.label, "All")
        XCTAssertEqual(result.secondaryWindow?.usedPercent, 31.9)
        XCTAssertEqual(result.secondaryWindow?.label, "Fable")
    }

    func testWithoutFableKeepsFiveHourAndWeekly() throws {
        let result = try snapshot("""
        {"five_hour": {"utilization": 40.0, "resets_at": "2026-12-12T10:00:00Z"},
         "seven_day": {"utilization": 17.0, "resets_at": "2026-12-17T23:00:00Z"}}
        """)
        XCTAssertEqual(result.primaryWindow?.usedPercent, 40)
        XCTAssertNil(result.primaryWindow?.label)
        XCTAssertEqual(result.secondaryWindow?.usedPercent, 17)
        XCTAssertNil(result.secondaryWindow?.label)
    }
}
