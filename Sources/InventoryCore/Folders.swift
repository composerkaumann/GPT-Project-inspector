import CryptoKit
import Darwin
import Foundation

extension Discovery {
    func directories() {
        result.record(roots.codex.path, .system)
        let managed = roots.codex.appendingPathComponent(".chatgpt-projects")
        for name in ["sessions","archived_sessions","sqlite","attachments","generated_images","worktrees",
                     "project-chatgpt-provisioning","project-chatgpt-pairing","project-metadata-locks"] {
            let url = roots.codex.appendingPathComponent(name)
            if LocalFiles.directory(url) { result.record(url.path, .system) }
        }
        for url in children(managed, optional: true) where LocalFiles.directory(url) && !url.lastPathComponent.hasPrefix(".") {
            result.record(url.path, .managed)
        }
        for host in children(roots.codex.appendingPathComponent("worktrees"), optional: true) where LocalFiles.directory(host) {
            if LocalFiles.statAt(host.appendingPathComponent(".git").path) != nil { result.record(host.path, .managed) }
            else {
                for url in children(host) where LocalFiles.directory(url) { result.record(url.path, .managed) }
            }
        }
        let supportNames = ["ChatGPT","Codex","com.openai.chat","com.openai.codex","OpenAI/Codex","Codex Migration Backups"]
        // List the parent once so permission failures do not masquerade as an empty installation.
        let supportNamesPresent = Set(children(roots.support).map(\.lastPathComponent))
        for name in supportNames where supportNamesPresent.contains(String(name.split(separator: "/")[0])) {
            let url = roots.support.appendingPathComponent(name)
            if LocalFiles.directory(url) { result.record(url.path, .system) }
        }
        let documentNames = Set(children(roots.documents).map(\.lastPathComponent))
        for name in ["Codex","ChatGPT"] where documentNames.contains(name) {
            let parent = roots.documents.appendingPathComponent(name)
            for entry in children(parent) where LocalFiles.directory(entry) && !entry.lastPathComponent.hasPrefix(".") {
                if name == "Codex" && entry.lastPathComponent.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil {
                    for task in children(entry) where LocalFiles.directory(task) && !task.lastPathComponent.hasPrefix(".") {
                        result.record(task.path, .task)
                    }
                } else { result.record(entry.path, .collection) }
            }
        }
        for root in roots.additional {
            result.record(root.path, .extra)
            guard LocalFiles.directory(root) else { continue }
            discoverProjects(in: root)
        }
    }

    private func discoverProjects(in root: URL) {
        let markers: [String: Evidence] = [
            "Package.swift": .swiftPackage, "package.json": .node, "Cargo.toml": .rust,
            "pyproject.toml": .python, "requirements.txt": .python, "setup.py": .python,
            "Dockerfile": .docker, "compose.yaml": .docker, "compose.yml": .docker,
            "docker-compose.yaml": .docker, "docker-compose.yml": .docker
        ]
        let excluded: Set<String> = ["node_modules", "Pods", "DerivedData", "venv",
                                     "__pycache__", "target", "build", "dist", "Carthage"]
        var queue = [root]
        var index = 0
        var remaining = 50_000
        // Scan sibling folders before descending into large subtrees.
        while index < queue.count {
            if cancelled() { return }
            let folder = queue[index]
            index += 1
            for entry in children(folder) {
                if cancelled() { return }
                guard remaining > 0 else {
                    result.notice("Project discovery limited to 50,000 entries.", root.path)
                    return
                }
                remaining -= 1
                let name = entry.lastPathComponent
                if name == ".git" {
                    result.record(folder.path, .marker)
                    continue
                }
                guard !name.hasPrefix("."), !excluded.contains(name),
                      LocalFiles.safe(entry), let info = LocalFiles.statAt(entry.path) else { continue }
                if info.st_mode & S_IFMT == S_IFREG, let marker = markers[name] {
                    result.record(folder.path, marker)
                } else if info.st_mode & S_IFMT == S_IFDIR {
                    switch entry.pathExtension {
                    case "xcodeproj", "xcworkspace": result.record(folder.path, .xcode)
                    case "app", "framework", "bundle", "xcarchive": continue
                    default: queue.append(entry)
                    }
                }
            }
        }
    }

