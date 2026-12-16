import Foundation
import ZIPFoundation

/// Keeps a private, disk-backed ZIP alive until the response finishes or is discarded.
final class ScanDocumentArchive: Sendable {
    private static let queue = DispatchQueue(label: "scannerserver.document-archive", qos: .utility)
    private let directory: URL
    let url: URL

    private init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        url = directory.appendingPathComponent("scans.zip")
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    static func create(from files: [ScanDocumentCollection.DownloadFile]) async throws -> ScanDocumentArchive {
        // ZIPFoundation performs synchronous I/O. Keep it off the service's executors.
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result {
                    let result = try ScanDocumentArchive()
                    let archive = try Archive(url: result.url, accessMode: .create)
                    for file in files {
                        try archive.addEntry(with: file.name, fileURL: file.url, compressionMethod: .none)
                    }
                    return result
                })
            }
        }
    }
}
