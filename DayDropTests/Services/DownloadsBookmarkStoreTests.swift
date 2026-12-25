import Foundation
import XCTest
@testable import DayDrop

final class DownloadsBookmarkStoreTests: XCTestCase {
    func testBookmarkPersistsAndResolvesUsingIsolatedDefaultsSuite() throws {
        let suiteName = "DayDropTests.Bookmark.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Unable to create isolated UserDefaults suite.")
        }
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DayDropBookmarkTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }

        let writer = DownloadsBookmarkStore(defaults: defaults)
        XCTAssertFalse(writer.hasSavedBookmark)
        try writer.saveBookmark(for: directory)
        XCTAssertTrue(writer.hasSavedBookmark)

        let reader = DownloadsBookmarkStore(defaults: defaults)
        let resolution = try reader.resolveBookmark()
        XCTAssertEqual(
            resolution.url.resolvingSymlinksInPath().standardizedFileURL,
            directory.resolvingSymlinksInPath().standardizedFileURL
        )
        XCTAssertFalse(resolution.wasStale)
        XCTAssertFalse(resolution.rebuiltStaleBookmark)

        reader.clearBookmark()
        XCTAssertFalse(writer.hasSavedBookmark)
        XCTAssertThrowsError(try reader.resolveBookmark()) { error in
            guard case DownloadsBookmarkError.noSavedBookmark = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
    }

    func testStaleBookmarkIsRebuiltInsideScopedAccessAndFailureIsNotFatal() throws {
        let suiteName = "DayDropTests.Bookmark.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let folder = FileManager.default.temporaryDirectory
        let key = DownloadsBookmarkStore.defaultBookmarkKey
        var activeScopes = 0
        var canMake = true
        let store = DownloadsBookmarkStore(defaults: defaults, operations: .init(
            resolve: { _ in (folder, true) },
            make: { _ in
                guard canMake, activeScopes == 1 else { throw CocoaError(.fileReadNoPermission) }
                return Data("new".utf8)
            },
            startAccess: { _ in activeScopes += 1; return true },
            stopAccess: { _ in activeScopes -= 1 }
        ))

        defaults.set(Data("old".utf8), forKey: key)
        XCTAssertTrue(try store.resolveBookmark().rebuiltStaleBookmark)
        XCTAssertEqual(defaults.data(forKey: key), Data("new".utf8))
        XCTAssertEqual(activeScopes, 0)

        canMake = false
        defaults.set(Data("old".utf8), forKey: key)
        let resolution = try store.resolveBookmark()
        XCTAssertEqual(resolution.url, folder)
        XCTAssertTrue(resolution.wasStale)
        XCTAssertFalse(resolution.rebuiltStaleBookmark)
        XCTAssertEqual(defaults.data(forKey: key), Data("old".utf8))
        XCTAssertEqual(activeScopes, 0)
    }
}