    func inspect() {
        let allowed = [roots.codex, roots.documents, roots.support] + roots.additional
        var visited = Set<String>()
        var queue = Array(result.folders.keys.sorted().reversed())
        while let key = queue.popLast() {
            if cancelled() { return }
            guard visited.insert(key).inserted, var row = result.folders[key] else { continue }
            let u = URL(fileURLWithPath: key)
            row.presence = LocalFiles.presence(u, roots: allowed)
            if row.presence == .directory && !row.evidence.contains(.system) {
                inspectDependencies(in: u, allowed: allowed, row: &row)
                let linked = LocalFiles.inspectGit(u, allowed: allowed, row: &row)
                inspectEnvironment(in: u, row: &row)
                for path in linked {
                    result.record(path, .worktree)
                    if !visited.contains(path) { queue.append(path) }
                }
            }
            result.folders[key] = row
        }
        let known = result.folders.values.filter { !$0.sessions.isEmpty || !$0.projects.isEmpty }.map(\.path)
        for key in Array(result.folders.keys) where result.folders[key]!.candidate {
            if known.contains(where: { LocalFiles.within($0, key) || LocalFiles.within(key, $0) }) {
                result.folders[key]?.evidence.insert(.overlap)
            }
        }
        guard roots.measure else { return }
        var budget = 300_000
        // Measure specific folders first. Parent totals overlap and must never be summed.
        let sorted = result.folders.keys.sorted { a,b in
            let asys = result.folders[a]!.evidence.contains(.system), bsys = result.folders[b]!.evidence.contains(.system)
            if asys != bsys { return !asys }
            return a.count == b.count ? a < b : a.count > b.count
        }
        let broad = ["/", FileManager.default.homeDirectoryForCurrentUser.path, roots.documents.path, roots.support.path]
        for key in sorted where result.folders[key]?.presence == .directory {
            if cancelled() { return }
            if broad.contains(key) { result.folders[key]?.partial = true; continue }
            var usage = DiskUsage()
            let (bytes, partial) = LocalFiles.measure(URL(fileURLWithPath: key), usage: &usage, remaining: &budget, cancelled: cancelled)
            if let folder = result.folders[key] { usage.finish(folder) }
            result.folders[key]?.usage = usage
            result.folders[key]?.bytes = bytes
            result.folders[key]?.partial = partial
        }
        if let xcode = roots.xcodeStorage {
            for name in ["DerivedData", "Archives"] {
                let parent = xcode.appendingPathComponent(name)
                guard LocalFiles.directory(parent) else { continue }
                var remaining = 300_000
                var row = Folder(path: parent.path)
                row.usage.derivedData = name == "DerivedData"
                (row.bytes, row.partial) = LocalFiles.measure(parent, usage: &row.usage, remaining: &remaining,
                                                             cancelled: cancelled, folderLimit: 300_000)
                row.usage.finish(Folder(path: parent.path))
                result.xcodeUsage.append(row)
            }
        }
        if result.folders.values.contains(where: \.partial) { result.notice("Some sizes are partial or skipped due to access, scope or scan limits.") }
    }
}

public extension Inventory {
    /// The save panel can only create a new report outside known inventory locations.
    func writeReport(to url: URL, roots: Roots) throws {
        let dest = url.standardizedFileURL
        let broad = ["/", FileManager.default.homeDirectoryForCurrentUser.path, roots.documents.path]
        let audited = folders.values.filter { $0.presence == .directory && !broad.contains($0.path) }.map(\.path)
        let protected = [roots.codex.path, roots.support.path,
                         roots.documents.appendingPathComponent("Codex").path,
                         roots.documents.appendingPathComponent("ChatGPT").path] + audited
        guard dest.pathExtension.lowercased() == "json", LocalFiles.safe(dest.deletingLastPathComponent()),
              !protected.contains(where: { LocalFiles.within(dest.path, $0) }) else { throw ReportError.destination }
        try redactedReport().write(to: dest, options: .withoutOverwriting)
    }
}

public enum ReportError: LocalizedError {
    case destination
    public var errorDescription: String? { "Choose a new JSON file outside the folders in this audit." }
}


