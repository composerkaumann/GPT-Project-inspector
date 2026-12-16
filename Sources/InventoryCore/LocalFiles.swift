import CryptoKit
import Foundation
import Darwin

enum ScanIssue: Error { case unsafe, unreadable, changing, oversized, schema, truncated }

/// Gate every metadata read. Provider paths and offline placeholders stay as path references.
enum LocalFiles {
    static let fm = FileManager.default
    static func statAt(_ path: String) -> stat? {
        var info = stat()
        return lstat(path, &info) == 0 ? info : nil
    }
    static func within(_ path: String, _ root: String) -> Bool {
        path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }
    static func safe(_ url: URL, allowVolume: Bool = false) -> Bool {
        let path = url.path
        guard path.hasPrefix("/"), !path.split(separator: "/").contains(".."),
              (allowVolume || !within(path, "/Volumes")), !within(path, "/Network"), !within(path, "/net"),
              !path.contains("/Library/CloudStorage/"), !path.hasSuffix("/Library/CloudStorage"),
              !path.contains("/Library/Mobile Documents/"), !path.hasSuffix("/Library/Mobile Documents")
        else { return false }
        var prefix = ""
        for part in path.split(separator: "/") {
            prefix += "/" + part
            guard let info = statAt(prefix) else { return errno == ENOENT }
            if info.st_mode & S_IFMT == S_IFLNK {
                // Darwin exposes these system paths through root-owned aliases.
                let aliases = ["/var": "private/var", "/tmp": "private/tmp", "/etc": "private/etc"]
                guard let target = aliases[prefix], info.st_uid == 0,
                      (try? fm.destinationOfSymbolicLink(atPath: prefix)) == target else { return false }
            }
            if info.st_flags & UInt32(SF_DATALESS) != 0 { return false }
        }
        return true
    }

    static func directory(_ u: URL) -> Bool {
        safe(u) && statAt(u.path).map { $0.st_mode & S_IFMT == S_IFDIR } == true
    }

