# Chap

![Chap icon](App/Assets.xcassets/AppIcon.appiconset/Chap-128@1x.png)

A local English and Estonian inventory for Apple silicon and Intel Macs. It relates project registrations, session working directories, projectless outputs and Git checkouts. The scanner starts when you select **Run Audit**. You can inspect the evidence on screen and export a redacted JSON report.

Chap follows the macOS language preference for English or Estonian. The Xcode project, scheme and bundle identifier retain their existing names. The editable app icon is in Design/Chap.svg.

## Dashboard

Run an audit to compare the largest folders. Switch between all measured files and Git storage, then select a bar to inspect the matching folder in Disk Usage. Expand a migration status to open a project. Projects and Folders support sorting by name, logical size and latest measured file change. A measured parent includes its nested roots. Incomplete measurements can understate sizes and miss newer changes.

## Build and run

The deployment target is macOS 15.0. Use full Xcode with Swift 5.9 or later on an Apple silicon or Intel Mac. There are no third-party dependencies, accounts, API keys or setup scripts. The application uses SwiftUI, AppKit, Foundation, Darwin and the system SQLite library.

1. Place this source folder in a development directory outside your ChatGPT and Codex data.
2. Open **ChatGPTProjectManager.xcodeproj** and choose the **ChatGPTProjectManager** scheme and **My Mac**.
3. Press **⌘R**. Review **Scan locations** and select **Run Audit**. **⌘U** runs the synthetic tests.
4. Use **Projects**, **Sessions** or **Folders** to inspect a record. The filter accepts local project names, session IDs or paths. **Diagnostics** includes the observed database locations and their actual table and column names.
5. **Export Report** creates a new JSON file. Choose a location such as Downloads, outside the audited folders.

For a command-line build, run these commands from the source folder.

~~~~sh
xcodebuild -project ChatGPTProjectManager.xcodeproj -scheme ChatGPTProjectManager \
  -configuration Release -destination 'generic/platform=macOS' \
  -derivedDataPath build build

xcodebuild -project ChatGPTProjectManager.xcodeproj -scheme ChatGPTProjectManager \
  -destination 'platform=macOS' -derivedDataPath build test
~~~~

The app is at **build/Build/Products/Release/Chap.app**. The default local signature is ad hoc. Build from source on another Mac for a local development copy. Distribution with Developer ID and notarization requires a separate signing workflow.

The Swift package offers the same scanner without a window. The CLI writes the redacted report to standard output. Each option accepts an absolute path. Folder selections are specific to the current run.

~~~~sh
swift test
swift run project-audit --help
swift run project-audit --no-sizes
swift run project-audit --folder "$HOME/Developer"
~~~~

## What the inventory means

| Evidence | Interpretation |
| --- | --- |
| Project catalog and project roots | An explicit local registration, possibly with several roots. A zero-root project record has unknown local coverage. |
| Desktop assignment or SQLite thread project ID | Evidence of project membership. A session's working directory is an independent observation. |
| Session index, history projection, thread record or rollout header | Historical evidence of a session. Each session ID appears once. Diagnostics and source paths identify the contributing stores. Archive markers may disagree across stores. |
| Projectless thread membership and output mapping | Explicit desktop metadata. A dated task directory alone supplies a weaker folder-layout clue. |
| Local cloud-backing record | The local catalog references a ChatGPT project. Determining all cloud-only projects requires account-side evidence. The app has no cloud connector. |
| Git marker and worktree registration | A readable HEAD and Git directory layout identify a checkout. A linked worktree additionally needs a common directory and a matching reverse registration. A branch is reported from HEAD. Working-tree cleanliness is unmeasured. |
| Unmatched folder | A managed, task-pattern or project-collection directory has no observed matching project, session or overlapping path. A linked worktree is excluded. This result is specific to the accounts, roots and sources visible during the scan. |
| Application storage | State, session storage, generated assets or app-support directories. Contents can include user-created material. Storage classification conveys no disposal policy. |

### Discovery and scope