extension Discovery {
    // Read declarations as data only. Never evaluate a manifest or run a package manager.
    func inspectDependencies(in folder: URL, allowed: [URL], row: inout Folder) {
        for name in ["package.json", "requirements.txt", "Package.swift", "Package.resolved"] {
            if cancelled() { return }
            let url = folder.appendingPathComponent(name)
            guard LocalFiles.statAt(url.path) != nil else { continue }
            switch name {
            case "package.json": row.evidence.insert(.node)
            case "requirements.txt": row.evidence.insert(.python)
            default: row.evidence.insert(.swiftPackage)
            }
            do {
                let data = try LocalFiles.read(url, limit: 512 * 1024)
                let entries = try ManifestReader.entries(data, name: name)
                if entries.count > 500 { result.notice("Only the first 500 declarations were checked.", url.path) }
                for entry in entries.prefix(500) {
                    if cancelled() { return }
                    row.dependencies.append(name + " · " + entry.label)
                    if let module = entry.module {
                        inspectModule(module, in: folder, row: &row)
                    }
                    guard let path = entry.path, !path.isEmpty else { continue }
                    if path.hasPrefix("/") { row.absoluteReferences.append(path) }
                    guard !path.contains("\0"), !path.hasPrefix("~"), !path.contains("$") else {
                        row.uncheckedReferences.append(path)
                        continue
                    }
                    let target = URL(fileURLWithPath: path, isDirectory: false,
                                     relativeTo: folder.appendingPathComponent("", isDirectory: true))
                        .absoluteURL.standardized
                    if !LocalFiles.within(target.path, folder.path) {
                        row.externalReferences.append(target.path)
                    }
                    guard allowed.contains(where: { LocalFiles.within(target.path, $0.path) }),
                          LocalFiles.safe(target) else {
                        row.uncheckedReferences.append(target.path)
                        continue
                    }
                    if LocalFiles.statAt(target.path) == nil {
                        if errno == ENOENT { row.missingReferences.append(target.path) }
                        else { row.uncheckedReferences.append(target.path) }
                    }
                }
            } catch {
                result.notice("Dependency manifest unreadable, invalid or over 512 KiB.", url.path)
            }
        }
    }
}

private enum ManifestReader {
    struct Entry {
        let label: String
        var path: String? = nil
        var module: String? = nil
    }

    static func entries(_ data: Data, name: String) throws -> [Entry] {
        if name == "package.json" {
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw ScanIssue.schema }
            var entries = [Entry]()
            for group in ["dependencies", "devDependencies", "peerDependencies", "optionalDependencies"] {
                guard let value = json[group] else { continue }
                guard let items = value as? [String: String] else { throw ScanIssue.schema }
                for key in items.keys.sorted() {
                    guard let spec = items[key] else { continue }
                    let path = spec.hasPrefix("file:") ? String(spec.dropFirst(5)) : nil
                    let version = spec.range(of: #"^[0-9a-zA-Z.*~^<>= |+-]+$"#, options: .regularExpression) != nil ? " " + spec : ""
                    entries.append(Entry(label: group + " · " + key + version, path: path, module: key))
                }
            }
            return entries
        }
        if name == "Package.resolved" {
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let pins = (json["pins"] ?? (json["object"] as? [String: Any])?["pins"]) as? [[String: Any]]
            else { throw ScanIssue.schema }
            return try pins.map { pin in
                guard let id = (pin["identity"] ?? pin["package"]) as? String,
                      let state = pin["state"] as? [String: Any] else { throw ScanIssue.schema }
                return Entry(label: id + " " + ((state["version"] ?? state["revision"]) as? String ?? ""))
            }
        }
        guard let text = String(data: data, encoding: .utf8) else { throw ScanIssue.schema }
        if name == "requirements.txt" {
            return text.split(whereSeparator: \.isNewline).compactMap { line in
                let item = line.trimmingCharacters(in: .whitespaces)
                for prefix in ["-r ", "--requirement ", "-e ", "--editable ", "./", "../", "/"] where item.hasPrefix(prefix) {
                    let path = (prefix.hasPrefix("-") ? String(item.dropFirst(prefix.count)) : item)
                        .components(separatedBy: " #")[0].trimmingCharacters(in: .whitespaces)
                    guard !path.contains(":"), !path.contains("@") else { return nil }
                    return Entry(label: path, path: path)
                }
                guard let range = item.range(of: #"^[A-Za-z0-9_][A-Za-z0-9_.-]*(?:\[[\w,.-]+\])?(?:\s*[<>=!~]+\s*[\w.*+-]+(?:,[<>=!~]+[\w.*+-]+)*)?(?=\s|;|@|$)"#, options: .regularExpression)
                else { return nil }
                return Entry(label: String(item[range]))
            }
        }
        // Only literal SwiftPM declarations are recognizable without executing Swift.
        let pattern = #"\.package\s*\(\s*(?:name\s*:\s*"[^"]*"\s*,\s*)?(path|url)\s*:\s*"([^"\\]+)""#
        let regex = try NSRegularExpression(pattern: pattern)
        let source = text.split(whereSeparator: \.isNewline)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n") as NSString
        return regex.matches(in: source as String, range: NSRange(location: 0, length: source.length)).compactMap { match in
            let value = source.substring(with: match.range(at: 2))
            if source.substring(with: match.range(at: 1)) == "path" { return Entry(label: value, path: value) }
            guard let url = URLComponents(string: value), !url.path.isEmpty else { return nil }
            return Entry(label: (url.path as NSString).lastPathComponent)
        }
    }
}

extension Discovery {
    private func inspectModule(_ name: String, in folder: URL, row: inout Folder) {
        guard name.range(of: #"\A(?:@[A-Za-z0-9_-][\w.-]*/)?[A-Za-z0-9_-][\w.-]*\z"#,
                         options: .regularExpression) != nil else {
            row.unverifiedModules.append(name)
            return
        }
        let url = folder.appendingPathComponent("node_modules/\(name)/package.json")
        guard let data = try? LocalFiles.read(url, limit: 512 * 1024),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["name"] as? String == name, let version = json["version"] as? String else {
            row.unverifiedModules.append(name)
            return
        }
        row.installedModules.append("\(name) · \(version)")
    }

