import Foundation

public struct SecurityScopedBookmarkResolution: Sendable {
    public let url: URL
    public let wasStale: Bool
    public let rebuiltStaleBookmark: Bool

    public init(url: URL, wasStale: Bool, rebuiltStaleBookmark: Bool) {
        self.url = url
        self.wasStale = wasStale
        self.rebuiltStaleBookmark = rebuiltStaleBookmark
    }
}

public enum DownloadsBookmarkError: Error, LocalizedError {
    case noSavedBookmark
    case unableToStartSecurityScopedAccess(URL)

    public var errorDescription: String? {
        switch self {
        case .noSavedBookmark:
            return "No Downloads folder authorization has been saved."
        case .unableToStartSecurityScopedAccess(let url):
            return "Unable to access the authorized folder at \(url.path)."
        }
    }
}

/// Owns one balanced security-scope access. Calling `stop()` more than once is safe.
public final class SecurityScopedFolderAccess: @unchecked Sendable {
    public let url: URL
    public let isSecurityScopeActive: Bool

    private let lock = NSLock()
    private var hasStopped = false

    fileprivate init(url: URL, requireSecurityScope: Bool) throws {
        self.url = url
        let didStart = url.startAccessingSecurityScopedResource()
        self.isSecurityScopeActive = didStart

        if requireSecurityScope && !didStart {
            throw DownloadsBookmarkError.unableToStartSecurityScopedAccess(url)
        }
    }

    public func stop() {
        lock.lock()
        defer { lock.unlock() }

        guard !hasStopped else {
            return
        }
        hasStopped = true

        if isSecurityScopeActive {
            url.stopAccessingSecurityScopedResource()
        }
    }

    deinit {
        stop()
    }
}

/// Seam for the system bookmark calls, which cannot be made stale on demand.
struct SecurityScopedBookmarkOperations {
    var resolve: (Data) throws -> (url: URL, isStale: Bool)
    var make: (URL) throws -> Data
    var startAccess: (URL) -> Bool
    var stopAccess: (URL) -> Void

    static var live: SecurityScopedBookmarkOperations {
        SecurityScopedBookmarkOperations(
            resolve: { bookmark in
                var isStale = false
                let url = try URL(
                    resolvingBookmarkData: bookmark,
                    options: [.withSecurityScope, .withoutUI],
                    relativeTo: nil,
                    bookmarkDataIsStale: &isStale
                )
                return (url, isStale)
            },
            make: { folderURL in
                try folderURL.bookmarkData(
                    options: [.withSecurityScope],
                    includingResourceValuesForKeys: nil,
                    relativeTo: nil
                )
            },
            startAccess: { $0.startAccessingSecurityScopedResource() },
            stopAccess: { $0.stopAccessingSecurityScopedResource() }
        )
    }
}

/// Persists the user-selected Downloads bookmark and rebuilds stale bookmark data
/// from the resolved URL before returning it to the caller.
public final class DownloadsBookmarkStore: @unchecked Sendable {
    public static let defaultBookmarkKey = "DayDrop.DownloadsSecurityScopedBookmark"

    private let defaults: UserDefaults
    private let bookmarkKey: String
    private let operations: SecurityScopedBookmarkOperations
    private let lock = NSLock()

    public convenience init(
        defaults: UserDefaults = .standard,
        bookmarkKey: String = DownloadsBookmarkStore.defaultBookmarkKey
    ) {
        self.init(defaults: defaults, bookmarkKey: bookmarkKey, operations: .live)
    }

    init(
        defaults: UserDefaults,
        bookmarkKey: String = DownloadsBookmarkStore.defaultBookmarkKey,
        operations: SecurityScopedBookmarkOperations
    ) {
        self.defaults = defaults
        self.bookmarkKey = bookmarkKey
        self.operations = operations
    }

    public var hasSavedBookmark: Bool {
        withLock {
            defaults.data(forKey: bookmarkKey) != nil
        }
    }

    public func saveBookmark(for folderURL: URL) throws {
        let bookmark = try operations.make(folderURL)
        withLock {
            defaults.set(bookmark, forKey: bookmarkKey)
        }
    }

    /// Explicit alias used when the user grants access to a replacement folder.
    public func refreshBookmark(for folderURL: URL) throws {
        try saveBookmark(for: folderURL)
    }

    public func clearBookmark() {
        withLock {
            defaults.removeObject(forKey: bookmarkKey)
        }
    }

    /// Resolves the saved URL. By default, stale data is immediately regenerated and
    /// atomically replaced in UserDefaults while the store lock is held. A failed
    /// rebuild keeps the old data: the resolved URL is still usable, and the next
    /// launch can try again.
    public func resolveBookmark(rebuildIfStale: Bool = true) throws -> SecurityScopedBookmarkResolution {
        try withLock {
            guard let bookmark = defaults.data(forKey: bookmarkKey) else {
                throw DownloadsBookmarkError.noSavedBookmark
            }

            let (url, isStale) = try operations.resolve(bookmark)

            var rebuilt = false
            if isStale && rebuildIfStale {
                // A sandboxed app can only create a security-scoped bookmark while
                // it has access to the resource.
                let didStart = operations.startAccess(url)
                defer { if didStart { operations.stopAccess(url) } }
                if let refreshedBookmark = try? operations.make(url) {
                    defaults.set(refreshedBookmark, forKey: bookmarkKey)
                    rebuilt = true
                }
            }

            return SecurityScopedBookmarkResolution(
                url: url,
                wasStale: isStale,
                rebuiltStaleBookmark: rebuilt
            )
        }
    }

    /// Resolves and starts a balanced security scope suitable for retaining while the
    /// monitor is active. Unsandboxed diagnostic callers can set `requireSecurityScope`
    /// to false because macOS may report that no scoped access was needed.
    public func beginAccessingDownloadsFolder(
        rebuildIfStale: Bool = true,
        requireSecurityScope: Bool = true
    ) throws -> SecurityScopedFolderAccess {
        let resolution = try resolveBookmark(rebuildIfStale: rebuildIfStale)
        return try SecurityScopedFolderAccess(
            url: resolution.url,
            requireSecurityScope: requireSecurityScope
        )
    }

    @discardableResult
    private func withLock<T>(_ operation: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try operation()
    }
}

public typealias SecurityScopedBookmarkStore = DownloadsBookmarkStore
