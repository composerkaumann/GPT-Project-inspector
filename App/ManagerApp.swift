import SwiftUI
import UniformTypeIdentifiers

@main
struct ManagerApp: App {
    var body: some Scene {
        Window("Chap", id: "inventory") {
            ManagerView().frame(minWidth: 910, minHeight: 580)
        }
        .defaultSize(width: 1160, height: 740)
    }
}

enum Page: String, CaseIterable, Identifiable {
    case appStorage = "ChatGPT & Codex"
    case disk = "Disk Usage", backups = "Backups"
    case duplicates = "Duplicates"
    case conversations = "Conversations"
    case migration = "Migration Assistant"
    case overview = "Overview", projects = "Projects", sessions = "Sessions", folders = "Folders"
    case unmatched = "Unmatched folders", diagnostics = "Diagnostics", locations = "Scan locations"
    var id: Self { self }
    var title: String {
        switch self {
        case .appStorage: String(localized: "ChatGPT & Codex Storage")
        case .disk: String(localized: "Disk Usage")
        case .backups: String(localized: "Backups")
        case .duplicates: String(localized: "Duplicates")
        case .conversations: String(localized: "Conversations")
        case .migration: String(localized: "Migration Assistant")
        case .overview: String(localized: "Overview")
        case .projects: String(localized: "Projects")
        case .sessions: String(localized: "Sessions")
        case .folders: String(localized: "Folders")
        case .unmatched: String(localized: "Unmatched folders")
        case .diagnostics: String(localized: "Diagnostics")
        case .locations: String(localized: "Scan locations")
        }
    }
    var icon: String {
        switch self {
        case .appStorage: return "externaldrive.badge.checkmark"
        case .disk: return "internaldrive"
        case .backups: return "clock.arrow.circlepath"
        case .duplicates: return "doc.on.doc"
        case .conversations: return "bubble.left.and.bubble.right"
        case .migration: return "externaldrive"
        case .overview: return "square.grid.2x2"
        case .projects: return "rectangle.stack"
        case .sessions: return "clock"
        case .folders: return "folder"
        case .unmatched: return "folder.badge.questionmark"
        case .diagnostics: return "stethoscope"
        case .locations: return "slider.horizontal.3"
        }
    }
}

@MainActor
final class AuditModel: ObservableObject {
    @Published var chats = [ArchivedChat]()
    @Published var activeChat: UUID?
    @Published var roots = Roots.current
    @Published var storageHistory = [AppStorageReport.Sample]()
    @Published var backupFolder: URL?
    @Published var backupRoots = Set<String>()
    @Published var backupHours = 0
    @Published var backupStatus = ""
    @Published var backupBytes: Int64?
    @Published var versions = [MigrationBundle.Version]()
    @Published var historyReport: GitHistoryReport?
    @Published var historyPath = ""
    @Published var historyFailure: String?
    @Published var duplicateReport: DuplicateReport?
    @Published var inventory: Inventory? {
        didSet { duplicateReport = nil; historyReport = nil; historyPath = ""; historyFailure = nil }
    }
    @Published var running = false
    @Published var status = ""
    @Published var error: String?
    @Published var transferResult: String?
    private var job: Task<Void, Never>?

    func scan() {
        guard !running else { return }
        let config = roots
        running = true; status = String(localized: "Starting audit")
        job = Task.detached(priority: .userInitiated) {
            let value = Auditor.scan(config, cancelled: { Task.isCancelled }) { message in
                Task { @MainActor in if self.running { self.status = localizedAuditMessage(message) } }
            }
            await MainActor.run {
                self.storageHistory = value.appStorage?.history(at: value.date) ?? []
                self.inventory = value; self.running = false; self.status = ""; self.job = nil
            }
        }
    }
    func readHistory(_ folder: Folder) {
        guard !running else { return }
        running = true
        status = String(localized: "Reading local Git objects")
        historyReport = nil
        historyFailure = nil
        historyPath = folder.path
        job = Task.detached(priority: .utility) {
            let result = Result { try GitHistoryReport.analyze(folder) }
            let cancelled = Task.isCancelled
            await MainActor.run {
                self.running = false
                self.job = nil
                self.status = ""
                if cancelled { self.historyPath = ""; return }
                switch result {
                case .success(let report): self.historyReport = report
                case .failure(let error): self.historyFailure = error.localizedDescription
                }
            }
        }
    }

    static var codexRunning: Bool {
        NSWorkspace.shared.runningApplications.contains { app in
            let bundle = app.bundleIdentifier?.lowercased() ?? ""
            let name = app.localizedName?.lowercased() ?? ""
            return bundle == "com.openai.codex" || bundle.hasPrefix("com.openai.codex.helper") ||
                name == "codex" || name.hasPrefix("codex helper") ||
                app.executableURL?.path.contains("/Codex.app/Contents/") == true
        }
    }

    func trashCache(_ cache: CodexCache) {
        guard !running, let library = Roots.current.appLibrary else { return }
        running = true
        status = String(localized: "Rechecking cache")
        job = Task.detached(priority: .utility) {
            do {
                let fresh = try CodexCache.inspect(cache.id, library: library)
                guard fresh == cache else { throw DiskUsage.Artifact.ReviewError.changed }
                try Task.checkCancellation()
                try await MainActor.run {
                    try Task.checkCancellation()
                    guard !Self.codexRunning else { throw CacheError.running }
                    try FileManager.default.trashItem(at: URL(fileURLWithPath: cache.id), resultingItemURL: nil)
                    self.job = nil
                    self.running = false
                    self.scan()
                }
            } catch {
                await MainActor.run {
                    self.job = nil
                    self.running = false
                    if !(error is CancellationError) { self.error = error.localizedDescription }
                }
            }
        }
    }

    func trashStorageFile(_ file: AppStorageReport.Candidate) {
        guard !running, inventory?.appStorage?.candidates.contains(where: { $0.id == file.id }) == true else { return }
        do {
            try file.validate()
            try FileManager.default.trashItem(at: URL(fileURLWithPath: file.id), resultingItemURL: nil)
            scan()
        } catch { self.error = error.localizedDescription }
    }

    func trashArtifact(_ item: DiskUsage.Artifact) {
        guard !running else { return }
        running = true
        status = String(localized: "Rechecking selected build")
        job = Task.detached(priority: .userInitiated) {
            do {
                try item.validateForTrash()
                try Task.checkCancellation()
                try FileManager.default.trashItem(at: URL(fileURLWithPath: item.id), resultingItemURL: nil)
                await MainActor.run {
                    self.running = false
                    self.job = nil
                    self.scan()
                }
            } catch {
                await MainActor.run {
                    self.running = false
                    self.job = nil
                    self.status = ""
                    if !(error is CancellationError) { self.error = error.localizedDescription }
                }
            }
        }
    }

    func analyzeDuplicates(_ paths: [String]) {
        guard !running else { return }
        duplicateReport = nil
        running = true
        status = String(localized: "Comparing files with SHA-256")
        job = Task.detached(priority: .utility) {
            let report = try? DuplicateReport.analyze(paths)
            let cancelled = Task.isCancelled
            await MainActor.run {
                if !cancelled { self.duplicateReport = report }
                self.running = false
                self.status = ""
                self.job = nil
            }
        }
    }

    func refreshVersions() {
        guard let store = backupFolder else { return }
        Task {
            do {
                let (list, bytes) = try await Task.detached {
                    let versions = try MigrationBundle.history(store)
                    return (versions, try MigrationBundle.storageBytes(store, versions: versions))
                }.value
                if backupFolder == store { versions = list; backupBytes = bytes }
            } catch { backupStatus = error.localizedDescription }
        }
    }

    func runBackup() {
        guard !running, let store = backupFolder, !backupRoots.isEmpty else { return }
        let rows = projectCandidates.filter { backupRoots.contains($0.path) }
        guard rows.count == backupRoots.count else {
            backupStatus = String(localized: "Selected sources unavailable. Run an audit and reselect the folders.")
            return
        }
        running = true
        status = String(localized: "Backing up selected folders")
        job = Task.detached(priority: .utility) {
            let message: String
            do {
                let added = try MigrationBundle.backup(rows, store: store)
                message = String(localized: "Backup finished. New file contents stored: \(added).")
            } catch is CancellationError { message = String(localized: "Backup cancelled.") }
            catch { message = error.localizedDescription }
            await MainActor.run {
                self.running = false
                self.status = ""
                self.job = nil
                self.backupStatus = message
                self.refreshVersions()
            }
        }
    }

    func cancel() { job?.cancel() }

    func pick(_ edit: (URL) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.prompt = String(localized: "Select Folder")
        if panel.runModal() == .OK, let url = panel.url {
            edit(url.standardizedFileURL); inventory = nil
        }
    }

    func loadChats(_ read: @escaping @Sendable () throws -> [ArchivedChat]) {
        guard !running else { return }
        running = true
        status = String(localized: "Reading conversations")
        job = Task.detached(priority: .userInitiated) {
            let result = Result { try read() }
            let cancelled = Task.isCancelled
            await MainActor.run {
                self.running = false
                self.job = nil
                self.status = ""
                guard !cancelled else { return }
                switch result {
                case .success(let chats):
                    self.chats.append(contentsOf: chats)
                    self.activeChat = chats.first?.id
                case .failure:
                    self.transferResult = String(localized: "No readable conversation. Check the file format, scan scope and size limit.")
                }
            }
        }
    }