    private func inspectEnvironment(in folder: URL, row: inout Folder) {
        if !row.projects.isEmpty {
            for entry in children(folder).prefix(500) where LocalFiles.safe(entry) {
                switch entry.lastPathComponent {
                case "Cargo.toml": row.evidence.insert(.rust)
                case "pyproject.toml", "setup.py": row.evidence.insert(.python)
                case "Dockerfile", "compose.yaml", "compose.yml", "docker-compose.yaml", "docker-compose.yml":
                    row.evidence.insert(.docker)
                default:
                    if ["xcodeproj", "xcworkspace"].contains(entry.pathExtension), LocalFiles.directory(entry) {
                        row.evidence.insert(.xcode)
                    }
                }
            }
        }
        let tools: [(Evidence, [String])] = [
            (.swiftPackage, ["swift"]), (.xcode, ["xcodebuild"]), (.python, ["python3"]),
            (.node, ["node", "npm"]), (.rust, ["cargo"]), (.docker, ["docker"])
        ]
        var required = Set(tools.filter { row.evidence.contains($0.0) }.flatMap { $0.1 })
        if row.git != .absent && row.git != .unknown { required.insert("git") }
        for tool in required.sorted() {
            if let path = LocalFiles.toolPath(tool) {
                row.toolPaths.append(path)
            } else {
                row.toolsNotFound.append(tool)
            }
        }

        guard !required.isEmpty || !row.projects.isEmpty || row.evidence.contains(.extra) else { return }
        for relative in ["", "bin", "lib"] {
            let directory = relative.isEmpty ? folder : folder.appendingPathComponent(relative)
            guard LocalFiles.directory(directory) else { continue }
            let entries = children(directory)
            if entries.count > 500 { result.notice("Binary check limited to 500 entries per directory.", directory.path) }
            for file in entries.prefix(500) {
                if cancelled() { return }
                guard !file.lastPathComponent.hasPrefix("."), let info = LocalFiles.statAt(file.path),
                      info.st_mode & S_IFMT == S_IFREG else { continue }
                let library = ["dylib", "so", "node"].contains(file.pathExtension)
                guard library || info.st_mode & 0o111 != 0 else { continue }
                let name = relative.isEmpty ? file.lastPathComponent : relative + "/" + file.lastPathComponent
                switch LocalFiles.binarySlices(file) {
                case ["arm64", "x86_64"]: row.universalBinaries.append(name)
                case let slices where !slices.isEmpty:
                    row.architectureWarnings.append(name + " · " + slices.sorted().joined(separator: ", "))
                default:
                    if library { row.architectureWarnings.append(name) }
                }
            }
        }
    }
}

extension LocalFiles {
    static func toolPath(_ tool: String) -> String? {
        guard ["swift", "xcodebuild", "python3", "node", "npm", "cargo", "docker", "git"].contains(tool) else { return nil }
        let directories = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin",
                           "/Applications/Xcode.app/Contents/Developer/usr/bin",
                           "/Library/Developer/CommandLineTools/usr/bin",
                           FileManager.default.homeDirectoryForCurrentUser.path + "/.cargo/bin"]
        return directories.map { $0 + "/" + tool }.first { fm.isExecutableFile(atPath: $0) }
    }
}