The suggested roots use the current user's home, Documents and Application Support directories. An absolute **CODEX_HOME** in the process environment takes precedence over the home default. Finder-launched apps can have a different environment from a shell. All three roots can be replaced in **Scan locations**. Additional roots can be added for projects elsewhere. Under each additional root the app scans up to 50,000 entries breadth-first for Git, Xcode, Swift, Node.js, Python, Rust and Docker markers. Hidden folders, common build and dependency directories and symlinks are skipped. Results appear in Folders. A marker alone does not establish a Codex or ChatGPT association.

The scanner lists candidate databases directly in the selected Codex root and its **sqlite** subdirectory. It inspects schemas before querying recognized columns. Local-host catalog rows, project records, project-root rows, thread records and history-projection IDs contribute evidence. Live and development catalogs may both contain history. The inventory represents their union. A stored log location may refer to an unavailable file. A **Session header** indicates that a log header was actually read.

The desktop settings reader recognizes the observed SQLite settings layout and selected JSON fields. It prefers SQLite for a given key, uses JSON for absent keys, and reports differing copies. It reconciles legacy and server project IDs only through the mapping for the selected local Codex home and a corresponding server project record. Moving a copied catalog to a different root can leave those identities unresolved. Layout and key names are version-specific observations. Unrecognized databases still contribute schema information if readable.

The session index contributes IDs. Only the first line of a rollout is parsed as session metadata. Message bodies, tool outputs, instructions, titles from the session index, Git remotes and authentication fields are excluded from the inventory. Input buffers or private SQLite snapshots can transiently contain sensitive material. The source readers do not open standalone credentials, configuration secrets, browser cookie stores or Keychain.

Application Support coverage is directory-level for recognized desktop app locations, including migration backups if present. Browser profiles, proprietary workspace blobs and backup databases are outside catalog parsing. Project discovery concentrates on registered paths, managed project directories, common project collections and date-organized task folders. A folder observed on disk acquires project membership only through explicit records.

### Read-only guarantees and limits

The audit opens source SQLite files only as ordinary filesystem inputs. SQLite opens a **private temporary copy** of each database and its nonempty write-ahead log. The reader checks file identities, sizes and timestamps around capture, retries a changing pair once, and skips a detected rollback journal or unstable pair. SQLite may recover or create sidecars only in the temporary directory. This also preserves committed rows that exist only in the WAL. The filesystem is scanned over time, so different catalogs can reflect different instants.

Temporary snapshot directories have mode 0700 and copied files use 0600. APFS cloning is used when available. Other local storage can require space for a full database and WAL. Copies are removed on normal completion, errors and orderly cancellation. Abrupt process or system termination can leave a **CPM-snapshot-** directory in the user's temporary directory. Such a directory may contain private database contents. The redacted JSON export contains only the allowlisted report fields.

The default audit does not run Git commands, hooks, setup scripts, remote requests or database migrations. It avoids following user symlinks, file-provider directories under Library/CloudStorage and Library/Mobile Documents, dataless placeholders, and paths under /Volumes, /Network or /net. macOS privacy permissions still apply. Paths outside configured roots remain uninspected. An unavailable folder and an uninspected path have different statuses. Network mounts or unusual provider locations outside these standard prefixes depend on the filesystem presented by macOS.

Sizes are logical bytes of regular file entries. Symlinks are skipped. Nested rows overlap, hard links may be counted per entry, and APFS clones can share blocks. The figures cannot establish reclaimable disk space. The limits are 25,000 entries per folder and 300,000 across a size pass. Large general roots are skipped. A partial size is a lower bound. Schema capture is capped at 1 GiB per database or WAL file. Session headers are capped at 512 KiB. The index and fallback desktop JSON are capped at 32 MiB. Permission failures, malformed headers and supported reader limits appear in Diagnostics. Refresh repeats discovery against the current state.

### Export format

The report includes a timestamp, per-report project/session/folder aliases, evidence types, associations, archive markers, cloud-backing flags, folder presence, Git classification, logical sizes, catalog count and diagnostic counts. It excludes local paths and basenames, project names, account and session identifiers, branch names, schema contents, prompts and transcript text. The aliases are local to each report. The report is an inventory, not a restorable backup.

## Future operations

Project ZIP transfer covers selected working files. Full application-state backup, relocation and rollback remain future work.

