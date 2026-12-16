import CryptoKit
import Darwin
import Foundation
import zlib

enum ProjectArchive {
    enum Failure: LocalizedError {
        case invalid, destination, limit, empty, source
        var errorDescription: String? {
            switch self {
            case .invalid: return String(localized: "Invalid project ZIP or failed integrity check.")
            case .destination: return String(localized: "Choose a new local destination outside the source folder.")
            case .limit: return String(localized: "Archive exceeds 128 MiB or 10,000 files.")
            case .empty: return String(localized: "No eligible project files found.")
            case .source: return String(localized: "Unable to read project files safely.")
            }
        }
    }

    private struct Record: Codable {
        let path: String
        let sha256: String
        let executable: Bool
    }

    private struct Manifest: Codable {
        let format: Int
        let files: [Record]
        let dependencies: [String]
        let skipped: Int
    }

    private static let limit = 128 * 1024 * 1024
    private static let excluded: Set<String> = [
        ".git", ".ssh", ".aws", ".gnupg", ".codex", ".npmrc", ".netrc", ".pypirc", ".ds_store",
        "id_rsa", "id_ed25519", "credentials", "credentials.json", "secrets.json", "auth.json",
        "node_modules", ".build", "deriveddata", "__pycache__", ".venv", "venv", "xcuserdata"
    ]

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func validPath(_ path: String) -> Bool {
        let parts = path.components(separatedBy: "/")
        guard parts.count >= 2, parts.count <= 128, path.utf8.count < 4096,
              !path.contains("\\"), !path.contains(":"), !path.contains("\0"),
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0.lowercased() != ".git" })
        else { return false }
        return parts[0] == "Project" || parts[0] == "GitHistory"
    }

    static func export(_ folder: Folder, to destination: URL, history: Bool) throws -> Int {
        let root = URL(fileURLWithPath: folder.path, isDirectory: true)
        guard LocalFiles.directory(root), root.path != "/", root.path != FileManager.default.homeDirectoryForCurrentUser.path,
              folder.presence == .directory, !folder.evidence.contains(.system) else { throw Failure.source }
        guard LocalFiles.directory(destination.deletingLastPathComponent()),
              !LocalFiles.within(destination.standardizedFileURL.path, root.path),
              LocalFiles.statAt(destination.path) == nil else { throw Failure.destination }
        var zip = StoredZIP()
        var records = [Record]()
        var skipped = 0
        func collect(_ directory: URL, prefix: String) throws {
            for file in try LocalFiles.children(directory) {
                try Task.checkCancellation()
                let name = file.lastPathComponent
                let lower = name.lowercased()
                let path = prefix + "/" + name
                if prefix == "GitHistory" && !["HEAD", "refs", "objects", "packed-refs", "shallow"].contains(name) {
                    skipped += 1
                    continue
                }
                guard !excluded.contains(lower), !lower.hasPrefix(".env"), !lower.hasPrefix("id_"),
                      !lower.hasSuffix(".sqlite-wal"), !lower.hasSuffix(".sqlite-shm"),
                      !lower.hasSuffix(".db-wal"), !lower.hasSuffix(".db-shm"),
                      !["pem", "key", "p12", "pfx", "mobileprovision", "sqlite", "db", "keychain-db"].contains(file.pathExtension.lowercased()),
                      path != "GitHistory/objects/info/alternates",
                      LocalFiles.safe(file) else { skipped += 1; continue }
                guard validPath(path), let info = LocalFiles.statAt(file.path) else { throw Failure.source }
                if info.st_mode & S_IFMT == S_IFDIR {
                    try collect(file, prefix: path)
                } else if info.st_mode & S_IFMT == S_IFREG {
                    guard records.count < 10_000, info.st_size <= limit - zip.bytes.count else { throw Failure.limit }
                    let data = try LocalFiles.read(file, limit: limit - zip.bytes.count)
                    guard data.count == info.st_size else { throw Failure.source }
                    zip.add(path, data)
                    records.append(Record(path: path, sha256: digest(data), executable: info.st_mode & 0o111 != 0))
                } else { skipped += 1 }
            }
        }
        do {
            try collect(root, prefix: "Project")
            guard !records.isEmpty else { throw Failure.empty }
            if history {
                let git = root.appendingPathComponent(".git")
                guard folder.git == .checkout, LocalFiles.directory(git),
                      LocalFiles.directory(git.appendingPathComponent("objects")) else { throw Failure.source }
                try collect(git, prefix: "GitHistory")
            }
        } catch is ScanIssue { throw Failure.source }
        let manifest = Manifest(format: 1, files: records, dependencies: folder.dependencies, skipped: skipped)
        zip.add("manifest.json", try JSONEncoder().encode(manifest))
        zip.finish()
        guard zip.bytes.count <= limit else { throw Failure.limit }
        try Task.checkCancellation()
        let stage = destination.deletingLastPathComponent().appendingPathComponent(".cpm-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: stage) }
        let output = stage.appendingPathComponent("project.zip")
        try zip.bytes.write(to: output, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: output.path)
        try Task.checkCancellation()
        guard renamex_np(output.path, destination.path, UInt32(RENAME_EXCL)) == 0 else { throw Failure.destination }
        return skipped
    }

    static func restore(_ archive: URL, to destination: URL) throws {
        let fm = FileManager.default
        let parent = destination.deletingLastPathComponent()
        guard LocalFiles.directory(parent), LocalFiles.statAt(destination.path) == nil else { throw Failure.destination }
        let bytes: Data
        do { bytes = try LocalFiles.read(archive, limit: limit) }
        catch ScanIssue.oversized { throw Failure.limit }
        catch { throw Failure.invalid }
        let entries = try StoredZIP.verify(bytes)
        guard let metadata = entries.last, metadata.0 == "manifest.json",
              let manifest = try? JSONDecoder().decode(Manifest.self, from: metadata.1),
              manifest.format == 1, !manifest.files.isEmpty, manifest.files.count == entries.count - 1,
              manifest.files.contains(where: { $0.path.hasPrefix("Project/") }) else { throw Failure.invalid }
        var seen = Set<String>()
        for (record, entry) in zip(manifest.files, entries) {
            try Task.checkCancellation()
            guard validPath(record.path), seen.insert(record.path).inserted,
                  record.path == entry.0, digest(entry.1) == record.sha256 else { throw Failure.invalid }
        }
        // Publish only a fully verified tree, using an exclusive rename on the same volume.
        let stage = parent.appendingPathComponent(".cpm-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: stage) }
        for (index, entry) in entries.enumerated() {
            try Task.checkCancellation()
            let url = stage.appendingPathComponent(entry.0, isDirectory: false)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try entry.1.write(to: url, options: .withoutOverwriting)
            if index < manifest.files.count && manifest.files[index].executable {
                try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
            }
        }
        try Task.checkCancellation()
        guard renamex_np(stage.path, destination.path, UInt32(RENAME_EXCL)) == 0 else { throw Failure.destination }
    }
}

// A bounded ZIP32 subset with UTF-8 names, stored entries and no links or extra fields.
private struct StoredZIP {
    var bytes = Data()
    private var directory = Data()
    private var count: UInt16 = 0

    mutating func add(_ path: String, _ data: Data) {
        let name = Data(path.utf8)
        let crc = data.withUnsafeBytes { crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt(data.count)) }
        var header = Data()
        for value: UInt16 in [20, 0x800, 0, 0, 33] { header.put(value) }
        header.put(UInt32(crc))
        header.put(UInt32(data.count))
        header.put(UInt32(data.count))
        header.put(UInt16(name.count))
        header.put(UInt16(0))
        directory.put(UInt32(0x02014b50))
        directory.put(UInt16(20))
        directory.append(header)
        directory.append(Data(count: 10))
        directory.put(UInt32(bytes.count))
        directory.append(name)
        bytes.put(UInt32(0x04034b50))
        bytes.append(header)
        bytes.append(name)
        bytes.append(data)
        count += 1
    }

    mutating func finish() {
        let offset = UInt32(bytes.count)
        bytes.append(directory)
        bytes.put(UInt32(0x06054b50))
        bytes.put(UInt32(0))
        bytes.put(count)
        bytes.put(count)
        bytes.put(UInt32(directory.count))
        bytes.put(offset)
        bytes.put(UInt16(0))
    }

    static func verify(_ data: Data) throws -> [(String, Data)] {
        var entries = [(String, Data)]()
        var canonical = StoredZIP()
        var offset = 0
        // Reconstructing the exact format also checks CRCs, offsets and the central directory.
        while offset + 30 <= data.count {
            try Task.checkCancellation()
            func number(_ start: Int, _ length: Int) -> Int {
                data[(offset + start)..<(offset + start + length)].reversed().reduce(0) { ($0 << 8) | Int($1) }
            }
            if number(0, 4) != 0x04034b50 { break }
            let start = offset + 30
            let body = start + number(26, 2)
            let end = body + number(18, 4)
            guard entries.count < 10_001, body - start < 4096, end <= data.count,
                  let path = String(data: data[start..<body], encoding: .utf8) else { throw ProjectArchive.Failure.invalid }
            let payload = data.subdata(in: body..<end)
            canonical.add(path, payload)
            entries.append((path, payload))
            offset = end
        }
        canonical.finish()
        guard canonical.bytes == data else { throw ProjectArchive.Failure.invalid }
        return entries
    }
}

private extension Data {
    mutating func put<T: FixedWidthInteger>(_ value: T) {
        var little = value.littleEndian
        Swift.withUnsafeBytes(of: &little) { append(contentsOf: $0) }
    }
}
