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
            let (bytes, partial) = LocalFiles.measure(URL(fileURLWithPath: key), remaining: &budget, cancelled: cancelled)
            result.folders[key]?.bytes = bytes
            result.folders[key]?.partial = partial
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
            do {
                let data = try LocalFiles.read(url, limit: 512 * 1024)
                let entries = try ManifestReader.entries(data, name: name)
                if entries.count > 500 { result.notice("Only the first 500 declarations were checked.", url.path) }
                for entry in entries.prefix(500) {
                    if cancelled() { return }
                    row.dependencies.append(name + " · " + entry.label)
                    guard let path = entry.path, !path.isEmpty else { continue }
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
                    entries.append(Entry(label: group + " · " + key + version, path: path))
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
