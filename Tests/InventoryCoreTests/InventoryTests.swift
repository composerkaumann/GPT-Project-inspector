import Foundation
import XCTest
import SQLite3
#if SWIFT_PACKAGE
@testable import InventoryCore
#endif

final class InventoryTests: XCTestCase {
    var temp: URL!
    var roots: Roots!
    let fm = FileManager.default

    override func setUpWithError() throws {
        temp = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("CPM-fixture-" + UUID().uuidString)
        roots = Roots(codex: temp.appendingPathComponent("state"), documents: temp.appendingPathComponent("docs"),
                      support: temp.appendingPathComponent("support"))
        for u in [roots.codex,roots.documents,roots.support] { try makeDir(u) }
        roots.measure = false
    }
    override func tearDownWithError() throws { try fm.removeItem(at: temp) }
    func makeDir(_ url: URL) throws { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
    func data(_ url: URL, _ value: Any) throws {
        try makeDir(url.deletingLastPathComponent())
        try JSONSerialization.data(withJSONObject: value).write(to: url)
    }
    func sql(_ db: OpaquePointer?, _ text: String) throws {
        guard sqlite3_exec(db, text, nil, nil, nil) == SQLITE_OK else { throw ScanIssue.schema }
    }
    func fixtureDB(_ name: String, _ body: (OpaquePointer?) throws -> Void) throws {
        let url = roots.codex.appendingPathComponent(name)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        try body(db)
    }
    func scan() -> Inventory { Auditor.scan(roots) }

    func testLiveWALAndSourceBytesIncludingSharedMemoryAreUnchanged() throws {
        let p = roots.codex.appendingPathComponent("variant.sqlite")
        try fixtureDB(p.lastPathComponent) { db in
            try sql(db, "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0; CREATE TABLE threads(id TEXT,cwd TEXT); INSERT INTO threads VALUES('wal-only','/example');")
            let files = [p, URL(fileURLWithPath: p.path+"-wal"), URL(fileURLWithPath: p.path+"-shm")]
            let before = try files.map { try Data(contentsOf: $0) }
            let names = try fm.contentsOfDirectory(atPath: roots.codex.path).sorted()
            let r = scan()
            XCTAssertEqual(r.sessions["wal-only"]?.paths["/example"], [.thread])
            XCTAssertEqual(r.schemas.first?.wal, true)
            XCTAssertEqual(before, try files.map { try Data(contentsOf: $0) })
            XCTAssertEqual(names, try fm.contentsOfDirectory(atPath: roots.codex.path).sorted())
        }
    }

    func testStateAndNestedCatalogsWithSameBasenameRemainSeparate() throws {
        try makeDir(roots.codex.appendingPathComponent("sqlite"))
        for (name,id) in [("state.sqlite","one"),("sqlite/state.sqlite","two")] {
            try fixtureDB(name) { try sql($0, "CREATE TABLE threads(id TEXT); INSERT INTO threads VALUES('\(id)');") }
        }
        let audit = scan()
        XCTAssertEqual(audit.schemas.count, 2)
        XCTAssertEqual(Set(audit.sessions.keys), ["one","two"])
        XCTAssertEqual(audit.diagnostics.filter { $0.message.contains("working-directory") }.count, 2)
    }

    func testDesktopSourcesDisagreeAndLocalIDAliasIsVerified() throws {
        let folder = roots.documents.appendingPathComponent("Alpha")
        try makeDir(folder)
        try fixtureDB("state.sqlite") { try sql($0, "CREATE TABLE projects(id TEXT,name TEXT); INSERT INTO projects VALUES('modern','Alpha');") }
        try data(roots.codex.appendingPathComponent(".codex-global-state.json"), [
            "local-projects": ["legacy":["id":"legacy","name":"Old","rootPaths":[folder.path]]],
            "app-server-project-id-by-legacy-project-id-by-host":["local:"+roots.codex.path:["legacy":"modern"]],
            "thread-project-assignments": ["obsolete":["projectId":"legacy","projectKind":"local"]]
        ] as [String:Any])
        try fixtureDB(".codex-global-state.sqlite") { db in
            try sql(db, #"CREATE TABLE settings(scope TEXT,key TEXT,value TEXT); INSERT INTO settings VALUES('global','thread-project-assignments','{"session":{"projectId":"legacy","projectKind":"local"}}');"#)
        }
        let r = scan()
        XCTAssertEqual(r.projects.count, 1)
        XCTAssertEqual(r.projects["modern"]?.roots, [folder.path])
        XCTAssertEqual(r.sessions["session"]?.projects["modern"], [.assignment])
        XCTAssertNil(r.sessions["obsolete"])
        XCTAssertTrue(r.diagnostics.contains { $0.message.contains("copies differ") })
    }

    func testRemoteCatalogAndRemoteAssignmentDoNotBecomeLocal() throws {
        try fixtureDB("catalog.db") { db in
            try sql(db, "CREATE TABLE local_thread_catalog(host_id,thread_id,cwd); CREATE TABLE local_thread_catalog_hosts(host_id,host_kind); INSERT INTO local_thread_catalog_hosts VALUES('L','local'),('R','ssh'); INSERT INTO local_thread_catalog VALUES('L','here','/here'),('R','elsewhere','/remote');")
        }
        try data(roots.codex.appendingPathComponent(".codex-global-state.json"), [
            "thread-project-membership-host-ids":["abroad":"ssh-example"],
            "thread-project-assignments":["abroad":["projectId":"no","projectKind":"local"]]
        ])
        let r = scan()
        XCTAssertEqual(Set(r.sessions.keys), ["here"])
        XCTAssertNil(r.folders["/remote"])
    }

    func testLogIndexArchiveDedupAndContentPrivacy() throws {
        let log = roots.codex.appendingPathComponent("archived_sessions/history.jsonl")
        try data(log, ["type":"session_meta","payload":["id":"private-session-key","cwd":roots.documents.path,"base_instructions":"SECRET-CONTENT"]] as [String: Any])
        let h = try FileHandle(forWritingTo: log)
        try h.seekToEnd(); try h.write(contentsOf: Data("\n{\"type\":\"message\",\"body\":\"SECRET-CONTENT\"}\n".utf8)); try h.close()
        try data(roots.codex.appendingPathComponent("session_index.jsonl"), ["id":"private-session-key","thread_name":"PRIVATE-TITLE"])
        let r = scan()
        XCTAssertEqual(r.sessions.count, 1)
        XCTAssertEqual(r.sessions.values.first?.records, [.index,.log])
        XCTAssertEqual(r.sessions.values.first?.archives, [true])
        let report = String(decoding: try r.redactedReport(), as: UTF8.self)
        for forbidden in ["SECRET-CONTENT","PRIVATE-TITLE","private-session-key",temp.path,"history.jsonl"] {
            XCTAssertFalse(report.contains(forbidden))
        }
    }

    func testOutputAndCWDDoNotImplyProjectMembershipOrOrphan() throws {
        let task = roots.documents.appendingPathComponent("Codex/2025-01-02/sample")
        let output = task.appendingPathComponent("outputs")
        try makeDir(output)
        let lonely = roots.documents.appendingPathComponent("ChatGPT/Unmatched")
        try makeDir(lonely)
        try data(roots.codex.appendingPathComponent(".codex-global-state.json"), [
            "electron-owner-value:thread-projectless-output-directories:fixture":["s":output.path],
            "projectless-thread-ids":["s"]
        ] as [String:Any])
        let r = scan()
        XCTAssertEqual(r.sessions["s"]?.projects.isEmpty, true)
        XCTAssertEqual(r.folders[task.path]?.candidate, false)
        XCTAssertEqual(r.folders[lonely.path]?.candidate, true)
        XCTAssertEqual(r.folders[output.path]?.evidence, [.output])
    }

    func testProjectHasMultipleRootsAndMembershipHasDistinctCWD() throws {
        let a = roots.documents.appendingPathComponent("A"), b = roots.documents.appendingPathComponent("B")
        try makeDir(a); try makeDir(b)
        try fixtureDB("state.sqlite") { db in
            try sql(db, "CREATE TABLE projects(id,name); INSERT INTO projects VALUES('p','Project'); CREATE TABLE project_roots(project_id,path); INSERT INTO project_roots VALUES('p','\(a.path)'),('p','\(b.path)'); CREATE TABLE threads(id,cwd,project_id,archived); INSERT INTO threads VALUES('assigned','/different','p',1),('other','\(a.path)',NULL,0);")
        }
        let r = scan()
        XCTAssertEqual(r.projects["p"]?.roots, [a.path,b.path])
        XCTAssertEqual(r.sessions["other"]?.projects.isEmpty, true)
        XCTAssertEqual(r.sessions["assigned"]?.projects["p"], [.dbMembership])
    }

    func testVerifiedLinkedAndBrokenWorktree() throws {
        let repo = roots.documents.appendingPathComponent("main"), tree = roots.documents.appendingPathComponent("linked")
        let marker = repo.appendingPathComponent(".git"), admin = marker.appendingPathComponent("worktrees/demo")
        for dir in [marker.appendingPathComponent("objects"),marker.appendingPathComponent("refs"),admin,tree] { try makeDir(dir) }
        try "ref: refs/heads/main".write(to: marker.appendingPathComponent("HEAD"), atomically: false, encoding: .utf8)
        try "ref: refs/heads/demo".write(to: admin.appendingPathComponent("HEAD"), atomically: false, encoding: .utf8)
        try "../..".write(to: admin.appendingPathComponent("commondir"), atomically: false, encoding: .utf8)
        try "gitdir: ../main/.git/worktrees/demo".write(to: tree.appendingPathComponent(".git"), atomically: false, encoding: .utf8)
        let reverse = admin.appendingPathComponent("gitdir")
        try tree.appendingPathComponent(".git").path.write(to: reverse, atomically: false, encoding: .utf8)
        roots.additional = [repo]
        let r = scan()
        XCTAssertEqual(r.folders[repo.path]?.git, .checkout)
        XCTAssertEqual(r.folders[tree.path]?.git, .linked)
        XCTAssertEqual(r.folders[tree.path]?.branch, "demo")
        try "/wrong/.git".write(to: reverse, atomically: false, encoding: .utf8)
        roots.additional.append(tree)
        XCTAssertEqual(scan().folders[tree.path]?.git, .unresolved)
    }

    func testSymlinksOutsideRootsMalformedAndOversizeHeaders() throws {
        let outside = temp.appendingPathComponent("unselected")
        try makeDir(outside)
        let symlink = roots.documents.appendingPathComponent("alias")
        try fm.createSymbolicLink(at: symlink, withDestinationURL: outside)
        roots.additional = [symlink]
        try data(roots.codex.appendingPathComponent("sessions/one.jsonl"), ["type":"message","payload":["id":"never"]])
        let oversized = roots.codex.appendingPathComponent("sessions/two.jsonl")
        try Data(repeating: 65, count: 524290).write(to: oversized)
        try data(roots.codex.appendingPathComponent(".codex-global-state.json"), ["thread-project-assignments":["s":["projectId":"p","projectKind":"local"]],
          "electron-owner-value:thread-workspace-root-hints:fixture":["s":outside.path]])
        let r = scan()
        XCTAssertEqual(r.folders[symlink.path]?.presence,.link)
        XCTAssertEqual(r.folders[outside.path]?.presence,.uninspected)
        XCTAssertEqual(r.diagnostics.filter { $0.message.contains("Session header") }.count,2)
        XCTAssertNil(r.sessions["never"])
    }

    func testSizeAndExportNeverOverwritesOrWritesInsideAuditedData() throws {
        let folder = roots.documents.appendingPathComponent("ChatGPT/Size")
        try makeDir(folder)
        try Data(repeating: 1, count: 4097).write(to: folder.appendingPathComponent("payload"))
        roots.measure = true
        let r = scan()
        XCTAssertEqual(r.folders[folder.path]?.bytes,4097)
        let out = temp.appendingPathComponent("report.json")
        try r.writeReport(to: out, roots: roots)
        let original = try Data(contentsOf: out)
        XCTAssertThrowsError(try r.writeReport(to: out, roots: roots))
        XCTAssertEqual(try Data(contentsOf: out), original)
        XCTAssertThrowsError(try r.writeReport(to: folder.appendingPathComponent("report.json"), roots: roots))
        XCTAssertFalse(fm.fileExists(atPath: folder.appendingPathComponent("report.json").path))
    }

    func testMissingRootAndCorruptCatalogAreDiagnosed() throws {
        try Data("bad database".utf8).write(to: roots.codex.appendingPathComponent("broken.db"))
        roots.support = temp.appendingPathComponent("absent")
        let r = scan()
        XCTAssertTrue(r.diagnostics.contains { $0.path == roots.support.path })
        XCTAssertTrue(r.diagnostics.contains { $0.path.hasSuffix("broken.db") })
    }

    func testCancellationReturnsPartialInventory() {
        let r = Auditor.scan(roots, cancelled: { true })
        XCTAssertTrue(r.diagnostics.contains { $0.message.contains("cancelled") })
    }
    func testWALModeWithoutExistingSidecars() throws {
        let name = "checkpoint.sqlite"
        try fixtureDB(name) { db in
            try sql(db, "PRAGMA journal_mode=WAL; CREATE TABLE threads(id); INSERT INTO threads VALUES('saved');")
        }
        let source = roots.codex.appendingPathComponent(name)
        let before = try fm.contentsOfDirectory(atPath: roots.codex.path).sorted()
        let bytes = try Data(contentsOf: source)
        XCTAssertNotNil(scan().sessions["saved"])
        XCTAssertEqual(before, try fm.contentsOfDirectory(atPath: roots.codex.path).sorted())
        XCTAssertEqual(bytes, try Data(contentsOf: source))
    }

    func testLocalNamesAndGitDetailsNeverReachExport() throws {
        var r = Inventory()
        let p = "SENSITIVE-ID"
        r.record("/SENSITIVE-PATH", .registered, project: p)
        r.projects[p]?.name = "SENSITIVE-TITLE"
        r.folders["/SENSITIVE-PATH"]?.branch = "SENSITIVE-BRANCH"
        r.folders["/SENSITIVE-PATH"]?.gitCommon = "SENSITIVE-GITROOT"
        r.notice("Directory could not be listed.", "/SENSITIVE-DIAGNOSTIC")
        r.membership("SENSITIVE-SESSION", p, .dbMembership)
        let bytes = try r.redactedReport()
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("SENSITIVE"))
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes) as? [String:Any])
        let projects = try XCTUnwrap(json["projects"] as? [[String:Any]])
        XCTAssertEqual(projects.first?["folders"] as? [String], ["F1"])
    }

}