    static func children(_ url: URL) throws -> [URL] {
        guard directory(url) else { throw ScanIssue.unreadable }
        return try fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    static func read(_ url: URL, limit: Int, firstLine: Bool = false) throws -> Data {
        guard safe(url) else { throw ScanIssue.unsafe }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw ScanIssue.unreadable }
        let f = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw ScanIssue.unsafe }
        guard firstLine || info.st_size <= limit else { throw ScanIssue.oversized }
        var data = Data()
        while data.count <= limit {
            guard let chunk = try f.read(upToCount: min(8192, limit + 1 - data.count)), !chunk.isEmpty else { break }
            if firstLine, let end = chunk.firstIndex(of: 10) {
                data.append(chunk[..<end]); break
            }
            data.append(chunk)
        }
        guard data.count <= limit else { throw ScanIssue.oversized }
        return data
    }

    static func shortText(_ url: URL) -> String? {
        guard let bytes = try? read(url, limit: 8192) else { return nil }
        return String(data: bytes, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func presence(_ url: URL, roots: [URL]) -> Presence {
        guard roots.contains(where: { within(url.path, $0.path) }) else { return .uninspected }
        guard safe(url.deletingLastPathComponent()) else { return .uninspected }
        guard let info = statAt(url.path) else { return errno == ENOENT ? .missing : .unknown }
        if info.st_mode & S_IFMT == S_IFLNK { return .link }
        guard safe(url) else { return .uninspected }
        return info.st_mode & S_IFMT == S_IFDIR ? .directory : .unknown
    }

    static func measure(_ root: URL, usage: inout DiskUsage, remaining: inout Int, cancelled: () -> Bool, folderLimit: Int = 25_000) -> (Int64?, Bool) {
        guard remaining > 0, directory(root), let device = statAt(root.path)?.st_dev else { return (nil, true) }
        var bytes: Int64 = 0, count = 0, partial = false
        var stack = [(root, "")]
        while let (dir, prefix) = stack.popLast() {
            if cancelled() || count >= folderLimit || remaining <= 0 { return (bytes, true) }
            guard let names = try? children(dir) else { partial = true; continue }
            for item in names {
                if count >= folderLimit || remaining <= 0 { return (bytes, true) }
                count += 1; remaining -= 1
                guard let s = statAt(item.path) else { partial = true; continue }
                guard s.st_dev == device, s.st_flags & UInt32(SF_DATALESS) == 0 else { partial = true; continue }
                switch s.st_mode & S_IFMT {
                case S_IFREG:
                    bytes += s.st_size
                    usage.record(prefix + item.lastPathComponent, bytes: s.st_size, allocated: s.st_blocks * 512,
                                 modified: Date(timeIntervalSince1970: Double(s.st_mtimespec.tv_sec)))
                case S_IFDIR: if safe(item) { stack.append((item, prefix + item.lastPathComponent + "/")) } else { partial = true }
                default: break
                }
            }
        }
        return (bytes, partial)
    }

    static func relative(_ reference: String, to base: URL) -> URL {
        URL(fileURLWithPath: reference, relativeTo: base.appendingPathComponent("", isDirectory: true)).standardizedFileURL
    }

    /// Verify Git marker layout, commondir and the reverse registration. No Git process or hooks.
    static func inspectGit(_ url: URL, allowed: [URL], row: inout Folder) -> [String] {
        func permitted(_ u: URL) -> Bool { allowed.contains { within(u.path, $0.path) } && safe(u) }
        let marker = url.appendingPathComponent(".git")
        guard let s = statAt(marker.path) else { row.git = errno == ENOENT ? .absent : .unknown; return [] }
        row.git = .unresolved
        var admin = marker
        let standalone = s.st_mode & S_IFMT == S_IFDIR
        if !standalone {
            guard let line = shortText(marker), line.hasPrefix("gitdir: ") else { return [] }
            admin = relative(String(line.dropFirst(8)), to: url)
            row.gitReference = admin.path
        }
        guard permitted(admin), let head = shortText(admin.appendingPathComponent("HEAD")) else { return [] }
        let commonFile = admin.appendingPathComponent("commondir")
        var common = admin
        if statAt(commonFile.path) != nil {
            guard let value = shortText(commonFile) else { return [] }
            common = relative(value, to: admin)
            guard permitted(common),
                  let reverse = shortText(admin.appendingPathComponent("gitdir")),
                  relative(reverse, to: admin).path == marker.path else { return [] }
        }
        guard directory(common.appendingPathComponent("objects")), directory(common.appendingPathComponent("refs")) else { return [] }
        if head.hasPrefix("ref: refs/heads/") { row.branch = String(head.dropFirst(16)) }
        else if [40,64].contains(head.count), head.allSatisfy(\.isHexDigit) { row.branch = "Detached HEAD" }
        else { return [] }
        row.gitCommon = common.path
        row.git = common.path != admin.path ? .linked : (standalone ? .checkout : .separate)
        guard row.git != .linked else { return [] }
        let worktrees = common.appendingPathComponent("worktrees")
        return ((try? children(worktrees)) ?? []).compactMap { entry in
            guard let target = shortText(entry.appendingPathComponent("gitdir")) else { return nil }
            let path = relative(target, to: entry)
            return path.lastPathComponent == ".git" ? path.deletingLastPathComponent().path : nil
        }
    }
}


extension LocalFiles {
    // Mach-O 64-bit headers are little endian on both Macs. Fat headers use network order.
    static func binarySlices(_ url: URL) -> Set<String> {
        guard safe(url) else { return [] }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return [] }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              let data = try? handle.read(upToCount: 4096), data.count >= 8 else { return [] }
        func word(_ offset: Int) -> UInt32 {
            data[offset..<(offset + 4)].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        }
        func cpu(_ type: UInt32) -> String {
            switch type {
            case 0x0100000c: return "arm64"
            case 0x01000007: return "x86_64"
            default: return "?"
            }
        }
        let magic = word(0)
        if magic == 0xcffaedfe, data.count >= 32 { return [cpu(word(4).byteSwapped)] }
        guard magic == 0xcafebabe || magic == 0xcafebabf else { return [] }
        let stride = magic == 0xcafebabe ? 20 : 32
        let count = Int(word(4))
        guard count > 0, count <= (data.count - 8) / stride else { return [] }
        return Set((0..<count).map { cpu(word(8 + $0 * stride)) })
    }
}

struct DuplicateReport {
    struct Snapshot: Identifiable {
        let id: String
        var files = [String: SHA256.Digest]()
        var latest: Date?
        var incomplete = false
        var skipped = 0

        var inactive: Bool {
            guard !incomplete, let latest else { return false }
            return latest.timeIntervalSinceNow < -180 * 86400
        }
    }

    struct Comparison: Identifiable {
        let id = UUID()
        let left: String
        let right: String
        let changed: [String]
        let leftOnly: [String]
        let rightOnly: [String]
        let identical: Bool
        let possibleVersion: Bool
    }

    struct Copies: Identifiable {
        let id: SHA256.Digest
        let paths: [String]
        let redundantBytes: Int64
    }

