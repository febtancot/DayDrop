import Darwin
import Foundation

struct DownloadFileSnapshot: Equatable, Sendable {
    let fileSystemIdentity: String
    let relativePath: String
    let fileName: String
    let size: UInt64?
    let creationDate: Date?
    let modificationDate: Date?
    let fileCategory: HistoryFileCategory
    let isPackage: Bool
}

struct DownloadsFileScan: Equatable, Sendable {
    let snapshots: [DownloadFileSnapshot]
    /// Items that exist but could not be read, relative to the scanned root. For
    /// a directory, nothing below it is known either.
    let unscannedPaths: Set<String>
}

enum DownloadsFileScannerError: Error, LocalizedError {
    case unableToEnumerate(URL)
    case incompleteScan(URL, String)

    var errorDescription: String? {
        switch self {
        case .unableToEnumerate(let url):
            return "无法递归扫描下载目录：\(url.path)"
        case .incompleteScan(let url, let message):
            return "下载目录扫描未完成（\(url.path)）：\(message)"
        }
    }
}

/// Builds a read-only inventory of every file below the authorized Downloads root.
/// Packages are indexed as one item, and symbolic links are never followed.
/// Unreadable items are reported instead of aborting the scan; only a failure of
/// the root itself, or one that cannot be located below it, is fatal.
struct DownloadsFileScanner {
    private let fileManager: FileManager

    init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
    }

    func scan(in rootURL: URL) throws -> DownloadsFileScan {
        let root = rootURL.standardizedFileURL
        let keys: [URLResourceKey] = [
            .isDirectoryKey,
            .isPackageKey,
            .isRegularFileKey,
            .isSymbolicLinkKey,
            .fileSizeKey,
            .creationDateKey,
            .contentModificationDateKey
        ]
        var unscannedPaths: Set<String> = []
        var fatalFailure: (URL, String)?

        /// Returns false when the failure cannot be confined to one item.
        func recordFailure(at url: URL, _ message: String) -> Bool {
            if url.standardizedFileURL != root {
                // Browser temporary files routinely vanish during a scan. That is
                // an ordinary deletion, not an incomplete result.
                if Self.isMissing(url) { return true }
                if let relativePath = Self.relativePath(of: url, below: root) {
                    unscannedPaths.insert(relativePath)
                    return true
                }
            }
            fatalFailure = (url, message)
            return false
        }

        guard let enumerator = fileManager.enumerator(
            at: root,
            includingPropertiesForKeys: keys,
            options: [.skipsPackageDescendants],
            errorHandler: { url, error in
                recordFailure(at: url, error.localizedDescription)
            }
        ) else {
            throw DownloadsFileScannerError.unableToEnumerate(root)
        }

        var results: [DownloadFileSnapshot] = []
        for case let url as URL in enumerator {
            let values: URLResourceValues
            do {
                values = try url.resourceValues(forKeys: Set(keys))
            } catch {
                guard recordFailure(at: url, error.localizedDescription) else { break }
                continue
            }

            if values.isSymbolicLink == true {
                if values.isDirectory == true {
                    enumerator.skipDescendants()
                }
                continue
            }

            let isPackage = values.isPackage == true
            if values.isDirectory == true && !isPackage {
                continue
            }
            guard values.isRegularFile == true || isPackage else {
                continue
            }
            guard let identity = FileSystemIdentity.itemIdentifier(at: url),
                  let relativePath = Self.relativePath(of: url, below: root)
            else {
                guard recordFailure(at: url, "无法验证文件身份或相对路径。") else { break }
                continue
            }

            let fileSize = values.fileSize.flatMap { $0 >= 0 ? UInt64($0) : nil }
            results.append(DownloadFileSnapshot(
                fileSystemIdentity: identity,
                relativePath: relativePath,
                fileName: url.lastPathComponent,
                size: fileSize,
                creationDate: values.creationDate,
                modificationDate: values.contentModificationDate,
                fileCategory: FileTypeClassifier.category(forFileName: url.lastPathComponent),
                isPackage: isPackage
            ))
        }

        if let (url, message) = fatalFailure {
            throw DownloadsFileScannerError.incompleteScan(url, message)
        }

        return DownloadsFileScan(
            snapshots: results.sorted {
                $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending
            },
            unscannedPaths: unscannedPaths
        )
    }

    private static func isMissing(_ url: URL) -> Bool {
        var status = stat()
        return lstat(url.path, &status) != 0 && (errno == ENOENT || errno == ENOTDIR)
    }

    private static func relativePath(of itemURL: URL, below rootURL: URL) -> String? {
        let rootComponents = rootURL.standardizedFileURL.pathComponents
        let itemComponents = itemURL.standardizedFileURL.pathComponents
        guard itemComponents.count > rootComponents.count,
              itemComponents.starts(with: rootComponents)
        else {
            return nil
        }
        let relative = itemComponents.dropFirst(rootComponents.count).joined(separator: "/")
        return ManagedDayFolder.isValidRelativePath(relative) ? relative : nil
    }
}