    func restoreProject() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.zip]
        panel.message = String(localized: "Choose a project ZIP made by this app from a trusted source.")
        guard panel.runModal() == .OK, let archive = panel.url else { return }
        let target = NSOpenPanel()
        target.canChooseFiles = false
        target.canChooseDirectories = true
        target.message = String(localized: "Choose a parent folder. A new folder will be created for the restored project.")
        guard target.runModal() == .OK, let parent = target.url else { return }
        let destination = parent.appendingPathComponent(archive.deletingPathExtension().lastPathComponent + "-restored")
        transfer(String(localized: "Verifying and restoring project")) {
            try ProjectArchive.restore(archive, to: destination)
            return String(localized: "Restored to \(destination.path). Open the Project folder to review the files.")
        }
    }

    func archiveProject(_ folder: Folder, history: Bool) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.zip]
        panel.nameFieldStringValue = URL(fileURLWithPath: folder.path).lastPathComponent + ".zip"
        panel.message = String(localized: "Save outside the project. The ZIP is unencrypted and may contain private data.")
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        transfer(String(localized: "Creating project ZIP")) {
            let skipped = try ProjectArchive.export(folder, to: destination, history: history)
            return String(localized: "Saved to \(destination.path). Skipped files or folders: \(skipped).")
        }
    }

    func transfer(_ title: String, operation: @escaping @Sendable () throws -> String) {
        guard !running else { return }
        running = true
        status = title
        job = Task.detached(priority: .userInitiated) {
            let message: String
            do { message = try operation() }
            catch is CancellationError { message = String(localized: "Transfer cancelled.") }
            catch { message = error.localizedDescription }
            await MainActor.run {
                self.transferResult = message
                self.job = nil
                self.status = ""
                self.running = false
            }
        }
    }

    func export() {
        guard let inventory else { return }
        let panel = NSSavePanel()
        panel.title = String(localized: "Export Redacted Audit")
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "audit-" + String(UUID().uuidString.prefix(8)) + ".json"
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        if panel.runModal() == .OK, let url = panel.url {
            do { try inventory.writeReport(to: url, roots: roots) }
            catch { self.error = error.localizedDescription }
        }
    }
}

struct ManagerView: View {
    @StateObject private var model = AuditModel()
    @State private var page: Page? = .overview
    @State private var query = ""
    @State private var selected: String?
    @State private var order = InventoryOrder.name
    @State private var diskFilter = ""
    @State private var dashboardSelection: String?
    private var audit: Inventory { model.inventory ?? Inventory() }