#if canImport(Testing)
import Testing

@Test func nestedProjectDiscovery() throws {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: base) }
    let root = base.appendingPathComponent("Developer")
    let project = root.appendingPathComponent("team/app")
    var config = Roots(codex: base.appendingPathComponent("state"), documents: base.appendingPathComponent("docs"),
                       support: base.appendingPathComponent("support"), additional: [root])
    config.measure = false
    for folder in [config.codex, config.documents, config.support, project.appendingPathComponent("App.xcodeproj")] {
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    for file in ["Package.swift", "Dockerfile", "node_modules/lib/package.json", ".hidden/Cargo.toml"] {
        let url = project.appendingPathComponent(file)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: url)
    }
    try fm.createSymbolicLink(at: root.appendingPathComponent("alias"), withDestinationURL: project)
    let inventory = Auditor.scan(config)
    let row = try #require(inventory.folders[project.path])
    #expect(row.evidence == [.swiftPackage, .docker, .xcode])
    #expect(row.projects.isEmpty)
    #expect(row.sessions.isEmpty)
    #expect(inventory.folders.keys.filter { $0.hasPrefix(root.path + "/") } == [project.path])
}

@Test func dependencyScopeAndPrivacy() throws {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: base) }
    let root = base.appendingPathComponent("code")
    let project = root.appendingPathComponent("app")
    var config = Roots(codex: base.appendingPathComponent("state"), documents: base.appendingPathComponent("docs"),
                       support: base.appendingPathComponent("support"), additional: [root])
    config.measure = false
    for folder in [config.codex, config.documents, config.support, project, root.appendingPathComponent("shared")] {
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    try fm.createSymbolicLink(at: project.appendingPathComponent("alias"), withDestinationURL: root)
    let files = [
        "package.json": #"{"dependencies":{"privateModule":"file:../shared","other":"file:../../outside","web":"https://secret@host/pkg"}}"#,
        "Package.swift": #".package(path: "missing")"#,
        "Package.resolved": #"{"pins":[{"identity":"library","state":{"version":"1.2.3"}}]}"#,
        "requirements.txt": "requests==2.0\n-r alias/private.txt\n-r extras.txt\n# comment"
    ]
    for (name, contents) in files {
        try Data(contents.utf8).write(to: project.appendingPathComponent(name))
    }
    let inventory = Auditor.scan(config)
    let row = try #require(inventory.folders[project.path])
    #expect(row.dependencies.count == 8)
    #expect(row.dependencies.contains("Package.resolved · library 1.2.3"))
    #expect(!row.dependencies.joined().contains("secret"))
    #expect(row.externalReferences.count == 2)
    #expect(row.uncheckedReferences == [base.path + "/outside", project.path + "/alias/private.txt"])
    #expect(Set(row.missingReferences) == [project.path + "/missing", project.path + "/extras.txt"])
    let report = try inventory.redactedReport()
    #expect(!String(decoding: report, as: UTF8.self).contains("privateModule"))
    try Data("{".utf8).write(to: project.appendingPathComponent("package.json"))
    let updated = Auditor.scan(config)
    #expect(updated.diagnostics.count > inventory.diagnostics.count)
}

