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
