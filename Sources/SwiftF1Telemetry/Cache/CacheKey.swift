import Crypto
import Foundation

struct CacheKey: Sendable, Hashable {
    let year: Int
    let meeting: String
    let session: String
    let dataset: String
    let version: String

    init(session: SessionRef, dataset: String, version: String = "v2") {
        self.year = session.year
        self.meeting = session.meeting
        self.session = session.sessionType.rawValue
        self.dataset = dataset
        self.version = version
    }

    init(yearIndex year: Int, version: String = "v2") {
        self.year = year
        self.meeting = ""
        self.session = ""
        self.dataset = "index"
        self.version = version
    }

    private static let prefix = "swiftf1-"

    var filename: String { Self.prefix + legacyFilename }

    static func owns(_ filename: String) -> Bool {
        guard filename.hasPrefix(prefix), filename.hasSuffix(".json") else { return false }
        let digest = filename.dropFirst(prefix.count).dropLast(5)
        return digest.utf8.count == 40 && digest.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    var legacyFilename: String {
        let raw = "\(version)|\(year)|\(meeting.lowercased())|\(session)|\(dataset)"
        let digest = Insecure.SHA1.hash(data: Data(raw.utf8))
        return digest.map { String(format: "%02x", $0) }.joined() + ".json"
    }
}