@Test func migrationCheckIncludesEveryRoot() throws {
    var inventory = Inventory()
    inventory.membership("session", "project", .assignment)
    let empty = try #require(inventory.projects["project"])
    #expect(inventory.migrationCheck(for: empty) == .noRoots)
    for path in ["/first", "/second"] {
        inventory.record(path, .registered, project: "project")
        inventory.folders[path]?.presence = .directory
        inventory.folders[path]?.git = .absent
    }
    let project = try #require(inventory.projects["project"])
    #expect(inventory.migrationCheck(for: project) == .noKnownIssues)
    inventory.folders["/first"]?.externalReferences = ["/shared"]
    #expect(inventory.migrationCheck(for: project) == .review)
    inventory.folders["/second"]?.missingReferences = ["/second/library"]
    #expect(inventory.migrationCheck(for: project) == .missing)
}

@Test func localMigrationFindings() throws {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: base) }
    let root = base.appendingPathComponent("app")
    var config = Roots(codex: base.appendingPathComponent("state"), documents: base.appendingPathComponent("docs"),
                       support: base.appendingPathComponent("support"), additional: [root])
    config.measure = false
    let module = root.appendingPathComponent("node_modules/@test/pkg")
    for folder in [config.codex, config.documents, config.support, module] {
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    let manifest = ["dependencies": ["@test/pkg": "^1", "other": "file:" + module.path]]
    try JSONSerialization.data(withJSONObject: manifest).write(to: root.appendingPathComponent("package.json"))
    try Data(#"{"name":"@test/pkg","version":"1.2.3"}"#.utf8).write(to: module.appendingPathComponent("package.json"))
    let binary = root.appendingPathComponent("native.node")
    try (Data([0xcf, 0xfa, 0xed, 0xfe, 12, 0, 0, 1]) + Data(count: 24)).write(to: binary)
    let audit = Auditor.scan(config)
    let row = try #require(audit.folders[root.path])
    #expect(row.installedModules == ["@test/pkg · 1.2.3"])
    #expect(row.unverifiedModules == ["other"])
    #expect(row.absoluteReferences == [module.path])
    #expect(row.architectureWarnings == ["native.node · arm64"])
    #expect(row.requiresMigrationReview)
    #expect(row.toolPaths.count + row.toolsNotFound.count == 2)
    let executable = try #require(Bundle(for: InventoryTests.self).executableURL)
    let slices = LocalFiles.binarySlices(executable)
    #expect(slices.contains("arm64") || slices.contains("x86_64"))
    try Data([0xca, 0xfe, 0xba, 0xbe, 255, 255, 255, 255]).write(to: binary)
    #expect(LocalFiles.binarySlices(binary).isEmpty)
}

@Test func projectArchiveRoundTrip() throws {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: base) }
    let source = base.appendingPathComponent("source")
    let archive = base.appendingPathComponent("demo.zip")
    let restored = base.appendingPathComponent("restored")
    for name in ["Sources/Äpp.swift", ".env.local", ".git/HEAD", ".git/config", ".git/objects/ab/test", "node_modules/pkg/index.js"] {
        let file = source.appendingPathComponent(name)
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(name.utf8).write(to: file)
    }
    try fm.createSymbolicLink(at: source.appendingPathComponent("link"), withDestinationURL: base)
    var folder = Folder(path: source.path)
    folder.presence = .directory
    folder.git = .checkout
    folder.dependencies = ["example 1.0"]
    _ = try ProjectArchive.export(folder, to: archive, history: false)
    let verifier = Process()
    verifier.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
    verifier.arguments = ["-tqq", archive.path]
    try verifier.run()
    verifier.waitUntilExit()
    #expect(verifier.terminationStatus == 0)
    try ProjectArchive.restore(archive, to: restored)
    let payload = restored.appendingPathComponent("Project/Sources/Äpp.swift")
    #expect(try Data(contentsOf: payload) == Data("Sources/Äpp.swift".utf8))
    for name in ["Project/.env.local", "Project/link", "Project/node_modules", "Project/.git", "GitHistory"] {
        #expect(!fm.fileExists(atPath: restored.appendingPathComponent(name).path))
    }
    #expect(throws: (any Error).self) { try ProjectArchive.restore(archive, to: restored) }
    #expect(throws: (any Error).self) { try ProjectArchive.export(folder, to: archive, history: false) }
    let withGit = base.appendingPathComponent("history.zip")
    _ = try ProjectArchive.export(folder, to: withGit, history: true)
    let other = base.appendingPathComponent("other")
    try ProjectArchive.restore(withGit, to: other)
    #expect(fm.fileExists(atPath: other.appendingPathComponent("GitHistory/HEAD").path))
    #expect(!fm.fileExists(atPath: other.appendingPathComponent("GitHistory/config").path))
    var bytes = try Data(contentsOf: archive)
    bytes[35] ^= 1
    try bytes.write(to: archive)
    let rejected = base.appendingPathComponent("rejected")
    #expect(throws: (any Error).self) { try ProjectArchive.restore(archive, to: rejected) }
    #expect(!fm.fileExists(atPath: rejected.path))
    for path in ["Project/../escape", "/absolute", "Project/.git/config", "Project//file"] {
        #expect(!ProjectArchive.validPath(path))
    }
}