struct AppStorageReport {
    enum Product: String, CaseIterable { case chat = "ChatGPT", codex = "Codex" }
    enum Category: String, CaseIterable {
        case cache, logs, images, attachments, worktrees, backups, conversations, database, other
        var title: String {
            switch self {
            case .cache: String(localized: "Caches")
            case .logs: String(localized: "Logs")
            case .images: String(localized: "Generated images")
            case .attachments: String(localized: "Attachments")
            case .worktrees: String(localized: "Git worktrees")
            case .backups: String(localized: "Migration backups")
            case .conversations: String(localized: "Conversations")
            case .database: String(localized: "Databases and settings")
            case .other: String(localized: "Other app data")
            }
        }
    }

    struct Bucket: Identifiable {
        let product: Product
        let category: Category
        var id: String { product.rawValue + "." + category.rawValue }
        var bytes: Int64 = 0
        var locations = [String: Int64]()
        var oldCache = [String: Int64]()
    }

    struct Candidate: Identifiable {
        let product: Product
        let id: String
        let bytes: Int64
        let modified: Date
        private let device: dev_t
        private let inode: ino_t
        private let change: timespec

        init(product: Product, url: URL, info: stat) {
            self.product = product
            id = url.path
            bytes = info.st_size
            modified = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec))
            device = info.st_dev
            inode = info.st_ino
            change = info.st_ctimespec
        }

        func validate() throws {
            guard LocalFiles.safe(URL(fileURLWithPath: id)), let info = LocalFiles.statAt(id),
                  info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_uid == getuid(),
                  info.st_dev == device, info.st_ino == inode, info.st_size == bytes,
                  info.st_ctimespec.tv_sec == change.tv_sec, info.st_ctimespec.tv_nsec == change.tv_nsec,
                  modified.timeIntervalSinceNow <= -30 * 86400 else { throw DiskUsage.Artifact.ReviewError.changed }
        }
    }

    struct Sample: Codable, Identifiable {
        let id: Date
        let totals: [String: Int64]
        func bytes(_ product: Product?) -> Int64 {
            totals.filter { product == nil || $0.key.hasPrefix((product?.rawValue ?? "") + ".") }
                .values.reduce(0, +)
        }
    }

    var buckets = [String: Bucket]()
    var candidates = [Candidate]()
    var partial = false
    var scope = ""
    var interrupted = false
    var comparable: Bool { !interrupted && skipped.count < 20 && (!partial || !skipped.isEmpty) }
    var skipped = Set<String>()

    private mutating func skip(_ url: URL) {
        partial = true
        if skipped.count < 20 { skipped.insert(url.path) }
    }

    func sample(at date: Date) -> Sample {
        Sample(id: date, totals: buckets.mapValues(\.bytes))
    }

    func history(at date: Date, defaults: UserDefaults = .standard) -> [Sample] {
        guard comparable else { return [] }
        // Compare like-for-like coverage without persisting local paths.
        let coverage = skipped.sorted().joined(separator: "\0")
        let key = "storage.v1." + scope + SHA256.hash(data: Data(coverage.utf8)).map { String(format: "%02x", $0) }.joined()
        var samples = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([Sample].self, from: $0) } ?? []
        if samples.first?.id != date {
            samples.insert(sample(at: date), at: 0)
            samples = Array(samples.prefix(30))
            if let data = try? JSONEncoder().encode(samples) { defaults.set(data, forKey: key) }
        }
        return samples
    }

    private static func classify(_ name: String, fallback: Category) -> Category {
        switch name.lowercased() {
        case "cache", "caches", "code cache", "gpucache", "dawncache", "dawngraphitecache", "dawnwebgpucache", "shadercache", "grshadercache", "graphitedawncache", "gpupersistentcache": return .cache
        case "logs", "log": return .logs
        case "generated_images", "generated images": return .images
        case "attachments": return .attachments
        case "worktrees": return .worktrees
        case "sessions", "archived_sessions", "conversations", "history.jsonl", "session_index.jsonl": return .conversations
        case "sqlite", "local storage", "indexeddb", "preferences", "config.toml", "auth.json", "cookies": return .database
        default:
            if [".db", ".db-shm", ".db-wal", ".sqlite", ".sqlite3", ".sqlite-wal", ".sqlite-shm", ".binarycookies"].contains(where: name.lowercased().hasSuffix) { return .database }
            return fallback
        }
    }

    static func scan(_ roots: Roots, cancelled: () -> Bool) -> Self {
        var report = Self()
        let scope = [roots.codex.path, roots.support.path, roots.appLibrary?.path ?? ""].joined(separator: "\0")
        report.scope = SHA256.hash(data: Data(scope.utf8)).map { String(format: "%02x", $0) }.joined()
        var sources: [(URL, Product, Category)] = [(roots.codex, .codex, .other)]
        for name in ["ChatGPT", "com.openai.chat", "OpenAI/ChatGPT", "Codex", "com.openai.codex", "OpenAI/Codex", "Codex Migration Backups"] {
            let product: Product = name.lowercased().contains("codex") ? .codex : .chat
            sources.append((roots.support.appendingPathComponent(name), product, name == "Codex Migration Backups" ? .backups : .other))
        }
        if let library = roots.appLibrary {
            for area in ["Caches", "Logs", "Containers", "Group Containers", "HTTPStorages", "WebKit"] {
                let parent = library.appendingPathComponent(area)
                let category: Category = area == "Caches" ? .cache : area == "Logs" ? .logs : .other
                var names = ["ChatGPT", "ChatGPTHelper", "com.openai.chat", "Codex", "com.openai.codex"]
                if area == "Group Containers" {
                    names += ["2DC432GLL2.com.openai.chat", "2DC432GLL2.com.openai.codex", "2DC432GLL2.com.openai.codex.notifications"]
                }
                if area == "HTTPStorages" { names += names.map { $0 + ".binarycookies" } }
                for name in names {
                    sources.append((parent.appendingPathComponent(name), name.lowercased().contains("codex") ? .codex : .chat, category))
                }
            }
        }
        var visited = Set<String>()
        var budget = 300_000
        for (root, product, fallback) in sources {
            if cancelled() || budget <= 0 { report.partial = true; report.interrupted = true; break }
            guard LocalFiles.safe(root) else {
                report.skip(root)
                continue
            }
            guard let base = LocalFiles.statAt(root.path) else {
                if errno != ENOENT { report.skip(root) }
                continue
            }
            var stack = [(root, fallback, root.path, 0, true)]
            while let (file, inherited, location, depth, datedParents) = stack.popLast() {
                if cancelled() || budget <= 0 { report.partial = true; report.interrupted = true; break }
                budget -= 1
                guard let info = LocalFiles.statAt(file.path), info.st_dev == base.st_dev,
                      info.st_flags & UInt32(SF_DATALESS) == 0 else { report.skip(file); continue }
                if info.st_mode & S_IFMT == S_IFLNK { continue }
                let identity = "\(info.st_dev):\(info.st_ino)"
                guard visited.insert(identity).inserted else { continue }
                let name = file.lastPathComponent
                let category = depth == 1 && fallback == .other ? classify(name, fallback: inherited) : inherited
                let isCacheGroup = fallback == .cache && (depth == 1 || ["Cache", "Code Cache", "image_cache"].contains(name))
                let separate = (depth == 1 && fallback == .other) || isCacheGroup
                let group = separate && info.st_mode & S_IFMT == S_IFDIR ? file.path : location
                if info.st_mode & S_IFMT == S_IFDIR {
                    guard let children = try? LocalFiles.children(file) else { report.skip(file); continue }
                    let dated = depth == 0 || (datedParents && name.allSatisfy { $0.isNumber || $0 == "-" })
                    for child in children.reversed() { stack.append((child, category, group, depth + 1, dated)) }
                    continue
                }
                guard info.st_mode & S_IFMT == S_IFREG else { continue }
                let kind = classify(name, fallback: category) == .database ? Category.database : category
                let bucket = Bucket(product: product, category: kind)
                report.buckets[bucket.id, default: bucket].bytes += info.st_size
                report.buckets[bucket.id]?.locations[group, default: 0] += info.st_size
                if kind == .cache && Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec)).timeIntervalSinceNow <= -30 * 86400 {
                    report.buckets[bucket.id]?.oldCache[group, default: 0] += info.st_size
                }
                // Only OS-managed app caches and logs qualify. Never offer project or session trees.
                guard fallback == kind, depth > 0, info.st_nlink == 1, info.st_uid == getuid(), info.st_size > 0,
                      (kind == .logs && file.pathExtension == "log" && datedParents) ||
                      (kind == .cache && depth == 1 && ["tmp", "cache", "log"].contains(file.pathExtension)) else { continue }
                let candidate = Candidate(product: product, url: file, info: info)
                if candidate.modified.timeIntervalSinceNow <= -30 * 86400 { report.candidates.append(candidate) }
            }
        }
        report.candidates.sort { $0.bytes > $1.bytes }
        return report
    }
}

