import Foundation

public enum Auditor {
    public static func scan(_ roots: Roots, cancelled: @escaping () -> Bool = { false },
                            progress: @escaping (String) -> Void = { _ in }) -> Inventory {
        let run = Discovery(roots, cancelled: cancelled)
        progress("Reading catalog schemas and project records")
        run.catalogs()
        if !cancelled() {
            progress("Matching session headers and desktop references")
            run.desktopState()
            run.sessionFiles()
        }
        if !cancelled() {
            progress("Checking project directories and Git registrations")
            run.directories()
            progress(roots.measure ? "Measuring local folders" : "Checking local paths")
            run.inspect()
        }
        if cancelled() { run.result.notice("Scan cancelled. Results are partial.") }
        return run.result
    }
}

final class Discovery {
    let roots: Roots
    let cancelled: () -> Bool
    var result = Inventory()
    var settings = [String: Any]()
    var knownStateProjects = Set<String>()
    let fixedSettings = ["local-projects", "thread-project-assignments", "projectless-thread-ids",
                         "app-server-project-id-by-legacy-project-id-by-host", "thread-project-membership-host-ids"]
    let ownerKeys = ["thread-projectless-output-directories", "thread-workspace-root-hints"]
    init(_ roots: Roots, cancelled: @escaping () -> Bool) { self.roots = roots; self.cancelled = cancelled }

    func children(_ u: URL, optional: Bool = false) -> [URL] {
        do { return try LocalFiles.children(u) }
        catch {
            if !optional || LocalFiles.statAt(u.path) != nil { result.notice("Directory could not be listed.", u.path) }
            return []
        }
    }

    func catalogs() {
        let files = children(roots.codex) + children(roots.codex.appendingPathComponent("sqlite"), optional: true)
        for file in files where ["sqlite", "db"].contains(file.pathExtension) {
            if cancelled() { return }
            do {
                // A writer may checkpoint during capture. Retry once, taking a fresh complete pair.
                let db: Catalog
                do { db = try Catalog(file) } catch ScanIssue.changing { db = try Catalog(file) }
                let tables = try db.schema()
                result.schemas.append(Schema(path: file.path, tables: tables, wal: db.hasWAL))
                try importRows(db, tables, file)
            } catch ScanIssue.changing { result.notice("Catalog changed during capture. Refresh to retry.", file.path) }
            catch ScanIssue.truncated { result.notice("Catalog row limit reached. Coverage is partial.", file.path) }
            catch { result.notice("Catalog unreadable or schema unsupported. Coverage is partial.", file.path) }
        }
    }