@Test func migrationFolderRoundTrip() throws {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: base) }
    let roots = ["one/app", "two/app"].map { base.appendingPathComponent($0) }
    let extra = base.appendingPathComponent("common.txt")
    let payload = Data(repeating: 17, count: 2_100_000)
    for root in roots {
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try payload.write(to: root.appendingPathComponent("main.bin"))
        try Data().write(to: root.appendingPathComponent(".env"))
    }
    try Data("common".utf8).write(to: extra)
    var folders = roots.map { Folder(path: $0.path) }
    folders[0].externalReferences = [extra.path]
    let bundle = base.appendingPathComponent("migration")
    let restored = base.appendingPathComponent("restored")
    let report = try MigrationBundle.export(folders, extras: [extra.path], to: bundle)
    #expect(report.files.count == 3)
    #expect(report.skipped == 2)
    #expect(try MigrationBundle.inspect(bundle).machine == MigrationBundle.machine)
    try MigrationBundle.restore(bundle, to: restored)
    #expect(try Data(contentsOf: restored.appendingPathComponent("Project/Projects/2-app/main.bin")) == payload)
    #expect(fm.fileExists(atPath: restored.appendingPathComponent("Project/External/3-common.txt").path))
    #expect(throws: (any Error).self) { try MigrationBundle.restore(bundle, to: restored) }
    try Data().write(to: bundle.appendingPathComponent("Project/Projects/1-app/main.bin"))
    let rejected = base.appendingPathComponent("rejected")
    #expect(throws: (any Error).self) { try MigrationBundle.restore(bundle, to: rejected) }
    #expect(!fm.fileExists(atPath: rejected.path))
}

