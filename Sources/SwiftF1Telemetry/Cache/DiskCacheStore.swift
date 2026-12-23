import Foundation

actor DiskCacheStore: CacheStore {
    private let tokens: TokenManager?
    private let directory: URL
    private let fileManager: FileManager
    private let maxSizeInBytes: Int?

    init(
        directory: URL,
        fileManager: FileManager = .default,
        maxSizeInBytes: Int? = nil,
        tokens: TokenManager? = nil
    ) {
        self.tokens = tokens
        self.directory = directory
        self.fileManager = fileManager
        self.maxSizeInBytes = maxSizeInBytes
    }

    func data(for key: CacheKey) async throws -> Data? {
        try await tokens?.checkActive()
        try Task.checkCancellation()
        try ensureDirectoryExists()
        let url = directory.appendingPathComponent(key.filename)
        do {
            // Only adopt a legacy file for the exact key being requested.
            // A directory scan alone cannot establish ownership of an unprefixed hash.
            if !fileManager.fileExists(atPath: url.path) {
                let legacy = directory.appendingPathComponent(key.legacyFilename)
                guard fileManager.fileExists(atPath: legacy.path), try isRegularFile(legacy) else { return nil }
                do {
                    try fileManager.moveItem(at: legacy, to: url)
                } catch {
                    // Another client may already have migrated this entry.
                    guard fileManager.fileExists(atPath: url.path) else { throw error }
                }
            }
            guard try isRegularFile(url) else { return nil }
            return try Data(contentsOf: url)
        } catch {
            throw F1TelemetryError.cacheFailure(description: "Read failed for \(url.path): \(error)")
        }
    }

    func save(_ data: Data, for key: CacheKey) async throws {
        try await tokens?.checkActive()
        try Task.checkCancellation()
        try ensureDirectoryExists()
        let url = directory.appendingPathComponent(key.filename)
        do {
            try data.write(to: url, options: .atomic)
            try enforceSizeLimitIfNeeded()
        } catch {
            throw F1TelemetryError.cacheFailure(description: "Write failed for \(url.path): \(error)")
        }
    }

    func removeAll() async throws {
        do {
            for entry in try entries() {
                try fileManager.removeItem(at: entry.url)
            }
        } catch {
            throw F1TelemetryError.cacheFailure(description: "Clear cache failed: \(error)")
        }
    }

    func totalSizeInBytes() async throws -> Int {
        try entries().reduce(0) { $0 + $1.size }
    }

    private func ensureDirectoryExists() throws {
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw F1TelemetryError.cacheFailure(description: "Create cache directory failed: \(error)")
        }
    }

    private func isRegularFile(_ url: URL) throws -> Bool {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        return values.isRegularFile == true && values.isSymbolicLink == false
    }

    private struct Entry {
        let url: URL
        let date: Date
        let size: Int
    }

    // Clearing, size reporting, and eviction must agree about file ownership.
    private func entries() throws -> [Entry] {
        guard fileManager.fileExists(atPath: directory.path) else { return [] }
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]
        let urls = try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)
        var result: [Entry] = []
        for url in urls where CacheKey.owns(url.lastPathComponent) {
            guard try isRegularFile(url) else { continue }
            let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            result.append(Entry(url: url, date: values.contentModificationDate ?? .distantPast, size: values.fileSize ?? 0))
        }
        return result
    }

    private func enforceSizeLimitIfNeeded() throws {
        guard let maxSizeInBytes else { return }
        let files = try entries()
        var size = files.reduce(0) { $0 + $1.size }
        guard size > maxSizeInBytes else { return }
        for file in files.sorted(by: { $0.date < $1.date }) {
            guard size > maxSizeInBytes else { break }
            try fileManager.removeItem(at: file.url)
            size -= file.size
        }
    }
}