- **Backup** would use a user-selected private destination, a supported consistent snapshot mechanism, a manifest, hashes and a restoration test. Temporary audit snapshots are unsuitable as backups.
- **Verify** would recheck source identity, volume, links, available space, SQLite consistency and backup contents. Stale or ambiguous project memberships would remain unresolved.
- **Relocate** would first verify a documented, supported mechanism for the installed app version and every affected registration. A dry run would list exact source and destination roots, affected sessions/worktrees, collisions, provider and symlink boundaries, concurrent writers and reversal steps. Execution would require a verified backup and separate approval of that exact plan. Unsupported registrations would block execution.
- **Rollback** would use a journal of completed steps, validate both endpoints, restore supported metadata and verify the restored files and associations before cleanup.

## Documentation used

OpenAI describes the state directory and configurable home in [Advanced configuration](https://learn.chatgpt.com/docs/config-file/config-advanced). Its desktop guide distinguishes local folders, projects, chat history and cross-device access in [Projects and chats](https://learn.chatgpt.com/docs/projects). The documented checkout and shared repository model is in [Git worktrees](https://learn.chatgpt.com/docs/environments/git-worktrees). Account-side project sources and uploaded files are described in [Projects in ChatGPT](https://help.openai.com/en/articles/10169521-projects-in-chatgpt). The SQLite layouts and desktop setting keys in this implementation come from local observation.


## Dependency inspection

After an audit, select a folder in **Folders** to review declarations from files directly inside it. The scanner reads npm dependency groups in package.json, common requirements.txt entries, literal SwiftPM package paths and URLs in Package.swift, and pins in Package.resolved. It never runs project code or installs packages. Swift and Python recognition is approximate. Dynamic declarations, nested includes and unsupported syntax may be missed. Installed versions and registry availability are not checked.

Local npm file references, Swift package paths and Python local paths or includes are checked for existence. Paths outside the project are listed separately. Paths outside the selected scan roots and symlinks remain unchecked. Each manifest is limited to 512 KiB and 500 displayed entries. See Diagnostics for read errors and limits. Dependency details stay out of the redacted export.

## Project details

Select a registered project in **Projects** to see each recorded root, its Git information, size, dependency findings and sessions referencing that path. Explicitly assigned sessions appear separately. Expand **Top-level files and folders** to list up to 100 current entries without opening their contents. This preview is also available in **Folders**.

The preliminary migration check prioritizes missing roots and local references. External or unchecked paths, incomplete measurements, linked or uncertain Git layouts and relevant diagnostics call for review. A clear result covers only checked paths and does not verify a build or guarantee a complete backup.

## Local migration checks

Projects and Folders show common executable locations for relevant tools on the scanning Mac, absolute dependency paths, and versions read from direct npm dependencies in the project's own node_modules. A tool path may be a launcher. Packages installed through workspaces, symlinks or other environments may appear unverified. No project tools are launched, and version constraints are not evaluated.

For registered roots, selected folders and identified tool-based projects, the scanner examines up to 500 direct entries each in the root, bin and lib. It reads up to 4 KiB of Mach-O headers from non-hidden executable files and .dylib, .so and .node files. Single-architecture findings warrant review when moving between Intel and Apple silicon. Header checks do not verify binary integrity, OS support, nested app bundles or the destination Mac. Local findings stay out of JSON reports.

## Project transfer

In **Projects** or **Folders**, open **Export project ZIP** on one project root and choose **Save Project ZIP**. Save to a new local file outside the source tree. Copy the ZIP to the other Mac's local disk. **Import Project** works before an audit. Select the original ZIP and a parent directory. The app creates a new folder named after the ZIP with a -restored suffix. Open its Project directory. Repeat for each additional root.

The uncompressed ZIP contains Project files and manifest.json with SHA-256 checksums, executable flags, a skipped-entry count and dependency declarations from the last audit. Refresh before exporting and avoid concurrent changes. Maximum size is 128 MiB including metadata, with up to 10,000 files. Empty directories, symlinks, external dependencies, common generated directories and selected sensitive files such as .env files, private keys and databases are omitted. Check the restored project before retiring the original.

Optional GitHistory stores local objects, references and HEAD separately for ordinary checkouts. It excludes hooks, configuration and the index. It is not an active checkout. History may include deleted secrets, unreachable objects or incomplete data from shallow or shared repositories.

ZIPs are unencrypted. Inspect sensitive content before sharing. The importer accepts only this app's original ZIP layout, validates paths, ZIP structure, CRCs and SHA-256 before publishing a new directory, and never overwrites an existing destination. Checksums detect damage but cannot authenticate the sender. Import only trusted archives. No packages are installed and no Codex or ChatGPT registrations are changed.

## Migration Assistant

Run an audit on the source Mac, select **Migration Assistant**, choose one or more project folders and optionally select verified external references. Each checked directory includes its eligible subtree. Avoid selecting overlapping roots. Choose a local folder or locally mounted external SSD. The app creates an unencrypted Migration folder with numbered Project/Projects and Project/External entries and a migration.json manifest. Keep it intact. Sources are limited to the existing audit scope. The regular audit does not scan external volumes.

On the destination Mac, open **Migration Assistant** without an audit, choose **Compare with This Mac** and select the trusted Migration folder. Compare the recorded CPU, OS and detected tools with this Mac. Tool discovery checks common paths without executing software. Choose **Verify and Restore** and a destination parent. Files are copied in 1 MiB chunks, checked against SHA-256 and published in a new folder. The manifest is limited to 64 MiB. File sizes are limited by available storage and the filesystem. This mode skips Git history and uses the ZIP export exclusions. External references require manual relinking. No software is installed or executed.

## Conversations

The standard audit still reads only session headers. To read messages, select **Sessions** and open an individual Codex log. The reader checks its session ID and accepts logs under the configured sessions or archived_sessions directories up to 64 MiB. It reads user and assistant text from response_item messages. Other event formats, tools and attachments are omitted.

In **Conversations**, import an extracted ChatGPT conversations JSON array up to 128 MiB per file. The reader follows current_node through the mapping to display the active branch. Alternate replies, hidden messages, non-text parts and unsupported records are omitted. Search matches titles and message text in loaded conversations. Folder links come from explicit Codex project assignments or manual selections. Loaded text and links are held in memory. Clear them before sharing your screen or leaving the app.

**Export Markdown** writes a new plain-text file with the conversation and linked paths. In **Migration Assistant**, explicitly select any loaded chats to include as Project/Conversations Markdown files. These files are unencrypted and may contain sensitive material. The destination receives readable copies without changes to ChatGPT or Codex databases. Original JSON logs or exported files already inside a selected project tree may also be copied as ordinary project files. Review source folders before transfer.

## Duplicate analysis

After an audit, open **Duplicates**. Command-click up to 20 non-overlapping folders and select **Analyze Selection**. One folder is enough to find repeated files. Two complete, nonempty folders show all differences. For larger selections, possible versions must share at least half the combined relative paths and have at least one matching file at a common path. This heuristic cannot establish project ancestry.

The comparison reads regular files in chunks with SHA-256 and checks relative paths and content. It ignores timestamps, permissions, empty directories, ZIP exclusions and common build folders. An incomplete scan (including skipped links, access failures or the shared 50,000-entry limit) cannot establish project equality. Last modification dates cover checked files only. A 180-day inactivity flag does not prove abandonment.

Repeated bytes count extra nonempty file copies once per filesystem identity across the selection. Hard links are deduplicated. APFS clones, compression and sparse files can reduce actual storage savings. No files are modified or deleted.

## Disk Usage

Enable folder measurement in Scan locations and run the normal audit. Open **Disk Usage** directly from Overview or the sidebar. No backup, migration or file hashing is required. Folder sizes and top-level subfolders are ranked by logical bytes. Allocated block counts may include shared blocks. Parent and child rows overlap. Reveal a path in Finder to review it. The audit never deletes files.

**Builds, releases and archives** groups build, release, dist and target outputs, packages, disk images and ZIP candidates by path. App and archive packages have their own rows. Build folder sizes include nested packages. The default audit also checks ~/Library/Developer/Xcode/DerivedData by cache folder and Archives by archive, each with a separate 300,000-entry budget. Age filters use the newest measured file modification time and exclude incomplete scans. Neither names nor dates establish that a file can be removed.

**Largest files and Git** keeps the largest 100 files per measured root and offers size thresholds. It reports local .git storage, pack directory and LFS sizes. For standard SHA-1 Git indexes v2/v3 up to 32 MiB it checks whether displayed working paths occur in the index. This cannot determine historical blob sizes, identify deleted files within packs or distinguish an LFS pointer from the working file. Shared worktree storage outside the root is excluded. The default scan runs no Git commands. Detailed paths stay out of the redacted report.

## Versioned backups

Choose **Backups**, a dedicated private local or SSD folder and audited sources. Use **Back Up Now** or select an interval. Scheduling runs only while the window stays open and resets when sources or destination change or the app exits. Busy operations delay scheduled runs. The source must be available for each run.

Each run hashes eligible regular files, stores new content under objects and publishes a version manifest. Identical content is stored once. The displayed size includes objects and manifests in logical bytes. Keep the entire store together. No automatic pruning occurs. Backups are unencrypted and use the project transfer exclusions. They do not capture Git history, external links, application databases or filesystem metadata beyond executable status. Close active writers before backup. Verify checks a version's SHA-256 hashes. Restore verifies files while creating a new directory without overwriting existing data. Only open trusted stores.

## Git history and build review

**Disk Usage** charts the eight largest measured folders. Its optional **Analyze History** action runs the system Git executable on the selected repository using ls-tree, rev-list and cat-file. Hooks, optional locks, interactive prompts and lazy fetches are disabled. The action reads up to 128 MiB of metadata per command from local reachable history. It does not rewrite refs or remove objects.

The list ranks up to 200 unique blobs by original size. Stored sizes are Git's on-disk estimates and can depend on pack deltas. One representative path is shown for each blob. A path absent from HEAD may have been removed, renamed or introduced on another branch. The historical total is not recoverable space. Unreachable objects, unfetched history and external LFS payloads are outside this listing.

The old-build estimate counts nested candidates once. Review the exact path in Finder before moving anything. Only complete, recognized outputs older than 30 days offer individual confirmation. A second traversal compares regular-file identities, sizes, change times and modification times, and rejects links, empty subdirectories, nested Git metadata and incomplete trees. A successful move to macOS Trash refreshes the audit. The app never empties Trash. Archives and signing resources may be irreplaceable. Keep a backup.

## ChatGPT and Codex storage

Enable folder measurement and run an audit. Open **ChatGPT & Codex Storage** to filter by app, compare categories, expand paths and reveal folders in Finder. The scan uses metadata only, with a separate 300,000-entry limit. It measures the configured Codex home, known app support paths and named entries in the current user's Library caches, logs, containers, group containers, HTTP storage and WebKit. Other products, cloud data and arbitrary browser profiles are outside this view. It counts hard links once, skips symlinks and flags incomplete coverage. Logical byte totals do not predict physical disk savings.

The 30-day cache view shows only the older files within each listed folder. Modification time cannot establish whether a cache is still needed. Do not delete entire folders based on these figures. The cleanup assistant offers individual confirmation only for old, nonempty, user-owned files without additional hard links in recognized Library locations. These are top-level .tmp, .cache or .log cache files and .log files under Logs, including date directories. Quit the app first. Chap rechecks file identity, timestamps and size before moving one file to Trash and refreshing the audit. Database files, project folders, sessions, images, attachments and migration backups are for inspection only.

Chap stores up to 30 dates and category totals in local preferences per scope. The key uses a digest of scan locations and unavailable paths. Cancelled, budget-limited and extensively incomplete scans are excluded. This history and detailed paths are omitted from the redacted JSON report.

### Codex cache cleanup

Quit Codex and its helpers, then run an audit. Under **ChatGPT & Codex Storage → Codex cache cleanup**, review one cache at a time. This separate action covers the entire selected cache, including recent entries. It is restricted to Cache and Code Cache directly under ~/Library/Caches/Codex/Default or a single profile beneath its Partitions directory. Chap checks the local directory structure, ownership, file types, links and metadata before confirmation and repeats the checks before moving the directory to Trash. It checks for running Codex apps through macOS. No process is terminated.

This uses an observed cache layout and is not an official Codex reset command. Cached data may need to be downloaded again. Leave the item in Trash until you have reopened Codex and verified your projects. Space may remain occupied while the folder is in Trash. Chap does not empty it. The action never targets the entire profile, Application Support, session storage or ~/.codex.