@Test func migrationBeyondZIPLimit() throws {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: base) }
    let root = base.appendingPathComponent("large")
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    let file = root.appendingPathComponent("resource")
    let size: UInt64 = 129 * 1024 * 1024
    try Data().write(to: file)
    let handle = try FileHandle(forWritingTo: file)
    try handle.truncate(atOffset: size)
    try handle.close()
    let bundle = base.appendingPathComponent("bundle")
    let destination = base.appendingPathComponent("result")
    _ = try MigrationBundle.export([Folder(path: root.path)], extras: [], to: bundle)
    try MigrationBundle.restore(bundle, to: destination)
    let restored = destination.appendingPathComponent("Project/Projects/1-large/resource")
    #expect(LocalFiles.statAt(restored.path)?.st_size == Int64(size))
}

@Test func activeConversationBranchAndMigration() throws {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: base) }
    let root = base.appendingPathComponent("app")
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    try Data().write(to: root.appendingPathComponent("main.swift"))
    let json = base.appendingPathComponent("conversations.json")
    let content = """
    [{"title":"Example","current_node":"reply","mapping":{
      "prompt":{"message":{"author":{"role":"user"},"content":{"content_type":"text","parts":["Private question"]}}},
      "hidden":{"parent":"prompt","message":{"author":{"role":"user"},"metadata":{"is_visually_hidden_from_conversation":true},"content":{"content_type":"text","parts":["hidden"]}}},
      "old":{"parent":"prompt","message":{"author":{"role":"assistant"},"content":{"content_type":"text","parts":["discarded"]}}},
      "reply":{"parent":"hidden","message":{"author":{"role":"assistant"},"content":{"content_type":"text","parts":["Answer"]}}}
    }}]
    """
    try Data(content.utf8).write(to: json)
    let chats = try ArchivedChat.chatGPT(json)
    let chat = try #require(chats.first)
    #expect(chat.messages.map(\.text) == ["Private question", "Answer"])
    #expect(chat.matches("QUESTION"))
    #expect(!chat.matches("discarded"))
    let bundle = base.appendingPathComponent("transfer")
    let restored = base.appendingPathComponent("restored")
    _ = try MigrationBundle.export([Folder(path: root.path)], extras: [], chats: chats, to: bundle)
    try MigrationBundle.restore(bundle, to: restored)
    let md = restored.appendingPathComponent("Project/Conversations/1.md")
    #expect(try String(contentsOf: md, encoding: .utf8) == chat.markdown)
    try Data(content.replacingOccurrences(of: "\"parent\":\"hidden\"", with: "\"parent\":\"reply\"").utf8).write(to: json)
    #expect(throws: (any Error).self) { try ArchivedChat.chatGPT(json) }
}