// A Chromium cache is one unit. Never remove individual entries behind its index.
struct CodexCache: Identifiable, Equatable {
    let id: String
    let bytes: Int64
    let count: Int
    private let signature: SHA256.Digest

    static func allowed(_ path: String, library: URL) -> Bool {
        let prefix = library.appendingPathComponent("Caches/Codex/Default").path + "/"
        guard path.hasPrefix(prefix) else { return false }
        let parts = path.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false)
        guard let last = parts.last, last == "Cache" || last == "Code Cache" else { return false }
        return parts.count == 1 || (parts.count == 3 && parts[0] == "Partitions" &&
            !parts[1].isEmpty && !parts[1].hasPrefix(".") && !parts[1].contains(":"))
    }

    static func inspect(_ path: String, library: URL) throws -> Self {
        let failure = DiskUsage.Artifact.ReviewError.changed
        guard allowed(path, library: library) else { throw failure }
        let root = URL(fileURLWithPath: path, isDirectory: true)
        guard LocalFiles.directory(root), let base = LocalFiles.statAt(path) else { throw failure }
        let groups = root.lastPathComponent == "Cache" ? ["Cache_Data", "No_Vary_Search"] : ["js", "wasm"]
        var digest = SHA256()
        var bytes: Int64 = 0
        var count = 0
        var pending = [(root, [String]())]
        while let (url, parts) = pending.popLast() {
            try Task.checkCancellation()
            guard let info = LocalFiles.statAt(url.path), info.st_uid == getuid(), info.st_dev == base.st_dev,
                  info.st_flags & UInt32(SF_DATALESS) == 0, count < 100_000 else { throw failure }
            digest.update(data: Data("\(url.path)\0\(info.st_ino):\(info.st_size):\(info.st_ctimespec.tv_sec):\(info.st_ctimespec.tv_nsec)\n".utf8))
            let name = url.lastPathComponent
            if info.st_mode & S_IFMT == S_IFDIR {
                guard parts.isEmpty || (parts.count == 1 && groups.contains(name)) ||
                    (parts.count == 2 && name == "index-dir") else { throw failure }
                for child in try LocalFiles.children(url) {
                    pending.append((child, parts + [child.lastPathComponent]))
                }
            } else {
                guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { throw failure }
                let suffix = name.suffix(2)
                let hashed = name.utf8.count == 18 && name.prefix(16).allSatisfy(\.isHexDigit) &&
                    ["_0", "_1", "_s"].contains(String(suffix))
                guard name == ".DS_Store" || (parts.count == 2 && (hashed || ["index", "journal.baj", "snapshot.baf"].contains(name))) ||
                    (parts.count == 3 && name == "the-real-index") else { throw failure }
                bytes += info.st_size
                count += 1
            }
        }
        guard count > 0 else { throw failure }
        return Self(id: path, bytes: bytes, count: count, signature: digest.finalize())
    }
}
