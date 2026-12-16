import CryptoKit
import Darwin
import Foundation
import zlib

enum ProjectArchive {
    enum Failure: LocalizedError {
        case invalid, destination, limit, empty, source
        var errorDescription: String? {
            switch self {
            case .invalid: return String(localized: "Invalid project transfer or failed integrity check.")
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

    static func eligible(_ file: URL) -> Bool {
        let lower = file.lastPathComponent.lowercased()
        return !excluded.contains(lower) && !lower.hasPrefix(".env") && !lower.hasPrefix("id_") &&
            !lower.hasSuffix(".sqlite-wal") && !lower.hasSuffix(".sqlite-shm") &&
            !lower.hasSuffix(".db-wal") && !lower.hasSuffix(".db-shm") &&
            !["pem", "key", "p12", "pfx", "mobileprovision", "sqlite", "db", "keychain-db"].contains(file.pathExtension.lowercased())
    }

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
                let path = prefix + "/" + name
                if prefix == "GitHistory" && !["HEAD", "refs", "objects", "packed-refs", "shallow"].contains(name) {
                    skipped += 1
                    continue
                }
                guard eligible(file),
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

// Directory transfers stream file contents, so the ZIP32 size limit does not apply.
enum MigrationBundle {
    struct Entry: Codable {
        let path: String
        let hash: String
        let executable: Bool
    }

    struct Manifest: Codable {
        let version: Int
        let machine: String
        let tools: [String]
        var missingTools: [String] { tools.filter { LocalFiles.toolPath($0) == nil } }
        var files: [Entry] = []
        var skipped = 0
    }

    static var machine: String {
        var arm: Int32 = 0
        var size = MemoryLayout.size(ofValue: arm)
        sysctlbyname("hw.optional.arm64", &arm, &size, nil, 0)
        return (arm == 1 ? "arm64" : "x86_64") + " · " + ProcessInfo.processInfo.operatingSystemVersionString
    }

    private static let fm = FileManager.default
    private typealias Failure = ProjectArchive.Failure

    private static func checkLocation(_ url: URL) throws {
        guard LocalFiles.safe(url, allowVolume: true),
              try url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true else {
            throw Failure.destination
        }
    }

    private static func publish(_ destination: URL, write: (URL) throws -> Void) throws {
        let parent = destination.deletingLastPathComponent()
        try checkLocation(parent)
        guard LocalFiles.statAt(destination.path) == nil else { throw Failure.destination }
        let stage = parent.appendingPathComponent(".cpm-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: stage) }
        try write(stage)
        try Task.checkCancellation()
        guard renamex_np(stage.path, destination.path, UInt32(RENAME_EXCL)) == 0 else { throw Failure.destination }
    }

    private static func copy(_ source: URL, to target: URL, executable: Bool) throws -> String {
        guard LocalFiles.safe(source, allowVolume: true) else { throw Failure.source }
        let input = open(source.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard input >= 0 else { throw Failure.source }
        let reader = FileHandle(fileDescriptor: input, closeOnDealloc: true)
        defer { try? reader.close() }
        var info = stat()
        guard fstat(input, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw Failure.source }
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        let output = open(target.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, executable ? 0o700 : 0o600)
        guard output >= 0 else { throw Failure.destination }
        let writer = FileHandle(fileDescriptor: output, closeOnDealloc: true)
        var hash = SHA256()
        var total: Int64 = 0
        while let data = try reader.read(upToCount: 1024 * 1024), !data.isEmpty {
            try Task.checkCancellation()
            total += Int64(data.count)
            guard total <= info.st_size else { throw Failure.source }
            hash.update(data: data)
            try writer.write(contentsOf: data)
        }
        try writer.close()
        var after = stat()
        guard total == info.st_size, fstat(input, &after) == 0, after.st_size == total,
              after.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec,
              after.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec else { throw Failure.source }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func export(_ folders: [Folder], extras: Set<String>, chats: [ArchivedChat] = [], to destination: URL) throws -> Manifest {
        let tools = Set(folders.flatMap(\.toolPaths).map { URL(fileURLWithPath: $0).lastPathComponent })
        var manifest = Manifest(version: 1, machine: machine, tools: tools.sorted())
        let allowed = Set(folders.flatMap { folder in
            folder.externalReferences.filter { !folder.uncheckedReferences.contains($0) && !folder.missingReferences.contains($0) }
        })
        guard !folders.isEmpty, extras.isSubset(of: allowed) else { throw Failure.source }
        try publish(destination) { stage in
            func visit(_ url: URL, path: String) throws {
                try Task.checkCancellation()
                guard url.path != stage.path, ProjectArchive.validPath(path) else { throw Failure.source }
                guard LocalFiles.safe(url), ProjectArchive.eligible(url) else { manifest.skipped += 1; return }
                guard let info = LocalFiles.statAt(url.path) else { throw Failure.source }
                if info.st_mode & S_IFMT == S_IFDIR {
                    for child in try LocalFiles.children(url) {
                        try visit(child, path: path + "/" + child.lastPathComponent)
                    }
                } else if info.st_mode & S_IFMT == S_IFREG {
                    let executable = info.st_mode & 0o111 != 0
                    let hash = try copy(url, to: stage.appendingPathComponent(path), executable: executable)
                    manifest.files.append(Entry(path: path, hash: hash, executable: executable))
                } else { manifest.skipped += 1 }
            }
            let projects = folders.map(\.path).sorted()
            for (index, path) in (projects + extras.sorted()).enumerated() {
                let url = URL(fileURLWithPath: path)
                let broad = ["/", fm.homeDirectoryForCurrentUser.path, "/Users", "/System", "/Library", "/private"]
                guard !broad.contains(path), !LocalFiles.within(destination.path, path),
                      LocalFiles.safe(url), ProjectArchive.eligible(url) else { throw Failure.source }
                let group = index < projects.count ? "Projects" : "External"
                let before = manifest.files.count
                try visit(url, path: "Project/\(group)/\(index + 1)-\(url.lastPathComponent)")
                guard manifest.files.count > before else { throw Failure.empty }
            }
            for (index, chat) in chats.enumerated() {
                try Task.checkCancellation()
                let path = "Project/Conversations/\(index + 1).md"
                let data = Data(chat.markdown.utf8)
                let file = stage.appendingPathComponent(path)
                try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: file, options: .withoutOverwriting)
                let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                manifest.files.append(Entry(path: path, hash: hash, executable: false))
            }
            let data = try JSONEncoder().encode(manifest)
            guard data.count <= 64 * 1024 * 1024 else { throw Failure.invalid }
            try data.write(to: stage.appendingPathComponent("migration.json"), options: .withoutOverwriting)
        }
        return manifest
    }

    static func inspect(_ bundle: URL) throws -> Manifest {
        try checkLocation(bundle)
        let file = bundle.appendingPathComponent("migration.json")
        guard LocalFiles.safe(file, allowVolume: true), let info = LocalFiles.statAt(file.path),
              info.st_mode & S_IFMT == S_IFREG, info.st_size <= 64 * 1024 * 1024 else { throw Failure.invalid }
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: file))
        guard manifest.version == 1, !manifest.files.isEmpty, manifest.tools.count <= 8 else { throw Failure.invalid }
        return manifest
    }

    static func restore(_ bundle: URL, to destination: URL) throws {
        let manifest = try inspect(bundle)
        guard !LocalFiles.within(destination.path, bundle.path) else { throw Failure.destination }
        try publish(destination) { stage in
            for file in manifest.files {
                guard ProjectArchive.validPath(file.path),
                      file.path.hasPrefix("Project/Projects/") || file.path.hasPrefix("Project/External/") ||
                      (file.path.hasPrefix("Project/Conversations/") && file.path.hasSuffix(".md") && !file.executable) else {
                    throw Failure.invalid
                }
                let hash = try copy(bundle.appendingPathComponent(file.path), to: stage.appendingPathComponent(file.path),
                                    executable: file.executable)
                guard hash == file.hash else { throw Failure.invalid }
            }
        }
    }
}

// Each version has an independent manifest. Unchanged content shares one SHA-256 object.
extension MigrationBundle {
    struct Version: Identifiable {
        let id: URL
        let date: Date
        let bytes: Int64
    }

    static func history(_ store: URL) throws -> [Version] {
        try checkLocation(store)
        let urls = try fm.contentsOfDirectory(at: store, includingPropertiesForKeys: nil)
        return urls.compactMap { url in
            guard url.lastPathComponent.hasPrefix("snapshot-"), url.pathExtension == "json",
                  LocalFiles.safe(url, allowVolume: true), let info = LocalFiles.statAt(url.path),
                  info.st_mode & S_IFMT == S_IFREG else { return nil }
            return Version(id: url, date: Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec)), bytes: info.st_size)
        }.sorted { $0.date > $1.date }
    }

    static func storageBytes(_ store: URL, versions: [Version]) throws -> Int64 {
        try checkLocation(store)
        let objects = store.appendingPathComponent("objects")
        var total = versions.reduce(Int64(0)) { $0 + $1.bytes }
        guard LocalFiles.statAt(objects.path) != nil else { return total }
        try checkLocation(objects)
        for url in try fm.contentsOfDirectory(at: objects, includingPropertiesForKeys: nil) {
            guard let info = LocalFiles.statAt(url.path), info.st_mode & S_IFMT == S_IFREG else { continue }
            total += info.st_size
        }
        return total
    }

    static func backup(_ folders: [Folder], store: URL) throws -> Int {
        guard !folders.isEmpty else { throw Failure.empty }
        try checkLocation(store)
        let objects = store.appendingPathComponent("objects")
        guard LocalFiles.safe(objects, allowVolume: true) else { throw Failure.destination }
        var manifest = Manifest(version: 1, machine: machine, tools: [])
        var added = 0
        for (index, folder) in folders.sorted(by: { $0.path < $1.path }).enumerated() {
            let root = URL(fileURLWithPath: folder.path, isDirectory: true)
            guard folder.presence == .directory, !folder.evidence.contains(.system),
                  LocalFiles.directory(root), !LocalFiles.within(store.path, root.path),
                  !["/", "/Users", "/System", "/Library", "/private", fm.homeDirectoryForCurrentUser.path].contains(root.path)
            else { throw Failure.source }
            let previous = manifest.files.count
            var pending = [(root, "Project/Projects/\(index + 1)-\(root.lastPathComponent)")]
            while let (dir, prefix) = pending.popLast() {
                for file in try LocalFiles.children(dir) {
                    try Task.checkCancellation()
                    let path = prefix + "/" + file.lastPathComponent
                    guard ProjectArchive.eligible(file), LocalFiles.safe(file) else { manifest.skipped += 1; continue }
                    guard ProjectArchive.validPath(path) else { throw Failure.source }
                    guard let info = LocalFiles.statAt(file.path) else { throw Failure.source }
                    if info.st_mode & S_IFMT == S_IFDIR {
                        guard LocalFiles.statAt(store.path).map({ $0.st_dev != info.st_dev || $0.st_ino != info.st_ino }) == true else { throw Failure.destination }
                        pending.append((file, path))
                        continue
                    }
                    guard info.st_mode & S_IFMT == S_IFREG else { manifest.skipped += 1; continue }
                    let hash = try checksum(file, info)
                    let object = objects.appendingPathComponent(hash)
                    guard LocalFiles.safe(object, allowVolume: true) else { throw Failure.destination }
                    if let existing = LocalFiles.statAt(object.path) {
                        guard existing.st_mode & S_IFMT == S_IFREG, try checksum(object, existing) == hash else { throw Failure.invalid }
                    } else {
                        let temp = objects.appendingPathComponent(".tmp-" + UUID().uuidString)
                        defer { try? fm.removeItem(at: temp) }
                        guard try copy(file, to: temp, executable: false) == hash,
                              renamex_np(temp.path, object.path, UInt32(RENAME_EXCL)) == 0 else { throw Failure.source }
                        added += 1
                    }
                    manifest.files.append(Entry(path: path, hash: hash, executable: info.st_mode & 0o111 != 0))
                }
            }
            guard manifest.files.count > previous else { throw Failure.empty }
        }
        let data = try JSONEncoder().encode(manifest)
        guard data.count <= 64 * 1024 * 1024 else { throw Failure.limit }
        try Task.checkCancellation()
        let temp = store.appendingPathComponent(".snapshot-" + UUID().uuidString)
        defer { try? fm.removeItem(at: temp) }
        try data.write(to: temp, options: .withoutOverwriting)
        let target = store.appendingPathComponent("snapshot-" + UUID().uuidString + ".json")
        guard renamex_np(temp.path, target.path, UInt32(RENAME_EXCL)) == 0 else { throw Failure.destination }
        return added
    }

    private static func checksum(_ file: URL, _ info: stat) throws -> String {
        try DuplicateReport.fingerprint(file, expected: info).map { String(format: "%02x", $0) }.joined()
    }

    static func verifyVersion(_ version: URL, restoreTo destination: URL? = nil) throws {
        let store = version.deletingLastPathComponent()
        try checkLocation(store)
        guard LocalFiles.safe(version, allowVolume: true), let info = LocalFiles.statAt(version.path),
              info.st_mode & S_IFMT == S_IFREG, info.st_size <= 64 * 1024 * 1024 else { throw Failure.invalid }
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: version))
        guard manifest.version == 1, !manifest.files.isEmpty else { throw Failure.invalid }
        func process(_ stage: URL?) throws {
            var seen = Set<String>()
            for entry in manifest.files {
                try Task.checkCancellation()
                guard ProjectArchive.validPath(entry.path), entry.path.hasPrefix("Project/Projects/"),
                      seen.insert(entry.path).inserted, entry.hash.count == 64, entry.hash.allSatisfy(\.isHexDigit) else { throw Failure.invalid }
                let object = store.appendingPathComponent("objects/" + entry.hash)
                guard LocalFiles.safe(object, allowVolume: true), let info = LocalFiles.statAt(object.path),
                      info.st_mode & S_IFMT == S_IFREG else { throw Failure.invalid }
                if let stage {
                    guard try copy(object, to: stage.appendingPathComponent(entry.path), executable: entry.executable) == entry.hash else { throw Failure.invalid }
                } else if try checksum(object, info) != entry.hash { throw Failure.invalid }
            }
        }
        if let destination { try publish(destination) { try process($0) } }
        else { try process(nil) }
    }
}