@Test func codexConversationRequiresMatchingHeader() throws {
    let fm = FileManager.default
    let home = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: home) }
    let url = home.appendingPathComponent("sessions/log.jsonl")
    try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let text = """
    {"type":"session_meta","payload":{"id":"abc"}}
    {"type":"response_item","payload":{"type":"message","role":"developer","content":[{"type":"input_text","text":"internal"}]}}
    {"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"private prompt"}]}}
    {"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"reply"}]}}
    """
    try Data(text.utf8).write(to: url)
    var audit = Inventory()
    audit.record("/example", .registered, project: "project")
    audit.membership("abc", "project", .assignment)
    var session = try #require(audit.sessions["abc"])
    session.logs.insert(url.path)
    let chat = try ArchivedChat.codex(url, session: session, inventory: audit, home: home)
    #expect(chat.roots == ["/example"])
    #expect(chat.messages.map(\.text) == ["private prompt", "reply"])
    let report = try audit.redactedReport()
    #expect(!String(decoding: report, as: UTF8.self).contains("private prompt"))
    try Data(text.replacingOccurrences(of: "abc", with: "other").utf8).write(to: url)
    #expect(throws: (any Error).self) { try ArchivedChat.codex(url, session: session, inventory: audit, home: home) }
}

@Test func duplicateProjectsAndRevisions() throws {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: base) }
    let roots = ["a", "b", "c"].map { base.appendingPathComponent($0) }
    let old = Date(timeIntervalSinceNow: -200 * 86400)
    for (index, root) in roots.enumerated() {
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        for (name, contents) in [("shared", "abc"), ("main", index == 2 ? "two" : "one"), (".env", UUID().uuidString)] {
            let url = root.appendingPathComponent(name)
            try Data(contents.utf8).write(to: url)
            if index == 0 && name != ".env" {
                try fm.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
            }
        }
    }
    try Data("new".utf8).write(to: roots[2].appendingPathComponent("extra"))
    let report = try DuplicateReport.analyze(roots.map(\.path))
    #expect(report.projects.map { $0.files.keys.sorted() } == [["main","shared"],["main","shared"],["extra","main","shared"]])
    #expect(report.projects.filter(\.inactive).map(\.id) == [roots[0].path])
    #expect(report.comparisons.filter(\.identical).count == 1)
    #expect(report.comparisons.filter(\.possibleVersion).count == 2)
    #expect(report.comparisons.last?.changed == ["main"])
    #expect(report.comparisons.last?.rightOnly == ["extra"])
    #expect(report.redundantBytes == 9)
    #expect(report.duplicates.count == 2)
    try fm.createSymbolicLink(at: roots[1].appendingPathComponent("alias"), withDestinationURL: roots[0])
    let partial = try DuplicateReport.analyze([roots[0].path, roots[1].path])
    #expect(partial.projects.last?.incomplete == true)
    #expect(partial.comparisons.isEmpty)
}

@Test func duplicateHardLinksAndEmptyFiles() throws {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: base) }
    try fm.createDirectory(at: base, withIntermediateDirectories: true)
    let file = base.appendingPathComponent("original")
    try Data("payload".utf8).write(to: file)
    try fm.linkItem(at: file, to: base.appendingPathComponent("link"))
    for name in ["empty1", "empty2"] { try Data().write(to: base.appendingPathComponent(name)) }
    let report = try DuplicateReport.analyze([base.path])
    #expect(report.duplicates.isEmpty)
    #expect(report.redundantBytes == 0)
    #expect(report.projects.first?.files.count == 4)
}

import CryptoKit

@Test func diskUsageSeparatesGitAndOldBuilds() throws {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: base) }
    let project = base.appendingPathComponent("app")
    let xcode = base.appendingPathComponent("Xcode")
    let old = Date(timeIntervalSinceNow: -200 * 86400)
    for (name, count) in [("app/.git/objects/pack/test.pack", 31), ("app/.git/lfs/objects/blob", 19),
                          ("app/build/Release/My.app/Contents/MacOS/My", 61), ("app/releases/v1.zip", 71),
                          ("app/main", 21), ("Xcode/DerivedData/App-123/Build/file", 50),
                          ("Xcode/Archives/2025-01-01/App.xcarchive/Info.plist", 27)] {
        let url = base.appendingPathComponent(name)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 1, count: count).write(to: url)
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
    }
    try fm.createDirectory(at: project.appendingPathComponent(".git/refs"), withIntermediateDirectories: true)
    try Data("ref: refs/heads/main".utf8).write(to: project.appendingPathComponent(".git/HEAD"))
    var index = Data([68, 73, 82, 67, 0, 0, 0, 2, 0, 0, 0, 1])
    index.append(Data(count: 60))
    index.append(contentsOf: [0, 4])
    index.append(Data("main".utf8))
    index.append(Data(count: 6))
    index.append(contentsOf: Insecure.SHA1.hash(data: index))
    try index.write(to: project.appendingPathComponent(".git/index"))
    var roots = Roots(codex: base.appendingPathComponent("state"), documents: base.appendingPathComponent("docs"),
                      support: base.appendingPathComponent("support"), additional: [project])
    roots.xcodeStorage = xcode
    let audit = Auditor.scan(roots)
    let usage = try #require(audit.folders[project.path]?.usage)
    #expect(usage.files.first(where: { $0.id == "main" })?.tracked == true)
    #expect(usage.files.first(where: { $0.id == "releases/v1.zip" })?.tracked == false)
    #expect(usage.packs == 31)
    #expect(usage.lfs == 19)
    #expect(usage.artifacts["build/Release/My.app"]?.bytes == 61)
    #expect(usage.artifacts["releases/v1.zip"]?.latest.timeIntervalSinceNow ?? 0 < -180 * 86400)
    #expect(audit.xcodeUsage.first?.usage.artifacts["App-123"]?.bytes == 50)
    #expect(audit.xcodeUsage.last?.usage.artifacts["2025-01-01/App.xcarchive"]?.bytes == 27)
    index[10] ^= 1
    #expect(DiskUsage.indexPaths(index) == nil)
    #expect(!String(decoding: try audit.redactedReport(), as: UTF8.self).contains("v1.zip"))
}

