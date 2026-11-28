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
            let entries = children(root)
            if entries.count > 2000 { result.notice("Additional root discovery limited to 2,000 direct entries.", root.path) }
            for entry in entries.prefix(2000) where !entry.lastPathComponent.hasPrefix(".") && LocalFiles.directory(entry) {
                if LocalFiles.statAt(entry.appendingPathComponent(".git").path) != nil { result.record(entry.path, .marker) }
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