    var projects = [Snapshot]()
    var comparisons = [Comparison]()
    var duplicates = [Copies]()
    var redundantBytes: Int64 { duplicates.reduce(0) { $0 + $1.redundantBytes } }

    private struct Identity: Hashable {
        let device: dev_t
        let inode: ino_t
    }

    static func analyze(_ roots: [String]) throws -> DuplicateReport {
        var report = DuplicateReport()
        var remaining = 50_000
        var identities = Set<Identity>()
        var groups = [SHA256.Digest: [(String, Int64)]]()
        let paths = Set(roots).sorted()
        guard paths.count <= 20 else { throw ScanIssue.oversized }
        for root in paths {
            var snapshot = Snapshot(id: root)
            var pending = [(URL(fileURLWithPath: root, isDirectory: true), "")]
            while let (directory, prefix) = pending.popLast() {
                try Task.checkCancellation()
                guard remaining > 0, let entries = try? LocalFiles.children(directory) else {
                    snapshot.incomplete = true
                    continue
                }
                for file in entries {
                    try Task.checkCancellation()
                    guard remaining > 0 else { snapshot.incomplete = true; break }
                    remaining -= 1
                    guard ProjectArchive.eligible(file), !["build", "dist", "target", "Pods", ".swiftpm"].contains(file.lastPathComponent)
                    else { snapshot.skipped += 1; continue }
                    guard let info = LocalFiles.statAt(file.path), LocalFiles.safe(file) else {
                        snapshot.incomplete = true
                        continue
                    }
                    let relative = prefix + file.lastPathComponent
                    if info.st_mode & S_IFMT == S_IFDIR {
                        pending.append((file, relative + "/"))
                        continue
                    }
                    guard info.st_mode & S_IFMT == S_IFREG else { snapshot.incomplete = true; continue }
                    let hash: SHA256.Digest
                    do { hash = try fingerprint(file, expected: info) }
                    catch is CancellationError { throw CancellationError() }
                    catch { snapshot.incomplete = true; continue }
                    snapshot.files[relative] = hash
                    let date = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec))
                    snapshot.latest = max(date, snapshot.latest ?? date)
                    // Nested roots and hard links can expose the same physical file repeatedly.
                    if info.st_size > 0, identities.insert(Identity(device: info.st_dev, inode: info.st_ino)).inserted {
                        groups[hash, default: []].append((file.path, info.st_size))
                    }
                }
            }
            report.projects.append(snapshot)
        }
        for (hash, files) in groups where files.count > 1 {
            report.duplicates.append(Copies(id: hash, paths: files.map(\.0).sorted(),
                                            redundantBytes: files[0].1 * Int64(files.count - 1)))
        }
        report.duplicates.sort { $0.redundantBytes > $1.redundantBytes }
        for (index, a) in report.projects.enumerated() where !a.incomplete && !a.files.isEmpty {
            for b in report.projects.dropFirst(index + 1) where !b.incomplete && !b.files.isEmpty {
                try Task.checkCancellation()
                guard !LocalFiles.within(a.id, b.id), !LocalFiles.within(b.id, a.id) else { continue }
                let common = Set(a.files.keys).intersection(b.files.keys)
                let changed = common.filter { a.files[$0] != b.files[$0] }
                let total = a.files.count + b.files.count - common.count
                let same = common.count - changed.count
                let identical = same == total
                let related = !identical && same > 0 && common.count * 2 >= total
                guard identical || related || paths.count == 2 else { continue }
                report.comparisons.append(Comparison(left: a.id, right: b.id, changed: changed.sorted(),
                    leftOnly: Set(a.files.keys).subtracting(common).sorted(),
                    rightOnly: Set(b.files.keys).subtracting(common).sorted(),
                    identical: identical, possibleVersion: related))
            }
        }
        return report
    }

    static func fingerprint(_ file: URL, expected: stat) throws -> SHA256.Digest {
        let fd = open(file.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw ScanIssue.unreadable }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        func unchanged() -> Bool {
            var current = stat()
            return fstat(fd, &current) == 0 && current.st_mode & S_IFMT == S_IFREG &&
                current.st_dev == expected.st_dev && current.st_ino == expected.st_ino &&
                current.st_size == expected.st_size && current.st_mtimespec.tv_sec == expected.st_mtimespec.tv_sec &&
                current.st_mtimespec.tv_nsec == expected.st_mtimespec.tv_nsec
        }
        guard unchanged() else { throw ScanIssue.changing }
        var hash = SHA256()
        var count: Int64 = 0
        while let data = try handle.read(upToCount: 1_048_576), !data.isEmpty {
            try Task.checkCancellation()
            count += Int64(data.count)
            guard count <= expected.st_size else { throw ScanIssue.changing }
            hash.update(data: data)
        }
        guard unchanged(), count == expected.st_size else { throw ScanIssue.changing }
        return hash.finalize()
    }
}