@Test func incrementalSnapshotsAndRecovery() throws {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: base) }
    let source = base.appendingPathComponent("project")
    let store = base.appendingPathComponent("backups")
    for url in [source, store] { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
    let file = source.appendingPathComponent("work")
    try Data("version one".utf8).write(to: file)
    try Data("private".utf8).write(to: source.appendingPathComponent(".env"))
    var folder = Folder(path: source.path)
    folder.presence = .directory
    #expect(try MigrationBundle.backup([folder], store: store) == 1)
    let versions = try MigrationBundle.history(store)
    let first = try #require(versions.first)
    #expect(try MigrationBundle.backup([folder], store: store) == 0)
    try Data("version two".utf8).write(to: file)
    #expect(try MigrationBundle.backup([folder], store: store) == 1)
    let history = try MigrationBundle.history(store)
    #expect(history.count == 3)
    let stored = try MigrationBundle.storageBytes(store, versions: history)
    #expect(stored == history.reduce(Int64(0)) { $0 + $1.bytes } + 22)
    let target = base.appendingPathComponent("restored")
    try MigrationBundle.verifyVersion(first.id)
    try MigrationBundle.verifyVersion(first.id, restoreTo: target)
    #expect(try Data(contentsOf: target.appendingPathComponent("Project/Projects/1-project/work")) == Data("version one".utf8))
    #expect(!fm.fileExists(atPath: target.appendingPathComponent("Project/Projects/1-project/.env").path))
    for object in try fm.contentsOfDirectory(at: store.appendingPathComponent("objects"), includingPropertiesForKeys: nil) {
        try Data().write(to: object)
    }
    #expect(throws: (any Error).self) { try MigrationBundle.verifyVersion(first.id) }
    #expect(throws: (any Error).self) { try MigrationBundle.backup([folder], store: source) }
}

@Test func gitHistoryIncludesRemovedAndReplacedFiles() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    func git(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.currentDirectoryURL = root
        process.environment = ["PATH": "/usr/bin:/bin", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"]
        process.arguments = ["-c", "user.name=Fixture", "-c", "user.email=test@example.invalid",
                             "-c", "core.hooksPath=/dev/null"] + arguments
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
    }
    try git(["init", "-q"])
    let removed = root.appendingPathComponent("old release.zip")
    let changed = root.appendingPathComponent("main")
    try Data(repeating: 65, count: 20000).write(to: removed)
    try Data("first".utf8).write(to: changed)
    try git(["add", "."])
    try git(["commit", "-qm", "first"])
    try fm.removeItem(at: removed)
    try Data("second".utf8).write(to: changed)
    try git(["commit", "-qam", "second"])
    try git(["repack", "-ad"])
    var folder = Folder(path: root.path)
    _ = LocalFiles.inspectGit(root, allowed: [root], row: &folder)
    let report = try GitHistoryReport.analyze(folder)
    #expect(report.count == 3)
    #expect(report.largest.first?.path == "old release.zip")
    #expect(report.largest.first?.state == .absent)
    #expect(report.largest.contains { $0.state == .previous && $0.path == "main" })
    #expect(report.largest.contains { $0.state == .current && $0.bytes == 6 })
    #expect(report.historicalBytes > 0)
}

@Test func buildReviewRechecksWholeTree() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: root) }
    let release = root.appendingPathComponent("build/Release")
    let app = release.appendingPathComponent("Example.app")
    try fm.createDirectory(at: app, withIntermediateDirectories: true)
    let executable = app.appendingPathComponent("Example")
    for url in [executable, release.appendingPathComponent("notes")] {
        try Data("old".utf8).write(to: url)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -100 * 86400)], ofItemAtPath: url.path)
    }
    var budget = 100
    var usage = DiskUsage()
    let (_, partial) = LocalFiles.measure(root, usage: &usage, remaining: &budget, cancelled: { false })
    let row = try #require(usage.artifacts["build/Release"])
    #expect(row.bytes == 6)
    #expect(usage.artifacts["build/Release/Example.app"]?.bytes == 3)
    var item = DiskUsage.Artifact(id: release.path, bytes: row.bytes, latest: row.latest,
                                  signature: row.signature, fileCount: row.fileCount, complete: !partial)
    try item.validateForTrash()
    item.complete = false
    #expect(throws: (any Error).self) { try item.validateForTrash() }
    item.complete = true
    try Data("new".utf8).write(to: executable)
    #expect(throws: (any Error).self) { try item.validateForTrash() }
    #expect(fm.fileExists(atPath: executable.path))
}

