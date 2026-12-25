import XCTest
@testable import DayDrop

final class OrganizationRecoveryPolicyTests: XCTestCase {
    private let uuid = "11111111-2222-3333-4444-555555555555"

    func testOnlyVerifiablyReplacedOrMissingFoldersAreStale() {
        let folder = ManagedDayFolder(
            dateIdentifier: "2026-08-11",
            relativePath: "Day 2026-08-11",
            directoryIdentity: "v2:\(uuid):10"
        )
        XCTAssertTrue(ManagedFolderRecordPolicy.isStale(folder, recordedPath: .missing))
        XCTAssertTrue(ManagedFolderRecordPolicy.isStale(
            folder, recordedPath: .present(directoryIdentity: "v2:\(uuid):11")))
        XCTAssertFalse(ManagedFolderRecordPolicy.isStale(
            folder, recordedPath: .present(directoryIdentity: "v2:\(uuid):10")))
        XCTAssertFalse(ManagedFolderRecordPolicy.isStale(
            folder, recordedPath: .present(directoryIdentity: nil)))
        XCTAssertFalse(ManagedFolderRecordPolicy.isStale(folder, recordedPath: .unknown))
    }

    func testPendingAndLegacyRecordsAreLeftToMigration() {
        let pending = ManagedDayFolder(
            dateIdentifier: "2026-08-11",
            relativePath: "Day 2026-08-11",
            directoryIdentity: "v2:\(uuid):10",
            pendingRelativePath: "Month 2026-08/Day 2026-08-11",
            pendingDestinationExpectedAbsent: true
        )
        XCTAssertFalse(ManagedFolderRecordPolicy.isStale(pending, recordedPath: .missing))
        let unverified = ManagedDayFolder(dateIdentifier: "2026-08-11", relativePath: "Day 2026-08-11")
        XCTAssertFalse(ManagedFolderRecordPolicy.isStale(unverified, recordedPath: .missing))
        let legacy = ManagedDayFolder(
            dateIdentifier: "2026-08-11", relativePath: "Day 2026-08-11", directoryIdentity: "16777234:10")
        XCTAssertFalse(ManagedFolderRecordPolicy.isStale(
            legacy, recordedPath: .present(directoryIdentity: "v2:\(uuid):10")))
    }

    func testRetriesBackOffAndRecordOnlyChangedFailures() {
        XCTAssertEqual(MoveRetryPolicy.backoff(afterFailures: 1), 2)
        XCTAssertEqual(MoveRetryPolicy.backoff(afterFailures: 5), 32)
        XCTAssertEqual(MoveRetryPolicy.backoff(afterFailures: 10_000), MoveRetryPolicy.maximumBackoff)
        XCTAssertTrue(MoveRetryPolicy.shouldRecord(error: "busy", previouslyRecorded: nil))
        XCTAssertFalse(MoveRetryPolicy.shouldRecord(error: "busy", previouslyRecorded: "busy"))
        XCTAssertTrue(MoveRetryPolicy.shouldRecord(error: "denied", previouslyRecorded: "busy"))
        XCTAssertFalse(MoveRetryPolicy.shouldRecord(error: nil, previouslyRecorded: ""))
    }

    func testMoveGuardLimitFitsTheDescriptorLimit() {
        XCTAssertEqual(ExtractedFolderMoveGuard.maximumEntries(descriptorLimit: 256), 64)
        XCTAssertEqual(ExtractedFolderMoveGuard.maximumEntries(descriptorLimit: 8_192), 2_048)
        XCTAssertEqual(ExtractedFolderMoveGuard.maximumEntries(descriptorLimit: 100), 0)
        let before = ProcessDescriptorLimit.current
        ProcessDescriptorLimit.raise()
        XCTAssertGreaterThanOrEqual(ProcessDescriptorLimit.current, before)
    }
}