    func importRows(_ db: Catalog, _ tables: [String: [String]], _ file: URL) throws {
        func has(_ table: String, _ columns: [String]) -> Bool { Set(columns).isSubset(of: Set(tables[table] ?? [])) }
        if has("settings", ["scope","key","value"]), file.lastPathComponent == ".codex-global-state.sqlite" {
            let fixed = fixedSettings.map { "'\($0)'" }.joined(separator: ",")
            let owners = ownerKeys.map { "key LIKE 'electron-owner-value:\($0):%'" }.joined(separator: " OR ")
            try db.rows("SELECT key,value FROM settings WHERE scope='global' AND (key IN (\(fixed)) OR \(owners))") { row in
                guard let k = row[0], let v = row[1], v.utf8.count <= 16_777_216,
                      let obj = try? JSONSerialization.jsonObject(with: Data(v.utf8)) else {
                    result.notice("Desktop setting has an unsupported value.", file.path); return
                }
                settings[k] = obj
            }
        }
        if has("projects", ["id"]) {
            let name = has("projects", ["name"]) ? "name" : "NULL"
            let metadata = has("projects", ["metadata"]) ? "metadata" : "NULL"
            try db.rows("SELECT id,\(name),\(metadata) FROM projects") { r in
                guard let id = r[0] else { return }
                knownStateProjects.insert(id)
                result.projects[id, default: Project(id: id)].sources.insert(file.path)
                if let name = r[1] { result.projects[id]?.name = name }
                if let m = r[2], let meta = (try? JSONSerialization.jsonObject(with: Data(m.utf8))) as? [String:Any],
                   meta["codex.chatGptBacking"] is [String:Any] { result.projects[id]?.backing = true }
            }
        }
        if has("project_roots", ["project_id","path"]) {
            try db.rows("SELECT project_id,path FROM project_roots") { r in
                if let id = r[0] {
                    result.record(r[1], .registered, project: id)
                    result.projects[id]?.sources.insert(file.path)
                }
            }
        }
        if has("threads", ["id"]) {
            let fields = ["cwd","project_id","archived","rollout_path"].map { has("threads", [$0]) ? $0 : "NULL" }
            try db.rows("SELECT id,\(fields.joined(separator: ",")) FROM threads") { r in
                guard let id = r[0] else { return }
                result.sessions[id, default: Session(id: id)].records.insert(.state)
                result.sessions[id]?.sources.insert(file.path)
                result.record(r[1], .thread, session: id)
                if let p = r[2], !p.isEmpty { result.membership(id, p, .dbMembership) }
                if let a = r[3], ["0","1"].contains(a) { result.sessions[id]?.archives.insert(a == "1") }
                if let path = r[4], path.hasPrefix("/") { result.sessions[id]?.logs.insert(path) }
            }
            if !has("threads", ["cwd"]) { result.notice("Thread working-directory column unavailable.", file.path) }
        } else if tables["threads"] != nil { result.notice("Thread schema has no supported identifier.", file.path) }
        if has("local_thread_catalog", ["host_id","thread_id","cwd"]),
           has("local_thread_catalog_hosts", ["host_id","host_kind"]) {
            let project = has("local_thread_catalog", ["project_id"]) ? "c.project_id" : "NULL"
            try db.rows("SELECT c.thread_id,c.cwd,\(project) FROM local_thread_catalog c JOIN local_thread_catalog_hosts h ON c.host_id=h.host_id WHERE h.host_kind='local'") { r in
                guard let id = r[0] else { return }
                result.sessions[id, default: Session(id: id)].records.insert(.state)
                result.sessions[id]?.sources.insert(file.path)
                result.record(r[1], .thread, session: id)
                if let p = r[2] { result.membership(id, p, .dbMembership) }
            }
        }
        if has("thread_history_projection_state", ["thread_id"]) {
            try db.rows("SELECT thread_id FROM thread_history_projection_state") { r in
                if let id = r[0] {
                    result.sessions[id, default: Session(id: id)].records.insert(.state)
                    result.sessions[id]?.sources.insert(file.path)
                }
            }
        }
    }

    func desktopState() {
        let json = roots.codex.appendingPathComponent(".codex-global-state.json")
        var fallback = Set<String>()
        if LocalFiles.statAt(json.path) != nil {
            do {
                let data = try LocalFiles.read(json, limit: 32 * 1024 * 1024)
                guard let obj = try JSONSerialization.jsonObject(with: data) as? [String:Any] else { throw ScanIssue.schema }
                var differs = false
                for (k, v) in obj where fixedSettings.contains(k) || ownerKeys.contains(where: { k.hasPrefix("electron-owner-value:\($0):") }) {
                    if let current = settings[k] {
                        if !(current as AnyObject).isEqual(v) { differs = true }
                    } else { settings[k] = v; fallback.insert(k) }
                }
                if differs { result.notice("Desktop settings copies differ. SQLite values take precedence.", json.path) }
            } catch { result.notice("Desktop JSON unavailable or unsupported.", json.path) }
        }
        func source(_ key: String) -> String {
            fallback.contains(key) ? json.path : roots.codex.appendingPathComponent(".codex-global-state.sqlite").path
        }
        let legacy = settings["local-projects"] as? [String: [String: Any]] ?? [:]
        let maps = settings["app-server-project-id-by-legacy-project-id-by-host"] as? [String: [String:String]]
        let localHost = "local:" + roots.codex.path
        let aliases = (maps?[localHost] ?? [:]).filter { knownStateProjects.contains($0.value) }
        func canonical(_ id: String) -> String { aliases[id] ?? id }
        for (old, project) in legacy {
            guard project["id"] as? String == old else { result.notice("Desktop project key mismatch.", source("local-projects")); continue }
            let id = canonical(old)
            result.projects[id, default: Project(id: id)].sources.insert(source("local-projects"))
            if result.projects[id]?.name.isEmpty == true { result.projects[id]?.name = project["name"] as? String ?? "" }
            if project["chatGptBacking"] is [String:Any] { result.projects[id]?.backing = true }
            for path in project["rootPaths"] as? [String] ?? [] { result.record(path, .registered, project: id) }
        }
        let hosts = settings["thread-project-membership-host-ids"] as? [String:String] ?? [:]
        func local(_ id: String) -> Bool { hosts[id].map { $0 == "local" || $0 == localHost } ?? true }
        if let assignments = settings["thread-project-assignments"] as? [String:[String:String]] {
            for (id, item) in assignments where local(id) {
                guard let p = item["projectId"], item["projectKind"] == "local" else { continue }
                result.membership(id, canonical(p), .assignment)
                result.sessions[id]?.sources.insert(source("thread-project-assignments"))
            }
        }
        // Some older catalogs also use legacy project IDs in their thread rows.
        for id in Array(result.sessions.keys) {
            for (old, evidence) in result.sessions[id]!.projects where aliases[old] != nil && aliases[old] != old {
                result.sessions[id]?.projects.removeValue(forKey: old)
                result.sessions[id]?.projects[canonical(old), default: []].formUnion(evidence)
            }
        }
        for (old, new) in aliases where old != new && result.projects[old]?.sources.isEmpty == true && result.projects[old]?.roots.isEmpty == true {
            result.projects.removeValue(forKey: old)
        }
        for id in settings["projectless-thread-ids"] as? [String] ?? [] where local(id) {
            result.sessions[id, default: Session(id: id)].records.insert(.projectless)
            result.sessions[id]?.sources.insert(source("projectless-thread-ids"))
        }
        for (k,v) in settings {
            guard let field = ownerKeys.first(where: { k.hasPrefix("electron-owner-value:\($0):") }),
                  let paths = v as? [String:String] else { continue }
            for (id,path) in paths where local(id) {
                result.record(path, field == "thread-projectless-output-directories" ? .output : .hint, session: id)
                result.sessions[id]?.sources.insert(source(k))
            }
        }
        settings.removeAll()
    }