    var body: some View {
        NavigationSplitView {
            List(selection: $page) {
                Section("Inventory") { ForEach([Page.overview,.projects,.sessions,.conversations,.folders,.unmatched,.duplicates]) { item in nav(item) } }
                Section("Transfer") { nav(.migration); nav(.backups) }
                Section("Audit") { ForEach([Page.appStorage,.disk,.diagnostics,.locations]) { item in nav(item) } }
            }
            .navigationSplitViewColumnWidth(min: 166, ideal: 194)
            .safeAreaInset(edge: .bottom, alignment: .leading) {
                Label("Read-only audit", systemImage: "lock").font(.caption).foregroundStyle(.secondary).padding(16)
            }
        } detail: {
            VStack(spacing: 0) {
                if model.running {
                    HStack { ProgressView().controlSize(.small); Text(model.status); Spacer(); Button("Cancel") { model.cancel() } }
                        .font(.callout).padding(12)
                    Divider()
                }
                content
            }
            .navigationTitle((page ?? .overview).title)
            .toolbar {
                Button { model.scan() } label: { Label(model.inventory == nil ? String(localized: "Run Audit") : String(localized: "Refresh Audit"), systemImage: "arrow.clockwise") }
                    .disabled(model.running)
                Button { model.restoreProject() } label: { Label("Import Project", systemImage: "square.and.arrow.down") }
                    .disabled(model.running)
                Button { model.export() } label: { Label("Export Report", systemImage: "square.and.arrow.up") }
                    .disabled(model.inventory == nil || model.running)
            }
        }
        .task(id: model.backupHours) {
            let hours = model.backupHours
            guard hours > 0 else { return }
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(hours * 3600))
                    while model.running { try await Task.sleep(for: .seconds(30)) }
                } catch { return }
                model.runBackup()
            }
        }
        .environmentObject(model)
        .alert("Project transfer", isPresented: Binding(get: { model.transferResult != nil }, set: { _ in model.transferResult = nil })) {
            Button("OK") { model.transferResult = nil }
        } message: { Text(model.transferResult ?? "") }
        .onChange(of: page) { _, next in
            query = ""
            selected = next == .projects ? dashboardSelection : nil
            dashboardSelection = nil
            if next != .disk { diskFilter = "" }
        }
        .alert("Operation could not finish", isPresented: Binding(get: { model.error != nil }, set: { _ in model.error = nil })) {
            Button("OK") { model.error = nil }
        } message: { Text(model.error ?? "") }
    }
    private func nav(_ item: Page) -> some View { Label(item.title, systemImage: item.icon).tag(item) }

    @ViewBuilder private var content: some View {
        if page == .backups { BackupView() }
        else if page == .conversations { ConversationBrowser() }
        else if page == .migration { MigrationAssistant().id(model.inventory?.date) }
        else if page == .locations { locations }
        else if model.inventory == nil {
            ContentUnavailableView {
                Label("Audit this Mac", systemImage: "externaldrive.badge.magnifyingglass")
            } description: {
                Text("Find which local folders belong to a project, where a session worked, and which paths still need review.")
                    .frame(maxWidth: 410)
            } actions: {
                Button("Run Audit") { model.scan() }.buttonStyle(.borderedProminent).disabled(model.running)
                Button("Review Scan Locations") { page = .locations }
            }
        } else {
            switch page ?? .overview {
            case .overview: overview
            case .appStorage: AppStorageView(audit: audit).id(audit.date)
            case .disk: DiskBrowser(audit: audit, filter: diskFilter).id(audit.date)
            case .duplicates: DuplicateBrowser().id(audit.date)
            case .diagnostics: diagnostics
            default: inventoryList
            }
        }
    }

    private var overview: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                Label("Dashboard", systemImage: "square.grid.2x2.fill").font(.largeTitle.weight(.semibold))
                Text("Observed \(audit.date.formatted(date: .abbreviated, time: .standard))").foregroundStyle(.secondary)
                HStack(spacing: 12) {
                    stat(String(localized: "Projects"), audit.projects.count, .projects)
                    stat(String(localized: "Sessions"), audit.sessions.count, .sessions)
                    stat(String(localized: "Folders"), audit.folders.count, .folders)
                }
                Button { page = .appStorage } label: {
                    Label("ChatGPT & Codex Storage", systemImage: Page.appStorage.icon)
                    if let report = audit.appStorage {
                        Text(report.sample(at: audit.date).bytes(nil), format: .byteCount(style: .file))
                        if report.partial { Text("Partial") }
                    }
                }
                DashboardStorage(audit: audit) { path in
                    diskFilter = path
                    page = .disk
                }
                DashboardChecks(audit: audit) { id in
                    dashboardSelection = id
                    page = .projects
                }
                Button { page = .disk } label: {
                    Label("Disk usage, large Git files and old builds", systemImage: "internaldrive")
                }
                Button { page = .unmatched } label: {
                    Label("\(audit.folders.values.filter(\.candidate).count) unmatched folder candidates", systemImage: "folder.badge.questionmark")
                }
                Text("These folders have no matching project or session reference in the scanned sources. Missing history, a different account or an unavailable volume can explain a gap.")
                Divider()
                Label("Cloud coverage", systemImage: "icloud").font(.headline)
                Text("Cloud-only projects cannot be counted from this Mac. A cloud backing reference on a local project is shown in its details.")
                Button("View diagnostics (\(audit.diagnostics.count))") { page = .diagnostics }
                Text("Export creates a JSON report with per-report aliases, evidence types and sizes. Project names, paths, session IDs, branches and conversation text stay out of the file.")
                    .font(.callout).foregroundStyle(.secondary)
            }.frame(maxWidth: 800, alignment: .leading).padding(28)
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
    private func stat(_ label: String, _ number: Int, _ destination: Page) -> some View {
        Button { page = destination } label: {
            VStack(alignment: .leading, spacing: 8) {
                Label(label, systemImage: destination.icon).foregroundStyle(Color.accentColor)
                Text(number.formatted()).font(.system(size: 32, weight: .medium, design: .rounded)).monospacedDigit()
            }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
                .background(Color.accentColor.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
        }.buttonStyle(.plain)
    }

    private var locations: some View {
        Form {
            Section("Sources for this audit") {
                root(String(localized: "Codex state"), model.roots.codex) { model.roots.codex = $0 }
                root(String(localized: "Documents"), model.roots.documents) { model.roots.documents = $0 }
                root(String(localized: "Application Support"), model.roots.support) { model.roots.support = $0 }
            }
            Section("Additional project folders") {
                ForEach(model.roots.additional, id: \.path) { url in
                    HStack { Text(url.path).textSelection(.enabled); Spacer()
                        Button("Remove") { model.roots.additional.removeAll { $0 == url }; model.inventory = nil } }
                }
                Button("Add Folder…") { model.pick { if !model.roots.additional.contains($0) { model.roots.additional.append($0) } } }
            }
            Section {
                Toggle("Measure folder sizes and Xcode storage", isOn: $model.roots.measure)
                    .onChange(of: model.roots.measure) { _,_ in model.inventory = nil }
                Text("Selections apply to this window. External volumes and file-provider paths remain references. Folder sizes can overlap.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }.formStyle(.grouped).disabled(model.running)
    }
    private func root(_ name: String, _ url: URL, edit: @escaping (URL) -> Void) -> some View {
        LabeledContent(name) {
            Text(url.path).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
            Button("Choose…") { model.pick(edit) }
        }
    }

    private struct Item: Identifiable {
        let id: String, title: String, subtitle: String
        var size: Int64?
        var date: Date?
        var check: MigrationCheck?
    }
    private var items: [Item] {
        let rows: [Item]
        switch page {
        case .projects:
            rows = audit.projects.values.map { project in
                let metrics = audit.metrics(for: project)
                return Item(id: project.id, title: project.name.isEmpty ? project.id : project.name,
                            subtitle: String(localized: "Recorded roots: \(project.roots.count)"),
                            size: metrics.bytes, date: metrics.date, check: audit.migrationCheck(for: project))
            }
        case .sessions:
            rows = audit.sessions.values.map { Item(id: $0.id, title: $0.id, subtitle: $0.archives.contains(true) ? String(localized: "Has archive evidence") : ($0.records.contains(.log) ? String(localized: "Session log found") : String(localized: "Catalog reference"))) }
        default:
            rows = audit.folders.values.filter { page != .unmatched || $0.candidate }.map {
                Item(id: $0.path, title: URL(fileURLWithPath: $0.path).lastPathComponent, subtitle: $0.path, size: $0.bytes, date: $0.usage.latestChange)
            }
        }
        return rows.filter { query.isEmpty || [$0.id,$0.title,$0.subtitle].contains(where: { $0.localizedCaseInsensitiveContains(query) }) }
            .sorted { a, b in
                if order == .size && a.size != b.size { return (a.size ?? -1) > (b.size ?? -1) }
                if order == .date && a.date != b.date { return (a.date ?? .distantPast) > (b.date ?? .distantPast) }
                let match = a.title.localizedStandardCompare(b.title)
                return match == .orderedSame ? a.id < b.id : match == .orderedAscending
            }
    }

    private var inventoryList: some View {
        HSplitView {
            VStack(spacing: 0) {
                TextField("Filter inventory", text: $query).textFieldStyle(.roundedBorder).padding(10)
                if page != .sessions {
                    Picker("Sort by", selection: $order) {
                        Text("Name").tag(InventoryOrder.name)
                        Text("Largest first").tag(InventoryOrder.size)
                        Text("Recently modified").tag(InventoryOrder.date)
                    }.padding(.horizontal, 10).padding(.bottom, 8)
                }
                let rows = items
                if rows.isEmpty {
                    ContentUnavailableView("No matches", systemImage: "magnifyingglass").frame(maxHeight: .infinity)
                } else {
                    List(rows, selection: $selected) { row in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                if let check = row.check { CheckBadge(check: check) }
                                Text(row.title).lineLimit(1).truncationMode(.middle)
                            }
                            HStack {
                                if let size = row.size { Text(size, format: .byteCount(style: .file)) }
                                if let date = row.date { Text(date, format: .dateTime.year().month().day()) }
                            }.font(.caption).foregroundStyle(.secondary)
                            Text(row.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        }.tag(row.id)
                    }
                }
                Text("\(rows.count) items").font(.caption).foregroundStyle(.secondary).padding(7)
            }.frame(minWidth: 230, idealWidth: 310, maxWidth: 420)
            ScrollView { detail.id(audit.date).padding(20).frame(maxWidth: .infinity, alignment: .leading) }
                .frame(minWidth: 300, maxWidth: .infinity, maxHeight: .infinity)
        }
    }
    @ViewBuilder private var detail: some View {
        if let id = selected {
            VStack(alignment: .leading, spacing: 18) {
                if page == .projects, let p = audit.projects[id] {
                    Text(p.name.isEmpty ? String(localized: "Referenced project") : p.name).font(.title2.bold()).textSelection(.enabled)
                    field(String(localized: "Project ID"), [id])
                    MigrationSummary(check: audit.migrationCheck(for: p))
                    ForEach(model.chats.filter { !$0.roots.isDisjoint(with: p.roots) }) { chat in
                        Button {
                            model.activeChat = chat.id
                            page = .conversations
                        } label: {
                            Label { Text(verbatim: chat.title) } icon: { Image(systemName: "bubble.left") }
                        }
                    }
                    ForEach(p.roots.sorted(), id: \.self) { path in
                        if let folder = audit.folders[path] {
                            GroupBox {
                                FolderOverview(f: folder)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(6)
                            }
                        } else {
                            field(String(localized: "Unchecked folder"), [path])
                        }
                    }
                    field(String(localized: "Cloud backing"), [p.backing ? String(localized: "Local metadata contains a backing reference") : String(localized: "Unknown")])
                    field(String(localized: "Assigned sessions"), audit.sessions.values.filter { $0.projects[id] != nil }.map(\.id).sorted())
                    field(String(localized: "Catalog sources"), p.sources.sorted())
                } else if page == .sessions, let s = audit.sessions[id] {
                    field(String(localized: "Session ID"), [id])
                    field(String(localized: "Evidence"), s.records.map(\.displayName).sorted())
                    field(String(localized: "Archive markers"), s.archives.isEmpty ? [String(localized: "Unknown")] : s.archives.map { $0 ? String(localized: "Archived") : String(localized: "Unarchived") }.sorted())
                    field(String(localized: "Project membership"), s.projects.isEmpty ? [String(localized: "No explicit local assignment found")] : s.projects.keys.sorted().map { p in
                        "\(audit.projects[p]?.name.nonEmpty ?? p) · \(s.projects[p]!.map(\.displayName).sorted().joined(separator: ", "))"
                    })
                    field(String(localized: "Path references"), s.paths.keys.sorted().map { "\($0)\n\(s.paths[$0]!.map(\.displayName).sorted().joined(separator: ", "))" })
                    field(String(localized: "Recorded log locations"), s.logs.sorted())
                    ForEach(s.logs.sorted(), id: \.self) { path in
                        Button("Read conversation from \(URL(fileURLWithPath: path).lastPathComponent)") {
                            let home = model.roots.codex
                            let snapshot = audit
                            page = .conversations
                            model.loadChats {
                                [try ArchivedChat.codex(URL(fileURLWithPath: path), session: s, inventory: snapshot, home: home)]
                            }
                        }.disabled(model.running)
                    }
                    field(String(localized: "Evidence sources"), s.sources.sorted())
                } else if let f = audit.folders[id] {
                    FolderOverview(f: f).id(f.path)
                    field(String(localized: "Registered projects"), f.projects.sorted().map { audit.projects[$0]?.name.nonEmpty ?? $0 })
                    if f.candidate { Text("Unmatched in this scan. Ownership remains uncertain.").foregroundStyle(.secondary) }
                }
            }
        } else { Text("Select an item to inspect its evidence.").foregroundStyle(.secondary) }
    }

    private var diagnostics: some View {
        List {
            Section("Scan observations") {
                if audit.diagnostics.isEmpty { Text("No reader issues reported.") }
                ForEach(audit.diagnostics) { issue in
                    VStack(alignment: .leading) { Text(localizedAuditMessage(issue.message)); Text(issue.path).font(.caption).foregroundStyle(.secondary) }.textSelection(.enabled)
                }
            }
            Section("SQLite schemas") {
                ForEach(audit.schemas) { schema in
                    DisclosureGroup {
                        ForEach(schema.tables.keys.sorted(), id: \.self) { t in
                            field(t, [schema.tables[t]!.joined(separator: ", ")]).padding(.vertical, 3)
                        }
                    } label: { field(URL(fileURLWithPath: schema.path).lastPathComponent,
                                     [schema.path, String(localized: "Tables: \(schema.tables.count)") + " · " + (schema.wal ? String(localized: "WAL captured") : String(localized: "Main file only"))]) }
                }
            }
        }
    }
}

private extension String { var nonEmpty: String? { isEmpty ? nil : self } }


private func field(_ title: String, _ values: [String]) -> some View {
    VStack(alignment: .leading, spacing: 4) {
        Text(title).font(.headline)
        ForEach(Array(values.enumerated()), id: \.offset) { entry in
            Text(verbatim: entry.element).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct FolderOverview: View {
    let f: Folder

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            field(String(localized: "Folder"), [f.path, f.presence.displayName])
            field(String(localized: "Evidence"), f.evidence.map(\.displayName).sorted())
            EnvironmentFindings(folder: f)
            if !f.dependencies.isEmpty {
                field(String(localized: "Dependency declarations"), f.dependencies)
            }
            if !f.missingReferences.isEmpty {
                field(String(localized: "Missing local dependencies"), f.missingReferences)
            }
            if !f.externalReferences.isEmpty {
                field(String(localized: "Dependencies outside this folder"), f.externalReferences)
            }
            if !f.uncheckedReferences.isEmpty {
                field(String(localized: "Unchecked dependency paths"), f.uncheckedReferences)
            }
            field(String(localized: "Size"), [(f.bytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? String(localized: "Unmeasured")) + (f.partial ? " · " + String(localized: "Partial") : "")])
            field(String(localized: "Git at this path"), [f.git.displayName, f.branch].filter { !$0.isEmpty })
            if !f.gitReference.isEmpty { field(String(localized: "Git directory pointer"), [f.gitReference]) }
            if !f.gitCommon.isEmpty { field(String(localized: "Shared Git directory"), [f.gitCommon]) }
            if f.presence == .directory && !f.evidence.contains(.system) {
                ProjectExportControls(folder: f)
                RootFiles(path: f.path)
            }
            if !f.sessions.isEmpty {
                field(String(localized: "Sessions referencing this path"), f.sessions.sorted())
            }
        }
    }
}

private struct MigrationSummary: View {
    let check: MigrationCheck

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                switch check {
                case .noRoots:
                    Label("No local root recorded", systemImage: "questionmark.folder")
                case .missing:
                    Label("Missing folder or local dependency", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                case .review:
                    Label("Review migration findings and scan diagnostics", systemImage: "magnifyingglass")
                case .noKnownIssues:
                    Label("No known issues in checked paths", systemImage: "checkmark.circle")
                }
                Text("Checks cover this Mac only. Tool paths may be launchers. Builds and version compatibility are unverified.")
                    .font(.callout).foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label("Migration check", systemImage: "externaldrive")
        }
    }
}

private struct RootFiles: View {
    let path: String
    @State private var names: [String]?
    @State private var failed = false

    var body: some View {
        DisclosureGroup("Top-level files and folders") {
            VStack(alignment: .leading, spacing: 4) {
                if failed {
                    Text("Unable to list this folder.")
                } else if let names {
                    if names.isEmpty { Text("Empty folder") }
                    ForEach(names.prefix(100), id: \.self) { name in
                        Text(verbatim: name).textSelection(.enabled)
                    }
                    if names.count > 100 { Text("Showing the first 100 entries.") }
                } else {
                    ProgressView()
                        .task {
                            let location = path
                            let entries = await Task.detached(priority: .utility) {
                                try? LocalFiles.children(URL(fileURLWithPath: location, isDirectory: true))
                                    .prefix(101).map(\.lastPathComponent)
                            }.value
                            guard !Task.isCancelled else { return }
                            names = entries
                            failed = entries == nil
                        }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct EnvironmentFindings: View {
    let folder: Folder

    var body: some View {
        if folder.requiresMigrationReview {
            Label("Migration review needed", systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange)
        }
        if !folder.toolsNotFound.isEmpty {
            field(String(localized: "Tools not found in common locations"), folder.toolsNotFound)
        }
        if !folder.absoluteReferences.isEmpty {
            field(String(localized: "Absolute dependency paths"), folder.absoluteReferences)
        }
        if !folder.architectureWarnings.isEmpty {
            field(String(localized: "Single or unverified architecture"), folder.architectureWarnings)
        }
        if !folder.unverifiedModules.isEmpty {
            field(String(localized: "Unverified in local node_modules"), folder.unverifiedModules)
        }
        if !folder.toolPaths.isEmpty {
            field(String(localized: "Tool paths on this Mac"), folder.toolPaths)
        }
        if !folder.universalBinaries.isEmpty {
            field(String(localized: "Binaries with arm64 and x86_64 headers"), folder.universalBinaries)
        }
        if !folder.installedModules.isEmpty {
            field(String(localized: "Local Node.js package versions"), folder.installedModules)
        }
    }
}

private struct ProjectExportControls: View {
    let folder: Folder
    @EnvironmentObject private var model: AuditModel
    @State private var includeHistory = false

    var body: some View {
        DisclosureGroup("Export project ZIP") {
            VStack(alignment: .leading, spacing: 8) {
                Text("Exports this folder only, up to 128 MiB. External files, symlinks, common secrets and generated folders are skipped. Check for other secrets before sharing.")
                if folder.git == .checkout {
                    Toggle("Include Git history separately", isOn: $includeHistory)
                    if includeHistory {
                        Text("Git objects can contain deleted files and credentials. History is stored separately from the working files.")
                            .foregroundStyle(.orange)
                    }
                }
                Button("Save Project ZIP…") {
                    model.archiveProject(folder, history: includeHistory && folder.git == .checkout)
                }
                .disabled(model.running)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct MigrationAssistant: View {
    @EnvironmentObject private var model: AuditModel
    @State private var selected = Set<String>()
    @State private var includedChats = Set<UUID>()
    @State private var extras = Set<String>()
    @State private var source: URL?
    @State private var manifest: MigrationBundle.Manifest?
    @State private var loading = false

    var body: some View {
        let rows = model.projectCandidates
        let chosen = rows.filter { selected.contains($0.path) }
        let available = Set(chosen.flatMap { folder in
            folder.externalReferences.filter { !folder.uncheckedReferences.contains($0) && !folder.missingReferences.contains($0) }
        }).subtracting(selected)
        Form {
            Section("This Mac") { Text(verbatim: MigrationBundle.machine) }
            Section("Export projects to a folder or external SSD") {
                if rows.isEmpty { Text("Run an audit to find project folders before exporting.") }
                ForEach(rows) { folder in
                    Toggle(isOn: selection(folder.path, in: $selected)) {
                        Text(verbatim: folder.path).lineLimit(2).truncationMode(.middle)
                    }
                }
                if !available.isEmpty {
                    Text("Optional external dependencies").font(.headline)
                    ForEach(available.sorted(), id: \.self) { path in
                        Toggle(isOn: selection(path, in: $extras)) { Text(verbatim: path) }
                    }
                }
                Text("Each selection includes its entire eligible subtree. Avoid overlapping folders. Copies are unencrypted. Git history, symlinks, common secrets and generated folders are skipped. External paths need manual relinking.")
                if !model.chats.isEmpty {
                    DisclosureGroup("Include private conversations as Markdown") {
                        Text("Selected conversations include message text and linked local paths.")
                        ForEach(model.chats) { chat in
                            Toggle(isOn: Binding(get: { includedChats.contains(chat.id) }, set: { enabled in
                                if enabled { includedChats.insert(chat.id) }
                                else { includedChats.remove(chat.id) }
                            })) { Text(verbatim: chat.title) }
                        }
                    }
                }
                Button("Export Selection…") {
                    guard let parent = pickFolder() else { return }
                    let target = parent.appendingPathComponent("Migration-" + String(UUID().uuidString.prefix(8)))
                    let included = extras.intersection(available)
                    let chats = model.chats.filter { includedChats.contains($0.id) }
                    model.transfer(String(localized: "Copying project files")) {
                        let summary = try MigrationBundle.export(chosen, extras: included, chats: chats, to: target)
                        return String(localized: "Copied \(summary.files.count) files to \(target.path). Skipped entries: \(summary.skipped).")
                    }
                }.disabled(chosen.isEmpty)
            }
            Section("Import a trusted migration folder") {
                Button("Compare with This Mac…") {
                    guard let url = pickFolder() else { return }
                    source = nil
                    manifest = nil
                    loading = true
                    Task {
                        defer { loading = false }
                        do {
                            manifest = try await Task.detached { try MigrationBundle.inspect(url) }.value
                            source = url
                        } catch { model.transferResult = error.localizedDescription }
                    }
                }
                if loading { ProgressView() }
                if let source, let manifest {
                    Text(verbatim: source.path)
                    Text("Source Mac: \(manifest.machine)")
                    Text("Files to verify: \(manifest.files.count)")
                    if manifest.machine != MigrationBundle.machine {
                        Label("System versions or architectures differ. Review native dependencies.", systemImage: "exclamationmark.triangle")
                    }
                    if !manifest.tools.isEmpty {
                        Text("Source tools: \(manifest.tools.joined(separator: ", "))")
                    }
                    if !manifest.missingTools.isEmpty {
                        Text("Not found in common locations on this Mac: \(manifest.missingTools.joined(separator: ", "))")
                            .foregroundStyle(.orange)
                    }
                    Button("Verify and Restore…") {
                        guard let parent = pickFolder() else { return }
                        let destination = parent.appendingPathComponent(source.lastPathComponent + "-restored")
                        model.transfer(String(localized: "Verifying and restoring migration")) {
                            try MigrationBundle.restore(source, to: destination)
                            return String(localized: "Verified and restored to \(destination.path).")
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .disabled(model.running || loading)
        .onChange(of: selected) { _, _ in extras.removeAll() }
    }

    private func selection(_ path: String, in paths: Binding<Set<String>>) -> Binding<Bool> {
        Binding(get: { paths.wrappedValue.contains(path) }, set: { enabled in
            if enabled { paths.wrappedValue.insert(path) }
            else { paths.wrappedValue.remove(path) }
        })
    }

    private func pickFolder() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        return panel.runModal() == .OK ? panel.url : nil
    }
}

private struct ConversationBrowser: View {
    @EnvironmentObject private var model: AuditModel
    @State private var query = ""

    var body: some View {
        let matches = model.chats.filter { $0.matches(query) }
        HSplitView {
            VStack(alignment: .leading) {
                Button("Import ChatGPT JSON…") {
                    let panel = NSOpenPanel()
                    panel.allowedContentTypes = [.json]
                    panel.message = String(localized: "Select an extracted conversations JSON file up to 128 MiB.")
                    guard panel.runModal() == .OK, let url = panel.url else { return }
                    model.loadChats { try ArchivedChat.chatGPT(url) }
                }.disabled(model.running)
                TextField("Search titles and messages", text: $query)
                List(matches, selection: $model.activeChat) { chat in
                    Text(verbatim: chat.title).lineLimit(2).tag(chat.id)
                }
                Button("Clear from Memory") {
                    model.activeChat = nil
                    model.chats.removeAll()
                }.disabled(model.chats.isEmpty || model.running)
            }
            .padding().frame(minWidth: 210, idealWidth: 270, maxWidth: 360)
            if let chat = matches.first(where: { $0.id == model.activeChat }) {
                ChatDetail(chat: chat).id(chat.id)
            } else {
                ContentUnavailableView {
                    Label("Select a conversation", systemImage: "bubble.left.and.bubble.right")
                } description: {
                    Text("Open a Codex log from Sessions or import ChatGPT JSON. Messages and folder links stay in memory until cleared or the window session ends.")
                }
            }
        }
    }
}

private struct ChatDetail: View {
    @EnvironmentObject private var model: AuditModel
    let chat: ArchivedChat

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: chat.title).font(.title2.bold())
            HStack {
                Button("Export Markdown…") {
                    let panel = NSSavePanel()
                    panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
                    panel.nameFieldStringValue = "conversation.md"
                    panel.message = String(localized: "The file includes private messages and linked paths.")
                    guard panel.runModal() == .OK, let url = panel.url else { return }
                    model.transfer(String(localized: "Saving Markdown")) {
                        try Data(chat.markdown.utf8).write(to: url, options: .withoutOverwriting)
                        return String(localized: "Saved to \(url.path).")
                    }
                }.disabled(model.running)
                Menu("Link project folder") {
                    ForEach((model.inventory?.folders.values.filter {
                        $0.presence == .directory && !$0.evidence.contains(.system)
                    } ?? []).sorted { $0.path < $1.path }) { folder in
                        Button {
                            guard let index = model.chats.firstIndex(where: { $0.id == chat.id }) else { return }
                            if chat.roots.contains(folder.path) { model.chats[index].roots.remove(folder.path) }
                            else { model.chats[index].roots.insert(folder.path) }
                        } label: { Text(verbatim: folder.path) }
                    }
                }.disabled(model.inventory == nil)
            }
            ForEach(chat.roots.sorted(), id: \.self) { root in
                Text(verbatim: root).font(.caption).textSelection(.enabled)
            }
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(chat.messages) { message in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(verbatim: message.role).font(.headline).foregroundStyle(.secondary)
                            Text(verbatim: message.text).textSelection(.enabled)
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }.padding().frame(minWidth: 320, maxWidth: .infinity, alignment: .leading)
    }
}

private extension AuditModel {
    var projectCandidates: [Folder] {
        let markers: Set<Evidence> = [.marker, .xcode, .swiftPackage, .node, .rust, .python, .docker, .managed, .task, .collection, .extra]
        return (inventory?.folders.values.filter {
            $0.presence == .directory && !$0.evidence.contains(.system) &&
            (!$0.projects.isEmpty || !$0.evidence.isDisjoint(with: markers))
        } ?? []).sorted { $0.path < $1.path }
    }

}

private struct DuplicateBrowser: View {
    @EnvironmentObject private var model: AuditModel
    @State private var selected = Set<String>()

    var body: some View {
        let rows = model.projectCandidates
        let paths = selected.sorted()
        let overlap = paths.count <= 20 && paths.contains { root in paths.contains { $0 != root && LocalFiles.within($0, root) } }
        HSplitView {
            VStack(alignment: .leading) {
                Text("Select up to 20 folders").font(.headline)
                List(rows, selection: $selected) { folder in
                    Text(verbatim: folder.path).lineLimit(2).truncationMode(.middle).tag(folder.path)
                }
                .disabled(model.running)
                if overlap { Text("Choose either a parent or its nested project.") }
                Button("Analyze Selection") { model.analyzeDuplicates(paths) }
                    .disabled(selected.isEmpty || selected.count > 20 || overlap || model.running)
            }.padding().frame(minWidth: 240, idealWidth: 300, maxWidth: 420)
            if let report = model.duplicateReport {
                DuplicateResults(report: report)
            } else {
                ContentUnavailableView {
                    Label("Compare project files", systemImage: "doc.on.doc")
                } description: {
                    Text("Command-click folders to compare them, or select one to find repeated files. This reads file contents without changing them.")
                }
            }
        }
    }
}

private struct DuplicateResults: View {
    let report: DuplicateReport

    var body: some View {
        List {
            Section("Repeated file data") {
                Text(report.redundantBytes, format: .byteCount(style: .file)).font(.title.bold())
                Text("Logical size of extra copies. Hard links count once. Shared storage can reduce actual savings.")
                Text("Comparison covers up to 50,000 entries. Git, common secrets and generated folders are excluded.")
            }
            Section("Last observed file changes") {
                ForEach(report.projects) { project in
                    VStack(alignment: .leading) {
                        Text(verbatim: project.id).textSelection(.enabled)
                        Text("Files checked: \(project.files.count) · Excluded entries: \(project.skipped)")
                        if let date = project.latest { Text(date, format: .dateTime.year().month().day()) }
                        if project.incomplete {
                            Label("Incomplete scan. Project comparison skipped.", systemImage: "exclamationmark.triangle")
                        } else if project.inactive {
                            Label("No observed changes in 180 days", systemImage: "clock")
                        }
                    }
                }
            }
            Section("Project comparisons") {
                if report.comparisons.isEmpty { Text("No comparable matches. Select exactly two complete, nonempty folders to see all differences.") }
                ForEach(report.comparisons) { pair in
                    DisclosureGroup {
                        HStack(alignment: .top) {
                            field(String(localized: "Only in first"), pair.leftOnly)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            field(String(localized: "Only in second"), pair.rightOnly)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        if !pair.changed.isEmpty { field(String(localized: "Different contents"), pair.changed) }
                    } label: {
                        VStack(alignment: .leading) {
                            if pair.identical { Text("Identical checked files").bold() }
                            else if pair.possibleVersion { Text("Possible versions").bold() }
                            else { Text("Different projects").bold() }
                            Text(verbatim: pair.left)
                            Text(verbatim: pair.right)
                        }.textSelection(.enabled)
                    }
                }
            }
            Section("Duplicate files") {
                if report.duplicates.isEmpty { Text("No repeated nonempty files found.") }
                ForEach(report.duplicates) { group in
                    DisclosureGroup {
                        ForEach(group.paths, id: \.self) { path in Text(verbatim: path).textSelection(.enabled) }
                    } label: {
                        Text("\(group.paths.count) copies · \(group.redundantBytes, format: .byteCount(style: .file)) extra")
                    }
                }
            }
        }.frame(minWidth: 320)
    }
}

private struct DiskBrowser: View {
    @EnvironmentObject private var model: AuditModel
    @State private var pendingTrash: DiskUsage.Artifact?
    let audit: Inventory
    @State private var days = 0
    @State private var minimum = 10
    @State var filter: String

    var body: some View {
        let rows = (audit.xcodeUsage + audit.folders.values.filter { $0.bytes != nil })
            .sorted { ($0.bytes ?? 0) > ($1.bytes ?? 0) }
        let visible = rows.filter { filter.isEmpty || $0.path.localizedCaseInsensitiveContains(filter) }
        let products = artifacts(visible)
        List {
            Section {
                TextField("Filter folder paths", text: $filter)
                Text("Folder sizes overlap. Partial scans show lower bounds. Allocated blocks may be shared on APFS.")
                if rows.isEmpty { Text("Enable folder measurement in Scan locations and run the audit.") }
                if audit.folders.values.contains(where: \.partial) || rows.contains(where: \.partial) { Label("Some folders were only partially measured.", systemImage: "exclamationmark.triangle") }
            }
            StorageBars(rows: Array(visible.prefix(8)))
            HistorySection(rows: audit.folders.values.filter {
                [.checkout, .linked, .separate].contains($0.git) &&
                (filter.isEmpty || $0.path.localizedCaseInsensitiveContains(filter))
            }.sorted { $0.path < $1.path })
            Section("Builds, releases and archives") {
                Picker("Last file change", selection: $days) {
                    Text("Any time").tag(0)
                    Text("Over 30 days ago").tag(30)
                    Text("Over 90 days ago").tag(90)
                    Text("Over 180 days ago").tag(180)
                }.pickerStyle(.segmented)
                Text("Candidates by path and file type. Parent sizes include nested packages. The candidate total counts them once. Age filters exclude incomplete scans.")
                Text("Matching entries: \(products.count)")
                let potential = candidates(products)
                Text("Old build candidates: \(potential.count) · \(potential.reduce(Int64(0)) { $0 + $1.bytes }, format: .byteCount(style: .file)) logical")
                Text("Review items older than 30 days individually. Moving to Trash does not immediately free space.")
                if products.isEmpty { Text("No matching build or archive entries.") }
                ForEach(products) { item in
                    HStack {
                        DiskLine(path: item.id, bytes: item.bytes, date: item.latest)
                        if item.canReview {
                            Button("Review…") { pendingTrash = item }
                                .buttonStyle(.borderless).disabled(model.running)
                        }
                    }
                }
            }
            Section("Largest files and Git") {
                Picker("Minimum file size", selection: $minimum) {
                    ForEach([0, 10, 50, 100, 500], id: \.self) { size in Text("\(size) MiB").tag(size) }
                }.pickerStyle(.segmented)
                Text("Top 100 files per folder. Index matches indicate tracked paths, not committed file sizes. Pack files can contain deleted history.")
                ForEach(visible) { row in
                    let files = row.usage.files.filter { $0.bytes >= Int64(minimum) * 1_048_576 }
                    if !files.isEmpty || row.usage.git > 0 {
                        DisclosureGroup {
                            if row.usage.git > 0 {
                                DiskLine(path: row.path + "/.git", bytes: row.usage.git)
                                DiskLine(path: row.path + "/.git/objects/pack", bytes: row.usage.packs)
                                DiskLine(path: row.path + "/.git/lfs", bytes: row.usage.lfs)
                            }
                            if row.git == .checkout && !row.usage.indexChecked { Text("Git index unavailable or unsupported.") }
                            ForEach(files) { file in
                                DiskLine(path: row.path + "/" + file.id, bytes: file.bytes, tracked: file.tracked)
                            }
                        } label: {
                            VStack(alignment: .leading) {
                                Text(verbatim: row.path)
                                Text("Git storage: \(row.usage.git, format: .byteCount(style: .file)) · Large files: \(files.count)")
                            }
                        }
                    }
                }
            }
            Section("Folders by logical size") {
                ForEach(visible) { row in
                    DisclosureGroup {
                        Text("Allocated: \(row.usage.allocated, format: .byteCount(style: .file)) · Files: \(row.usage.count)")
                        ForEach(row.usage.directories.sorted { $0.value > $1.value }, id: \.key) { entry in
                            DiskLine(path: row.path + "/" + entry.key, bytes: entry.value)
                        }
                    } label: {
                        DiskLine(path: row.path, bytes: row.bytes ?? 0)
                        if row.partial { Text("Partial").foregroundStyle(.orange) }
                    }
                }
            }
        }
        .alert("Move this item to Trash?", isPresented: Binding(get: { pendingTrash != nil }, set: { if !$0 { pendingTrash = nil } }), presenting: pendingTrash) { item in
            Button("Cancel", role: .cancel) {}
            Button("Move to Trash", role: .destructive) { model.trashArtifact(item) }
        } message: { item in
            Text("\(item.id)\n\nThe entire item (\(item.bytes, format: .byteCount(style: .file))) will be moved. Check for release archives, signing resources or source files you still need. Git history will not be rewritten.")
        }
    }

    private func candidates(_ products: [DiskUsage.Artifact]) -> [DiskUsage.Artifact] {
        let eligible = products.filter(\.canReview)
        let paths = Set(eligible.map(\.id))
        return eligible.filter { item in
            var path = (item.id as NSString).deletingLastPathComponent
            while path.count > 1 {
                if paths.contains(path) { return false }
                path = (path as NSString).deletingLastPathComponent
            }
            return true
        }
    }

    private func artifacts(_ rows: [Folder]) -> [DiskUsage.Artifact] {
        var unique = [String: DiskUsage.Artifact]()
        for row in rows where days == 0 || !row.partial {
            for item in row.usage.artifacts.values {
                let path = row.path + "/" + item.id
                if let previous = unique[path], previous.bytes >= item.bytes { continue }
                unique[path] = DiskUsage.Artifact(id: path, bytes: item.bytes, latest: item.latest,
                                                  signature: item.signature, fileCount: item.fileCount, complete: !row.partial)
            }
        }
        return unique.values.filter { days == 0 || $0.latest.timeIntervalSinceNow < -Double(days) * 86400 }
            .sorted { $0.bytes > $1.bytes }
    }
}

private struct DiskLine: View {
    let path: String
    let bytes: Int64
    var date: Date?
    var tracked: Bool?

    var body: some View {
        HStack {
            VStack(alignment: .leading) {
                Text(verbatim: path).textSelection(.enabled).lineLimit(2).truncationMode(.middle)
                if let date { Text(date, format: .dateTime.year().month().day()).foregroundStyle(.secondary) }
                if let tracked {
                    if tracked { Label("Tracked in Git index", systemImage: "checkmark.circle").foregroundStyle(.orange) }
                    else { Text("Not in this Git index") }
                }
            }
            Spacer()
            Text(bytes, format: .byteCount(style: .file)).monospacedDigit()
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
            } label: { Label("Reveal in Finder", systemImage: "folder") }.labelStyle(.iconOnly).buttonStyle(.borderless)
        }
    }
}

private struct BackupView: View {
    @EnvironmentObject private var model: AuditModel

    var body: some View {
        Form {
            Section("Versioned backups") {
                Text("Select a dedicated, private folder on this Mac or a local SSD. Files are unencrypted. Git history, symlinks, external references and common secret and generated files are skipped. Keep all objects and snapshots together.")
                Button("Choose Backup Folder…") {
                    guard let url = choose() else { return }
                    model.backupHours = 0
                    model.backupFolder = url
                    model.versions = []
                    model.backupBytes = nil
                    model.backupStatus = ""
                    model.refreshVersions()
                }
                if let folder = model.backupFolder { Text(verbatim: folder.path) }
                if let bytes = model.backupBytes {
                    Text("Stored objects and manifests: \(bytes, format: .byteCount(style: .file)) · Versions: \(model.versions.count)")
                }
                if !model.backupStatus.isEmpty { Text(verbatim: model.backupStatus) }
            }
            Section("Project folders") {
                if model.projectCandidates.isEmpty { Text("Run an audit to select backup sources.") }
                ForEach(model.projectCandidates) { folder in
                    Toggle(isOn: Binding(get: { model.backupRoots.contains(folder.path) }, set: { enabled in
                        model.backupHours = 0
                        if enabled { model.backupRoots.insert(folder.path) }
                        else { model.backupRoots.remove(folder.path) }
                    })) { Text(verbatim: folder.path) }
                }
                Button("Clear Selection") { model.backupHours = 0; model.backupRoots.removeAll() }
                Picker("Schedule while this window is open", selection: $model.backupHours) {
                    Text("Off").tag(0)
                    Text("Hourly").tag(1)
                    Text("Every 6 hours").tag(6)
                    Text("Daily").tag(24)
                }.disabled(model.backupRoots.isEmpty || model.backupFolder == nil)
                Button("Back Up Now") { model.runBackup() }
                    .disabled(model.backupRoots.isEmpty || model.backupFolder == nil)
            }
            Section("Version history") {
                ForEach(model.versions) { version in
                    HStack {
                        Text(version.date, format: .dateTime.year().month().day().hour().minute().second())
                        Spacer()
                        Button("Verify") {
                            model.transfer(String(localized: "Verifying backup")) {
                                try MigrationBundle.verifyVersion(version.id)
                                return String(localized: "All file hashes match this version.")
                            }
                        }
                        Button("Restore…") {
                            guard let parent = choose() else { return }
                            let target = parent.appendingPathComponent("Restored-" + UUID().uuidString.prefix(8))
                            model.transfer(String(localized: "Restoring backup")) {
                                try MigrationBundle.verifyVersion(version.id, restoreTo: target)
                                return String(localized: "Restored to \(target.path).")
                            }
                        }
                    }
                }
            }
        }.formStyle(.grouped).disabled(model.running)
    }

    private func choose() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        return panel.runModal() == .OK ? panel.url : nil
    }
}

private struct StorageBars: View {
    let rows: [Folder]

    var body: some View {
        if let largest = rows.first?.bytes, largest > 0 {
            Section("Largest folders · relative size") {
                ForEach(rows) { row in
                    VStack(alignment: .leading) {
                        DiskLine(path: row.path, bytes: row.bytes ?? 0)
                        ProgressView(value: Double(row.bytes ?? 0), total: Double(largest))
                            .accessibilityLabel(Text(verbatim: row.path))
                        if row.partial { Text("Partial measurement").foregroundStyle(.orange) }
                    }
                }
            }
        }
    }
}

private struct HistorySection: View {
    @EnvironmentObject private var model: AuditModel
    let rows: [Folder]
    @State private var historicalOnly = false

    var body: some View {
        Section("Git history · largest objects") {
            Text("Reads local refs with Git. Each blob has one sample path. Historical sizes include other branches and tags. Rewriting history is outside this audit.")
            if rows.isEmpty { Text("No verified repositories match the current filter.") }
            ForEach(rows) { row in
                HStack {
                    Text(verbatim: row.path).textSelection(.enabled)
                    Spacer()
                    Button("Analyze History") { model.readHistory(row) }
                        .disabled(model.running).buttonStyle(.borderless)
                }
            }
            if !model.historyPath.isEmpty {
                Text(verbatim: model.historyPath).font(.headline)
            }
            if let failure = model.historyFailure { Text(verbatim: failure).foregroundStyle(.orange) }
            if let report = model.historyReport {
                Text("Unique blobs: \(report.count) · Showing up to 200 by original size")
                if report.hasHead {
                    Text("Stored bytes for older or other-branch content: \(report.historicalBytes, format: .byteCount(style: .file))")
                    Toggle("Only content absent from HEAD", isOn: $historicalOnly)
                } else { Text("HEAD unavailable. Current and historical content cannot be distinguished.") }
                ForEach(report.largest.filter { !historicalOnly || !report.hasHead || $0.state == .absent || $0.state == .previous }) { blob in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: blob.path).font(.headline)
                        switch blob.state {
                        case .current: Text("Content present in HEAD")
                        case .previous: Text("Earlier or alternate version").foregroundStyle(.orange)
                        case .absent: Text("Path absent from HEAD").foregroundStyle(.orange)
                        case .unknown: Text("Path status unknown")
                        }
                        Text("Original: \(blob.bytes, format: .byteCount(style: .file)) · Stored: \(blob.stored, format: .byteCount(style: .file))")
                        Text(verbatim: blob.id).font(.caption.monospaced()).foregroundStyle(.secondary)
                    }.textSelection(.enabled)
                }
            }
        }
    }
}

private enum InventoryOrder { case name, size, date }

private struct CheckBadge: View {
    let check: MigrationCheck

    var body: some View {
        switch check {
        case .missing:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red).accessibilityLabel("Missing files")
        case .review:
            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange).accessibilityLabel("Review needed")
        case .noRoots:
            Image(systemName: "questionmark.folder").foregroundStyle(.secondary).accessibilityLabel("No recorded folders")
        case .noKnownIssues:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityLabel("No known issues")
        }
    }
}

private struct DashboardStorage: View {
    let audit: Inventory
    let open: (String) -> Void
    @State private var gitOnly = false

    private func size(_ row: Folder) -> Int64 { gitOnly ? row.usage.git : row.bytes ?? 0 }

    var body: some View {
        let rows = (Array(audit.folders.values) + audit.xcodeUsage)
            .filter { size($0) > 0 }.sorted { size($0) > size($1) }
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                Picker("Storage", selection: $gitOnly) {
                    Text("All files").tag(false)
                    Text("Git storage").tag(true)
                }.pickerStyle(.segmented)
                if let first = rows.first {
                    ForEach(rows.prefix(6)) { row in
                        Button { open(row.path) } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                HStack {
                                    Text(verbatim: row.path).lineLimit(1).truncationMode(.middle)
                                    Spacer()
                                    if row.partial { Text("Partial").foregroundStyle(.orange) }
                                    Text(size(row), format: .byteCount(style: .file)).monospacedDigit()
                                    Image(systemName: "chevron.right").foregroundStyle(.secondary)
                                }
                                ProgressView(value: Double(size(row)), total: Double(size(first)))
                                    .tint(gitOnly ? .orange : .teal)
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                    Text("Select a bar to inspect files. Nested folders overlap.").font(.caption).foregroundStyle(.secondary)
                } else { Text("No measured data for this selection.") }
            }.padding(10)
        } label: { Label("Largest folders", systemImage: "chart.bar.fill") }
    }
}

private struct DashboardChecks: View {
    let audit: Inventory
    let open: (String) -> Void

    var body: some View {
        let projects = audit.projects.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let grouped = Dictionary(grouping: projects) { audit.migrationCheck(for: $0) }
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                ForEach([MigrationCheck.missing, .review, .noRoots, .noKnownIssues], id: \.self) { check in
                    let matches = grouped[check] ?? []
                    DisclosureGroup {
                        ForEach(matches) { project in
                            Button { open(project.id) } label: {
                                Text(verbatim: project.name.isEmpty ? project.id : project.name)
                            }.buttonStyle(.link)
                        }
                    } label: {
                        HStack {
                            CheckBadge(check: check)
                            switch check {
                            case .missing: Text("Missing files")
                            case .review: Text("Review needed")
                            case .noRoots: Text("No recorded folders")
                            case .noKnownIssues: Text("No known issues")
                            }
                            Spacer()
                            Text(matches.count, format: .number).monospacedDigit()
                        }
                    }
                }
            }.padding(10)
        } label: { Label("Migration readiness", systemImage: "checklist") }
    }
}

private extension Evidence {
    var displayName: String {
        switch self {
        case .overlap: String(localized: "Overlaps a referenced path")
        case .registered: String(localized: "Registered project root")
        case .thread: String(localized: "Thread working directory")
        case .header: String(localized: "Session header directory")
        case .runtimeRoot: String(localized: "Session workspace root")
        case .output: String(localized: "Recorded projectless output")
        case .hint: String(localized: "Saved workspace hint")
        case .managed: String(localized: "Managed project directory")
        case .task: String(localized: "Task directory pattern")
        case .collection: String(localized: "Project collection entry")
        case .marker: String(localized: "Git marker under selected folder")
        case .xcode: String(localized: "Xcode project or workspace")
        case .swiftPackage: String(localized: "Swift package manifest")
        case .python: String(localized: "Python dependency file")
        case .node: String(localized: "Node.js package manifest")
        case .rust: String(localized: "Cargo manifest")
        case .docker: String(localized: "Docker configuration")
        case .extra: String(localized: "Selected folder")
        case .system: String(localized: "Application storage")
        case .worktree: String(localized: "Git worktree registration")
        case .index: String(localized: "Session index")
        case .assignment: String(localized: "Desktop project assignment")
        case .dbMembership: String(localized: "Thread project ID")
        case .projectless: String(localized: "Desktop projectless list")
        case .log: String(localized: "Session header")
        case .state: String(localized: "SQLite thread record")
        }
    }
}

private extension Presence {
    var displayName: String {
        switch self {
        case .directory: String(localized: "Directory present")
        case .missing: String(localized: "Missing at recorded path")
        case .uninspected: String(localized: "Outside scan scope")
        case .link: String(localized: "Symbolic link")
        case .unknown: String(localized: "Access or type unverified")
        }
    }
}

private extension GitKind {
    var displayName: String {
        switch self {
        case .unknown: String(localized: "Unchecked")
        case .absent: String(localized: "No Git marker at this folder")
        case .checkout: String(localized: "Git checkout")
        case .linked: String(localized: "Linked worktree")
        case .separate: String(localized: "Separate Git directory")
        case .unresolved: String(localized: "Unverified Git marker")
        }
    }
}

// Keep stable English diagnostic keys in redacted reports while localizing the app.
private func localizedAuditMessage(_ message: String) -> String {
    switch message {
    case "Reading catalog schemas and project records": String(localized: "Reading catalog schemas and project records")
    case "Matching session headers and desktop references": String(localized: "Matching session headers and desktop references")
    case "Checking project directories and Git registrations": String(localized: "Checking project directories and Git registrations")
    case "Scan cancelled. Results are partial.": String(localized: "Scan cancelled. Results are partial.")
    case "Directory could not be listed.": String(localized: "Directory could not be listed.")
    case "Catalog changed during capture. Refresh to retry.": String(localized: "Catalog changed during capture. Refresh to retry.")
    case "Catalog row limit reached. Coverage is partial.": String(localized: "Catalog row limit reached. Coverage is partial.")
    case "Catalog unreadable or schema unsupported. Coverage is partial.": String(localized: "Catalog unreadable or schema unsupported. Coverage is partial.")
    case "Desktop setting has an unsupported value.": String(localized: "Desktop setting has an unsupported value.")
    case "Thread working-directory column unavailable.": String(localized: "Thread working-directory column unavailable.")
    case "Thread schema has no supported identifier.": String(localized: "Thread schema has no supported identifier.")
    case "Desktop settings copies differ. SQLite values take precedence.": String(localized: "Desktop settings copies differ. SQLite values take precedence.")
    case "Desktop JSON unavailable or unsupported.": String(localized: "Desktop JSON unavailable or unsupported.")
    case "Desktop project key mismatch.": String(localized: "Desktop project key mismatch.")
    case "Unrecognized session index entries.": String(localized: "Unrecognized session index entries.")
    case "Session index unreadable or over size limit.": String(localized: "Session index unreadable or over size limit.")
    case "Session directory depth limit reached.": String(localized: "Session directory depth limit reached.")
    case "Session header unreadable or unsupported.": String(localized: "Session header unreadable or unsupported.")
    case "Session discovery limit reached.": String(localized: "Session discovery limit reached.")
    case "Project discovery limited to 50,000 entries.": String(localized: "Project discovery limited to 50,000 entries.")
    case "Some sizes are partial or skipped due to access, scope or scan limits.": String(localized: "Some sizes are partial or skipped due to access, scope or scan limits.")
    case "Only the first 500 declarations were checked.": String(localized: "Only the first 500 declarations were checked.")
    case "Dependency manifest unreadable, invalid or over 512 KiB.": String(localized: "Dependency manifest unreadable, invalid or over 512 KiB.")
    case "Binary check limited to 500 entries per directory.": String(localized: "Binary check limited to 500 entries per directory.")
    case "Measuring local folders": String(localized: "Measuring local folders")
    case "Checking local paths": String(localized: "Checking local paths")
    default: message
    }
}

#if DEBUG
#Preview("Chap") {
    ManagerView().frame(width: 1040, height: 660)
}

#Preview("Dashboard") {
    let sample: Inventory = {
        var audit = Inventory()
        for (name, bytes) in [("Studio", 2_300_000_000), ("Sketchbook", 850_000_000), ("Notes", 140_000_000)] {
            let path = "/Developer/" + name
            audit.record(path, .registered, project: name)
            audit.projects[name]?.name = name
            audit.folders[path]?.bytes = Int64(bytes)
            audit.folders[path]?.presence = .directory
            audit.folders[path]?.git = .checkout
            audit.folders[path]?.usage.git = Int64(bytes / 5)
        }
        audit.folders["/Developer/Studio"]?.missingReferences = ["/shared"]
        audit.folders["/Developer/Sketchbook"]?.externalReferences = ["/shared"]
        return audit
    }()
    VStack(alignment: .leading, spacing: 20) {
        DashboardStorage(audit: sample) { _ in }
        DashboardChecks(audit: sample) { _ in }
    }.padding(24).frame(width: 650)
}
#endif

private struct AppStorageView: View {
    let audit: Inventory
    @EnvironmentObject private var model: AuditModel
    @State private var product: AppStorageReport.Product?
    @State private var pending: AppStorageReport.Candidate?

    var body: some View {
        if let report = audit.appStorage {
            let buckets = report.buckets.values.filter { product == nil || $0.product == product }
                .sorted { $0.bytes > $1.bytes }
            let files = report.candidates.filter { product == nil || $0.product == product }
            let total = report.sample(at: audit.date).bytes(product)
            let oldCache = buckets.flatMap { $0.oldCache }.sorted { $0.value > $1.value }
            let previous = model.storageHistory.first { $0.id < audit.date }
            List {
                Section {
                    Picker("Application", selection: $product) {
                        Text("Both apps").tag(nil as AppStorageReport.Product?)
                        ForEach(AppStorageReport.Product.allCases, id: \.self) { app in
                            Text(verbatim: app.rawValue).tag(Optional(app))
                        }
                    }.pickerStyle(.segmented)
                    HStack {
                        Text(total, format: .byteCount(style: .file)).font(.largeTitle.bold())
                        if let previous { StorageDelta(bytes: total - previous.bytes(product)) }
                    }
                    Text("Local files only. Logical sizes can differ from recoverable disk space.")
                    if report.partial {
                        ForEach(report.skipped.sorted(), id: \.self) { path in
                            Text(verbatim: path).font(.caption).textSelection(.enabled)
                        }
                        if report.comparable {
                            Label("Incomplete scan. Some locations or entries could not be measured.", systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.orange)
                        } else {
                            Label("Incomplete scan. This result is excluded from history.", systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.orange)
                        }
                    }
                }
                Section("Storage by category") {
                    if buckets.isEmpty { Text("No matching data found in the checked locations.") }
                    ForEach(buckets) { bucket in
                        DisclosureGroup {
                            ForEach(bucket.locations.sorted { $0.value > $1.value }, id: \.key) { location in
                                DiskLine(path: location.key, bytes: location.value)
                            }
                        } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                HStack {
                                    Text(verbatim: bucket.product.rawValue + " · " + bucket.category.title)
                                    Spacer()
                                    Text(bucket.bytes, format: .byteCount(style: .file)).monospacedDigit()
                                    if let previous {
                                        StorageDelta(bytes: bucket.bytes - (previous.totals[bucket.id] ?? 0))
                                    }
                                }
                                ProgressView(value: Double(bucket.bytes), total: Double(max(total, 1)))
                                    .tint(bucket.product == .chat ? .teal : .indigo)
                            }
                        }
                    }
                }
                if !oldCache.isEmpty {
                    Section("Cache files unchanged for 30 days") {
                        Text(oldCache.reduce(Int64(0)) { $0 + $1.value }, format: .byteCount(style: .file)).font(.title2.bold())
                        Text("These sizes include only older files within each folder. Recent files may share the same cache. Prefer the app’s own cache controls.")
                        ForEach(oldCache, id: \.key) { item in
                            DiskLine(path: item.key, bytes: item.value)
                        }
                    }
                }
                if product != .chat, let library = Roots.current.appLibrary {
                    CodexCacheControls(locations: report.buckets["Codex.cache"]?.locations ?? [:], library: library)
                }
                Section("Cleanup Assistant") {
                    Text("Selected log and cache files older than 30 days. Quit the related app before moving a file to Trash. Other data is for review only.")
                    Text("Candidates: \(files.count) · \(files.reduce(Int64(0)) { $0 + $1.bytes }, format: .byteCount(style: .file))")
                    if files.isEmpty { Text("No eligible files found.") }
                    ForEach(files) { file in
                        HStack {
                            DiskLine(path: file.id, bytes: file.bytes, date: file.modified)
                            Button("Review…") { pending = file }.buttonStyle(.borderless).disabled(model.running)
                        }
                    }
                }
                Section("Storage history") {
                    if report.partial {
                        Text("Up to 30 comparable audits are kept locally as dates and totals. Changes in access start a separate history.")
                    } else {
                        Text("The last 30 complete audits for these locations are saved locally as dates and category totals.")
                    }
                    ForEach(model.storageHistory) { sample in
                        HStack {
                            Text(sample.id, format: .dateTime.year().month().day().hour().minute())
                            Spacer()
                            Text(sample.bytes(product), format: .byteCount(style: .file))
                        }
                    }
                }
            }
            .alert("Move this item to Trash?", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }), presenting: pending) { file in
                Button("Cancel", role: .cancel) {}
                Button("Move to Trash", role: .destructive) { model.trashStorageFile(file) }
            } message: { file in
                Text(verbatim: file.id)
            }
        } else {
            Text("Enable folder measurement in Scan locations and run the audit.")
        }
    }
}