struct DiskUsage {
    struct File: Identifiable {
        let id: String
        let bytes: Int64
        var tracked: Bool?
    }

    struct Artifact: Identifiable {
        let id: String
        var bytes: Int64 = 0
        var latest: Date
    }
    var artifacts = [String: Artifact]()
    var derivedData = false
    var files = [File]()
    var allocated: Int64 = 0
    var git: Int64 = 0
    var packs: Int64 = 0
    var lfs: Int64 = 0
    var count = 0
    var directories = [String: Int64]()
    var indexChecked = false

    mutating func record(_ path: String, bytes: Int64, allocated: Int64, modified: Date) {
        let parts = path.split(separator: "/")
        let names: Set<String> = ["build", "builds", ".build", "dist", "target", "release", "releases", "debug", "deriveddata"]
        let packages = [".app", ".xcarchive", ".dsym", ".xcresult", ".framework", ".pkg", ".dmg", ".ipa", ".zip"]
        var group: String?
        if derivedData { group = parts.first.map(String.init) }
        else if !path.hasPrefix(".git/") {
            for (i, part) in parts.enumerated() {
                let lower = part.lowercased()
                if packages.contains(where: { lower.hasSuffix($0) }) {
                    group = parts[...i].joined(separator: "/")
                    break
                }
                if names.contains(lower) && i + 1 < parts.count {
                    group = parts[...i].joined(separator: "/")
                }
            }
        }
        if let group {
            var item = artifacts[group] ?? Artifact(id: group, latest: modified)
            item.bytes += bytes
            item.latest = max(item.latest, modified)
            artifacts[group] = item
        }
        count += 1
        self.allocated += allocated
        if let slash = path.firstIndex(of: "/") { directories[String(path[..<slash]), default: 0] += bytes }
        if path.hasPrefix(".git/") {
            git += bytes
            if path.hasPrefix(".git/objects/pack/") { packs += bytes }
            if path.hasPrefix(".git/lfs/") { lfs += bytes }
        }
        files.append(File(id: path, bytes: bytes))
    }

    mutating func finish(_ folder: Folder) {
        files.sort { $0.bytes == $1.bytes ? $0.id < $1.id : $0.bytes > $1.bytes }
        files = Array(files.prefix(100))
        guard folder.git == .checkout || folder.git == .linked || folder.git == .separate else { return }
        let admin = folder.gitReference.isEmpty ? folder.path + "/.git" : folder.gitReference
        let index = URL(fileURLWithPath: admin).appendingPathComponent("index")
        guard let data = try? LocalFiles.read(index, limit: 32 * 1024 * 1024),
              let paths = Self.indexPaths(data) else { return }
        indexChecked = true
        for i in files.indices where !files[i].id.hasPrefix(".git/") {
            files[i].tracked = paths.contains(files[i].id)
        }
    }

    // Standard SHA-1 Git indexes v2/v3 use big-endian fields and 8-byte entry alignment.
    static func indexPaths(_ data: Data) -> Set<String>? {
        guard data.count >= 32, data.prefix(4) == Data("DIRC".utf8),
              Data(Insecure.SHA1.hash(data: data.dropLast(20))) == data.suffix(20) else { return nil }
        func number(_ start: Int, _ length: Int) -> Int {
            data[start..<(start + length)].reduce(0) { ($0 << 8) | Int($1) }
        }
        let version = number(4, 4)
        guard version == 2 || version == 3 else { return nil }
        let end = data.count - 20
        var offset = 12
        var paths = Set<String>()
        for _ in 0..<number(8, 4) {
            guard offset + 62 < end else { return nil }
            let flags = number(offset + 60, 2)
            let start = offset + (flags & 0x4000 == 0 ? 62 : 64)
            guard start < end, let zero = data[start..<end].firstIndex(of: 0),
                  let path = String(data: data[start..<zero], encoding: .utf8), !path.isEmpty else { return nil }
            paths.insert(path)
            offset += ((zero - offset + 8) / 8) * 8
        }
        while offset < end {
            guard offset + 8 <= end, (65...90).contains(data[offset]) else { return nil }
            offset += 8 + number(offset + 4, 4)
        }
        return offset == end ? paths : nil
    }
}