    private struct Header: Decodable {
        struct Body: Decodable { let id: String?; let session_id: String?; let cwd: String?; let runtime_workspace_roots: [String]? }
        let type: String
        let payload: Body
    }
    private struct IndexEntry: Decodable { let id: String }
    func sessionFiles() {
        let index = roots.codex.appendingPathComponent("session_index.jsonl")
        if LocalFiles.statAt(index.path) != nil {
            do {
                let data = try LocalFiles.read(index, limit: 32 * 1024 * 1024)
                var invalid = false
                for line in data.split(separator: 10) {
                    guard let entry = try? JSONDecoder().decode(IndexEntry.self, from: Data(line)) else { invalid = true; continue }
                    result.sessions[entry.id, default: Session(id: entry.id)].records.insert(.index)
                    result.sessions[entry.id]?.sources.insert(index.path)
                }
                if invalid { result.notice("Unrecognized session index entries.", index.path) }
            } catch { result.notice("Session index unreadable or over size limit.", index.path) }
        }
        for name in ["sessions","archived_sessions"] {
            let root = roots.codex.appendingPathComponent(name)
            var pending = [(root,0)], visited = 0
            while let (dir,depth) = pending.popLast() {
                if cancelled() { return }
                for url in children(dir, optional: depth == 0) {
                    visited += 1
                    if visited > 100_000 { break }
                    if LocalFiles.directory(url) {
                        if depth < 8 { pending.append((url,depth + 1)) } else { result.notice("Session directory depth limit reached.", url.path) }
                    } else if url.pathExtension == "jsonl" {
                        do {
                            let line = try LocalFiles.read(url, limit: 512 * 1024, firstLine: true)
                            let h = try JSONDecoder().decode(Header.self, from: line)
                            guard h.type == "session_meta", let id = h.payload.id ?? h.payload.session_id else { throw ScanIssue.schema }
                            result.sessions[id, default: Session(id: id)].records.insert(.log)
                            result.sessions[id]?.logs.insert(url.path)
                            result.sessions[id]?.sources.insert(url.path)
                            if name == "archived_sessions" { result.sessions[id]?.archives.insert(true) }
                            result.record(h.payload.cwd, .header, session: id)
                            for path in h.payload.runtime_workspace_roots ?? [] { result.record(path, .runtimeRoot, session: id) }
                        } catch { result.notice("Session header unreadable or unsupported.", url.path) }
                    }
                }
                if visited > 100_000 { result.notice("Session discovery limit reached.", root.path); break }
            }
        }
    }
}

