import Foundation

public struct Roots {
    public var codex: URL
    public var documents: URL
    public var support: URL
    public var additional: [URL]
    public var measure = true
    public var xcodeStorage: URL?
    public var appLibrary: URL?

    public init(codex: URL, documents: URL, support: URL, additional: [URL] = []) {
        self.codex = codex; self.documents = documents; self.support = support; self.additional = additional
    }

    public static var current: Roots {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let value = ProcessInfo.processInfo.environment["CODEX_HOME"] ?? ""
        var roots = Roots(codex: value.hasPrefix("/") ? URL(fileURLWithPath: value) : home.appendingPathComponent(".codex"),
                     documents: fm.urls(for: .documentDirectory, in: .userDomainMask)[0],
                     support: fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0])
        roots.appLibrary = home.appendingPathComponent("Library")
        roots.xcodeStorage = home.appendingPathComponent("Library/Developer/Xcode")
        return roots
    }
}

public enum Evidence: String, Codable, CaseIterable {
    case overlap = "Overlaps a referenced path"
    case registered = "Registered project root"
    case thread = "Thread working directory"
    case header = "Session header directory"
    case runtimeRoot = "Session workspace root"
    case output = "Recorded projectless output"
    case hint = "Saved workspace hint"
    case managed = "Managed project directory"
    case task = "Task directory pattern"
    case collection = "Project collection entry"
    case marker = "Git marker under selected folder"
    case xcode = "Xcode project or workspace"
    case swiftPackage = "Swift package manifest"
    case python = "Python dependency file"
    case node = "Node.js package manifest"
    case rust = "Cargo manifest"
    case docker = "Docker configuration"
    case extra = "Selected folder"
    case system = "Application storage"
    case worktree = "Git worktree registration"
    case index = "Session index"
    case assignment = "Desktop project assignment"
    case dbMembership = "Thread project ID"
    case projectless = "Desktop projectless list"
    case log = "Session header"
    case state = "SQLite thread record"
}

public struct Project: Identifiable {
    public let id: String
    public var name = ""
    public var roots = Set<String>()
    public var sources = Set<String>()
    public var backing = false
}

public struct Session: Identifiable {
    public let id: String
    public var paths = [String: Set<Evidence>]()
    public var projects = [String: Set<Evidence>]()
    public var records = Set<Evidence>()
    public var sources = Set<String>()
    public var archives = Set<Bool>()
    public var logs = Set<String>()
}

public enum Presence: String, Codable {
    case directory = "Directory present"
    case missing = "Missing at recorded path"
    case uninspected = "Outside scan scope"
    case link = "Symbolic link"
    case unknown = "Access or type unverified"
}

public enum GitKind: String, Codable {
    case unknown = "Unchecked"
    case absent = "No Git marker at this folder"
    case checkout = "Git checkout"
    case linked = "Linked worktree"
    case separate = "Separate Git directory"
    case unresolved = "Unverified Git marker"
}

public struct Folder: Identifiable {
    var usage = DiskUsage()
    public var toolPaths = [String]()
    public var toolsNotFound = [String]()
    public var absoluteReferences = [String]()
    public var installedModules = [String]()
    public var unverifiedModules = [String]()
    public var universalBinaries = [String]()
    public var architectureWarnings = [String]()
    public var requiresMigrationReview: Bool {
        !toolsNotFound.isEmpty || !absoluteReferences.isEmpty ||
        !unverifiedModules.isEmpty || !architectureWarnings.isEmpty
    }

    public var dependencies = [String]()
    public var missingReferences = [String]()
    public var uncheckedReferences = [String]()
    public var externalReferences = [String]()
    public var id: String { path }
    public let path: String
    public var evidence = Set<Evidence>()
    public var projects = Set<String>()
    public var sessions = Set<String>()
    public var presence: Presence = .uninspected
    public var git: GitKind = .unknown
    public var branch = ""
    public var gitReference = ""
    public var gitCommon = ""
    public var bytes: Int64?
    public var partial = false
    public var candidate: Bool {
        let observed: Set<Evidence> = [.managed, .task, .collection]
        return git != .linked && !evidence.contains(.worktree) && !evidence.contains(.overlap) && !observed.isDisjoint(with: evidence) && projects.isEmpty && sessions.isEmpty && presence == .directory
    }
}

public struct Schema: Identifiable {
    public var id: String { path }
    public var path: String
    public var tables: [String: [String]]
    public var wal: Bool
}

public struct Diagnostic: Identifiable {
    public let id = UUID()
    public let message: String
    public let path: String
}

public struct Inventory {
    var xcodeUsage = [Folder]()
    var appStorage: AppStorageReport?
    public let date = Date()
    public var projects = [String: Project]()
    public var sessions = [String: Session]()
    public var folders = [String: Folder]()
    public var schemas = [Schema]()
    public var diagnostics = [Diagnostic]()
    public init() {}