private struct StorageDelta: View {
    let bytes: Int64
    var body: some View {
        if bytes != 0 {
            HStack(spacing: 3) {
                Image(systemName: bytes > 0 ? "arrow.up" : "arrow.down")
                Text(abs(bytes), format: .byteCount(style: .file))
            }.font(.caption).foregroundStyle(bytes > 0 ? Color.orange : Color.teal)
        }
    }
}

private enum CacheError: LocalizedError {
    case running
    var errorDescription: String? { String(localized: "Quit Codex and its helpers before reviewing the cache.") }
}

private struct CodexCacheControls: View {
    @EnvironmentObject private var model: AuditModel
    let locations: [String: Int64]
    let library: URL
    @State private var reviewing = false
    @State private var pending: CodexCache?

    var body: some View {
        let eligible = locations.filter { CodexCache.allowed($0.key, library: library) }.sorted { $0.value > $1.value }
        if !eligible.isEmpty {
            Section("Codex cache cleanup") {
                Text("Quit Codex first. Each action moves one entire cache to Trash, including recent files. Keep it there until you have reopened Codex and checked your projects.")
                ForEach(eligible, id: \.key) { entry in
                    HStack {
                        DiskLine(path: entry.key, bytes: entry.value)
                        Button("Review…") { review(entry.key) }
                            .buttonStyle(.borderless).disabled(model.running || reviewing)
                    }
                }
                if reviewing { ProgressView() }
            }
            .alert("Move the entire cache to Trash?", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }), presenting: pending) { cache in
                Button("Cancel", role: .cancel) {}
                Button("Move to Trash", role: .destructive) { model.trashCache(cache) }
            } message: { cache in
                Text("\(cache.id)\n\nAll \(cache.count) files (\(cache.bytes, format: .byteCount(style: .file))) will be moved. Codex may need to download cached data again.")
            }
        }
    }

    private func review(_ path: String) {
        guard !AuditModel.codexRunning else { model.error = CacheError.running.localizedDescription; return }
        reviewing = true
        let base = library
        Task {
            defer { reviewing = false }
            do {
                pending = try await Task.detached(priority: .utility) {
                    try CodexCache.inspect(path, library: base)
                }.value
            } catch { model.error = error.localizedDescription }
        }
    }
}