@Test func dashboardMetricsAvoidNestedDoubleCounting() throws {
    var inventory = Inventory()
    let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
    for (path, bytes) in [("/work/app", 200), ("/work/app/module", 100), ("/work/resources", 50)] {
        inventory.record(path, .registered, project: "app")
        inventory.folders[path]?.bytes = Int64(bytes)
    }
    inventory.folders["/work/app/module"]?.usage.latestChange = timestamp
    let project = try #require(inventory.projects["app"])
    let metrics = inventory.metrics(for: project)
    #expect(metrics.bytes == 250)
    #expect(metrics.date == timestamp)
    inventory.folders["/work/app"]?.bytes = nil
    #expect(inventory.metrics(for: project).bytes == 150)
    #expect(inventory.metrics(for: Project(id: "unknown")).bytes == nil)
}

@Test func independentAppStorageAndCleanupProtection() throws {
    let fm = FileManager.default
    let home = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: home) }
    let library = home.appendingPathComponent("Library")
    var roots = Roots(codex: home.appendingPathComponent(".codex"), documents: home.appendingPathComponent("docs"),
                      support: library.appendingPathComponent("Application Support"))
    roots.appLibrary = library
    let old = Date(timeIntervalSinceNow: -45 * 86400)
    for (path, bytes) in [(".codex/sessions/active.jsonl", 11), (".codex/worktrees/project/build.log", 13),
                          ("Library/Application Support/Codex Migration Backups/old", 7),
                          ("Library/Caches/com.openai.chat/Cache.db", 21),
                          ("Library/Caches/com.openai.chat/item.cache", 31),
                          ("Library/Caches/Codex/Default/Cache/Cache_Data/blob", 51),
                          ("Library/Logs/com.openai.codex/2025/01/old.log", 20),
                          ("Library/Caches/com.openai.atlas/item.cache", 999)] {
        let file = home.appendingPathComponent(path)
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0, count: bytes).write(to: file)
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: file.path)
    }
    let cache = library.appendingPathComponent("Caches/com.openai.chat")
    try fm.linkItem(at: cache.appendingPathComponent("Cache.db"), to: cache.appendingPathComponent("second.db"))
    try fm.createSymbolicLink(at: cache.appendingPathComponent("link.cache"), withDestinationURL: home)
    try Data("new".utf8).write(to: cache.appendingPathComponent("new.tmp"))
    let report = AppStorageReport.scan(roots, cancelled: { false })
    #expect(!report.partial)
    #expect(report.sample(at: Date()).bytes(.chat) == 55)
    #expect(report.sample(at: Date()).bytes(.codex) == 102)
    #expect(report.buckets["Codex.cache"]?.oldCache.values.reduce(0, +) == 51)
    #expect(report.candidates.map(\.bytes) == [31, 20])
    let first = try #require(report.candidates.first)
    try first.validate()
    try Data("updated".utf8).write(to: URL(fileURLWithPath: first.id))
    #expect(throws: (any Error).self) { try first.validate() }
    roots.measure = false
    #expect(Auditor.scan(roots).appStorage == nil)
}

@Test func storageHistoryIsBoundedAndScopeSpecific() throws {
    let name = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    var report = AppStorageReport()
    for index in 0...31 {
        _ = report.history(at: Date(timeIntervalSince1970: Double(index)), defaults: defaults)
    }
    let date = Date(timeIntervalSince1970: 31)
    #expect(report.history(at: date, defaults: defaults).count == 30)
    report.skipped.insert("/private/fixture")
    report.partial = true
    #expect(report.history(at: date, defaults: defaults).count == 1)
    report.interrupted = true
    #expect(report.history(at: date, defaults: defaults).isEmpty)
}

@Test func codexCacheReviewRejectsChangedAndUnexpectedData() throws {
    let fm = FileManager.default
    let library = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: library) }
    let profile = library.appendingPathComponent("Caches/Codex/Default")
    let root = profile.appendingPathComponent("Cache")
    let data = root.appendingPathComponent("Cache_Data")
    try fm.createDirectory(at: data, withIntermediateDirectories: true)
    let entry = data.appendingPathComponent("1234567890abcdef_0")
    try Data("abc".utf8).write(to: entry)
    let snapshot = try CodexCache.inspect(root.path, library: library)
    #expect(snapshot.bytes == 3)
    #expect(try CodexCache.inspect(root.path, library: library) == snapshot)
    try Data("xyz".utf8).write(to: entry, options: .atomic)
    #expect(try CodexCache.inspect(root.path, library: library) != snapshot)
    #expect(CodexCache.allowed(profile.appendingPathComponent("Partitions/sample/Code Cache").path, library: library))
    for path in ["Partitions", "Partitions/../Cache", "Session Storage", "Cache/Cache_Data", "Cookies"] {
        #expect(!CodexCache.allowed(profile.path + "/" + path, library: library))
    }
    let other = data.appendingPathComponent("auth.json")
    try Data().write(to: other)
    #expect(throws: (any Error).self) { try CodexCache.inspect(root.path, library: library) }
    try fm.removeItem(at: other)
    try fm.createSymbolicLink(at: data.appendingPathComponent("index"), withDestinationURL: entry)
    #expect(throws: (any Error).self) { try CodexCache.inspect(root.path, library: library) }
    #expect(fm.fileExists(atPath: entry.path))
}
#endif