    mutating func notice(_ message: String, _ path: String = "") {
        diagnostics.append(Diagnostic(message: message, path: path))
    }
    mutating func record(_ path: String?, _ evidence: Evidence, project: String? = nil, session: String? = nil) {
        guard let path, path.hasPrefix("/"), !path.utf8.contains(0), path.utf8.count < 8192,
              !path.split(separator: "/").contains("..") else { return }
        let key = URL(fileURLWithPath: path).standardizedFileURL.path
        folders[key, default: Folder(path: key)].evidence.insert(evidence)
        if let project {
            folders[key]?.projects.insert(project)
            projects[project, default: Project(id: project)].roots.insert(key)
        }
        if let session {
            folders[key]?.sessions.insert(session)
            sessions[session, default: Session(id: session)].paths[key, default: []].insert(evidence)
        }
    }

    mutating func membership(_ session: String, _ project: String, _ evidence: Evidence) {
        sessions[session, default: Session(id: session)].projects[project, default: []].insert(evidence)
        if projects[project] == nil { projects[project] = Project(id: project) }
    }

    /// Serialize an explicit allowlist. Local labels and diagnostic arguments never enter this object.
    public func redactedReport() throws -> Data {
        func aliases(_ keys: [String], _ prefix: String) -> [String: String] {
            Dictionary(uniqueKeysWithValues: keys.sorted().enumerated().map { ($1, "\(prefix)\($0+1)") })
        }
        let f = aliases(Array(folders.keys), "F"), p = aliases(Array(projects.keys), "P")
        let s = aliases(Array(sessions.keys), "S")
        let fs: [[String: Any]] = folders.keys.sorted().compactMap { key in
            guard let row = folders[key] else { return nil }
            return ["ref": f[key]!, "evidence": row.evidence.map(\.rawValue).sorted(),
                    "presence": row.presence.rawValue, "git": row.git.rawValue,
                    "logicalBytes": row.bytes.map { NSNumber(value: $0) } as Any? ?? NSNull(),
                    "sizeIncomplete": row.partial, "unmatchedCandidate": row.candidate]
        }
        let ps: [[String: Any]] = projects.keys.sorted().map { key in
            let row = projects[key]!
            return ["ref": p[key]!, "folders": row.roots.compactMap { f[$0] }.sorted(),
                    "hasCloudBackingReference": row.backing]
        }
        let ss: [[String: Any]] = sessions.keys.sorted().map { key in
            let row = sessions[key]!
            return ["ref": s[key]!, "records": row.records.map(\.rawValue).sorted(),
                    "archivedEvidence": row.archives.sorted { !$0 && $1 },
                    "folders": row.paths.keys.sorted().map { ["ref": f[$0]!, "evidence": row.paths[$0]!.map(\.rawValue).sorted()] as [String: Any] },
                    "projects": row.projects.keys.sorted().map { ["ref": p[$0]!, "evidence": row.projects[$0]!.map(\.rawValue).sorted()] as [String: Any] }]
        }
        let report: [String: Any] = [
            "formatVersion": 1, "observedAt": ISO8601DateFormatter().string(from: date),
            "cloudCoverage": "Local metadata only", "sizeUnit": "Logical bytes per folder, overlapping rows",
            "folders": fs, "projects": ps, "sessions": ss, "catalogsRead": schemas.count,
            "diagnostics": Dictionary(grouping: diagnostics, by: \.message).mapValues(\.count)
        ]
        return try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
    }
}


public enum MigrationCheck {
    case noRoots, missing, review, noKnownIssues
}

public extension Inventory {
    func migrationCheck(for project: Project) -> MigrationCheck {
        guard !project.roots.isEmpty else { return .noRoots }
        let rows = project.roots.compactMap { folders[$0] }
        if rows.contains(where: { $0.presence == .missing || !$0.missingReferences.isEmpty }) {
            return .missing
        }
        if rows.count != project.roots.count || rows.contains(where: {
            $0.requiresMigrationReview || $0.presence != .directory || $0.partial || !$0.externalReferences.isEmpty ||
            !$0.uncheckedReferences.isEmpty || $0.git != .checkout && $0.git != .absent
        }) { return .review }
        if diagnostics.contains(where: { issue in
            issue.path.isEmpty || project.roots.contains { LocalFiles.within(issue.path, $0) }
        }) { return .review }
        return .noKnownIssues
    }
}

extension Inventory {
    func metrics(for project: Project) -> (bytes: Int64?, date: Date?) {
        let rows = project.roots.compactMap { folders[$0] }
        let sizes = rows.filter { row in
            !rows.contains { $0.path != row.path && $0.bytes != nil && LocalFiles.within(row.path, $0.path) }
        }.compactMap(\.bytes)
        return (sizes.isEmpty ? nil : sizes.reduce(0, +), rows.compactMap(\.usage.latestChange).max())
    }
}
