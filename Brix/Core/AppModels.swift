import SwiftUI

enum Route: Hashable, Codable {
    case overview, projects, recentFiles, terminals, git, databases, docker, ssh, servers, dbConnections, customize
    case workspace(ProjectID)
    case projectSettings(ProjectID)
    case projectHome(ProjectID)
    case remoteFiles(ResourceID)

    var title: String {
        switch self {
        case .overview: "Overview"
        case .projects: "Projects"
        case .recentFiles: "Recent Files"
        case .terminals: "Terminals"
        case .git: "Git"
        case .databases: "Databases"
        case .docker: "Docker"
        case .ssh: "Servers"
        case .servers: "Server Health"
        case .dbConnections: "Databases"
        case .customize: "Customize"
        case .workspace: "Workspace"
        case .projectSettings: "Project Settings"
        case .projectHome: "Project"
        case .remoteFiles: "Server Files"
        }
    }

    var symbol: String {
        switch self {
        case .overview: "square.grid.2x2"
        case .projects: "square.stack.3d.up"
        case .recentFiles: "clock"
        case .terminals: "terminal"
        case .git: "arrow.triangle.branch"
        case .databases: "cylinder.split.1x2"
        case .docker: "shippingbox"
        case .ssh: "globe"
        case .servers: "server.rack"
        case .dbConnections: "link"
        case .customize: "slider.horizontal.3"
        case .workspace, .projectSettings, .projectHome: "folder"
        case .remoteFiles: "externaldrive.connected.to.line.below"
        }
    }

    /// ⌘1–7 main sections.
    static let numbered: [Route] = [.overview, .projects, .terminals, .git, .databases, .docker, .ssh]

    var projectID: ProjectID? {
        switch self {
        case .workspace(let id), .projectSettings(let id), .projectHome(let id): id
        default: nil
        }
    }
}

/// Everything the user saves, minus secrets. Persisted as library.json.
struct SavedPrompt: Codable, Identifiable, Hashable {
    var id = UUID().uuidString
    var name: String
    var text: String
}

struct Library: Codable {
    /// Format of library.json, saved with it; bumped when a change can't be read
    /// by older builds. A file from a newer build isn't saved over unasked.
    static let currentSchema = 1
    var schemaVersion = Library.currentSchema
    var projects: [Project] = []
    var hosts: [SSHHost] = []
    var databases: [DatabaseConnection] = []
    var docker: [DockerTarget] = []
    var links = ProjectLinks()
    var recentFiles: [RecentFile] = []
    var customPresets: [CustomPreset] = []
    /// Prompts kept to use again, in any project.
    var prompts: [SavedPrompt] = []
    var defaultLayout: DockLayout = .preset(.code)
    var queryHistory: [QueryHistoryEntry] = []
    var hasOnboarded = false
    var openProjects: [ProjectID] = []
    var notificationsAsked = false
    /// The first-launch guide was shown (or skipped).
    var guideSeen = false
    /// Agent alerts (done, waiting), newest first, so missed ones can be read later.
    var notices: [AgentNotice] = []
    /// Terminals not tied to a project (Terminals screen), restarted on launch.
    var globalSessions: [SessionDescriptor] = []
    /// Compose stacks the user attached to projects.
    var stacks: [ComposeStack] = []
    var globalTree = PaneTree()
    /// The user dragged projects into their own order (pinned still go first).
    var manualProjectOrder = false
    /// Live wire: what agents, builds and the user did, newest first.
    var activity: [ActivityEvent] = []
    /// Results of Run tasks started from Brix, newest first.
    var builds: [BuildRecord] = []
    /// Daily totals for sparklines, keyed "metric|id|yyyy-MM-dd".
    var daily: [String: Double] = [:]
    /// When Home was last left, for "since your last visit".
    var lastHomeVisit: Date?
    /// Nested repositories the user removed; not added back on the next scan.
    var dismissedRepos: Set<String> = []
    /// Projects, servers, databases and the like this build couldn't read and
    /// left out when loading. Not saved.
    var skippedOnLoad = 0

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, projects, hosts, databases, docker, links, recentFiles, customPresets, defaultLayout, queryHistory, hasOnboarded,
             openProjects, notificationsAsked, guideSeen, notices, globalSessions, stacks, globalTree, manualProjectOrder, activity, builds,
             daily, lastHomeVisit, dismissedRepos, prompts
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = (try? c.decode(Int.self, forKey: .schemaVersion)) ?? Library.currentSchema
        // User data: a missing key defaults and an entry this build can't read is
        // left out (and counted), but a value that isn't a list at all throws so
        // the caller keeps the file instead of saving an empty library over it.
        var skipped = 0
        projects = try c.decodeEach(Project.self, forKey: .projects, skipped: &skipped)
        hosts = try c.decodeEach(SSHHost.self, forKey: .hosts, skipped: &skipped)
        databases = try c.decodeEach(DatabaseConnection.self, forKey: .databases, skipped: &skipped)
        docker = try c.decodeEach(DockerTarget.self, forKey: .docker, skipped: &skipped)
        links = try c.decodeIfPresent(ProjectLinks.self, forKey: .links) ?? ProjectLinks()
        skipped += links.skippedOnLoad
        customPresets = try c.decodeEach(CustomPreset.self, forKey: .customPresets, skipped: &skipped)
        prompts = c.contains(.prompts) ? try c.decodeEach(SavedPrompt.self, forKey: .prompts, skipped: &skipped) : []
        stacks = try c.decodeEach(ComposeStack.self, forKey: .stacks, skipped: &skipped)
        skippedOnLoad = skipped
        // Convenience state: fall back to defaults.
        var ignored = 0
        recentFiles = (try? c.decodeEach(RecentFile.self, forKey: .recentFiles, skipped: &ignored)) ?? []
        defaultLayout = (try? c.decode(DockLayout.self, forKey: .defaultLayout)) ?? .preset(.code)
        // Still named after a built-in preset means unchanged, so it follows the preset's current panels.
        if let p = BuiltinPreset(rawValue: defaultLayout.presetName ?? "") { defaultLayout = .preset(p) }
        queryHistory = (try? c.decodeEach(QueryHistoryEntry.self, forKey: .queryHistory, skipped: &ignored)) ?? []
        hasOnboarded = (try? c.decode(Bool.self, forKey: .hasOnboarded)) ?? false
        openProjects = (try? c.decode([ProjectID].self, forKey: .openProjects)) ?? []
        notificationsAsked = (try? c.decode(Bool.self, forKey: .notificationsAsked)) ?? false
        guideSeen = (try? c.decode(Bool.self, forKey: .guideSeen)) ?? false
        notices = (try? c.decodeEach(AgentNotice.self, forKey: .notices, skipped: &ignored)) ?? []
        globalSessions = (try? c.decodeEach(SessionDescriptor.self, forKey: .globalSessions, skipped: &ignored)) ?? []
        globalTree = (try? c.decode(PaneTree.self, forKey: .globalTree)) ?? PaneTree()
        manualProjectOrder = (try? c.decode(Bool.self, forKey: .manualProjectOrder)) ?? false
        activity = (try? c.decodeEach(ActivityEvent.self, forKey: .activity, skipped: &ignored)) ?? []
        builds = (try? c.decodeEach(BuildRecord.self, forKey: .builds, skipped: &ignored)) ?? []
        daily = (try? c.decode([String: Double].self, forKey: .daily)) ?? [:]
        lastHomeVisit = try? c.decode(Date.self, forKey: .lastHomeVisit)
        dismissedRepos = (try? c.decode(Set<String>.self, forKey: .dismissedRepos)) ?? []
    }

    static var sample: Library {
        var l = Library()
        l.projects = MockData.projects
        l.hosts = MockData.hosts
        l.databases = MockData.databases
        l.docker = MockData.docker
        l.links = MockData.links
        l.hasOnboarded = true
        l.recentFiles = [
            RecentFile(project: "atlas-web", path: "src/components/PaymentForm.tsx", openedAt: MockData.ago(5 * 60)),
            RecentFile(project: "atlas-web", path: "src/app/checkout/page.tsx", openedAt: MockData.ago(9 * 60)),
            RecentFile(project: "atlas-web", path: "src/lib/stripe/intent.ts", openedAt: MockData.ago(14 * 60)),
            RecentFile(project: "atlas-api", path: "internal/payments/handler.go", openedAt: MockData.ago(3600)),
            RecentFile(project: "atlas-api", path: "migrations/0012_payment_intents.sql", openedAt: MockData.ago(4000)),
            RecentFile(project: "billing-service", path: "app/Services/InvoiceTotals.php", openedAt: MockData.ago(86400)),
            RecentFile(project: "ml-pipelines", path: "flows/daily_rollup.py", openedAt: MockData.ago(2 * 86400)),
            RecentFile(project: "atlas-web", path: "CLAUDE.md", openedAt: MockData.ago(3 * 86400))
        ]
        l.queryHistory = [
            QueryHistoryEntry(sql: "select u.plan,\n       count(distinct b.user_id) as buyers,\n       sum(p.amount_cents) / 100.0 as revenue\nfrom bookings b\njoin users u on u.id = b.user_id\njoin payments p on p.booking_id = b.id\nwhere b.created_at > now() - interval '7 days'\n  and p.status = 'succeeded'\ngroup by u.plan\norder by revenue desc;", connectionID: "atlas_dev", ranAt: Date(), rows: 4, ms: 38),
            QueryHistoryEntry(sql: "select * from users where plan = 'enterprise' limit 50;", connectionID: "atlas_dev", ranAt: MockData.ago(14 * 60), rows: 50, ms: 18),
            QueryHistoryEntry(sql: "select status, count(*) from bookings group by status;", connectionID: "atlas_dev", ranAt: MockData.ago(31 * 60), rows: 4, ms: 42),
            QueryHistoryEntry(sql: "update payments set status = 'succeeded' where id = 90412;", connectionID: "atlas_dev", ranAt: MockData.ago(7200), rows: 1, ms: 6),
            QueryHistoryEntry(sql: "select * from bookigns limit 10;", connectionID: "atlas_dev", ranAt: MockData.ago(10800), rows: 0, ms: 0, error: "relation does not exist"),
            QueryHistoryEntry(sql: "explain analyze select * from audit_log where created_at > now() - interval '1 day';", connectionID: "atlas_dev", ranAt: MockData.ago(86400), rows: 9, ms: 233)
        ]
        l.openProjects = ["atlas-web"]
        return l
    }
}

extension KeyedDecodingContainer {
    /// A list read entry by entry: one this build can't read (an unknown kind, a
    /// missing field) is skipped, counted and logged instead of failing them all.
    /// An absent key is an empty list; a value that isn't a list throws.
    func decodeEach<T: Decodable>(_ type: T.Type, forKey key: Key, skipped: inout Int) throws -> [T] {
        guard contains(key), try !decodeNil(forKey: key) else { return [] }
        var list = try nestedUnkeyedContainer(forKey: key)
        var out: [T] = []
        while !list.isAtEnd {
            do {
                out.append(try list.decode(T.self))
            } catch {
                // Step past the bad entry; a failed decode doesn't move on by itself.
                _ = try? list.decode(SkipEntry.self)
                skipped += 1
                PerfMonitor.shared.note("skipped a \(T.self) in \(key.stringValue): \(error)")
            }
        }
        return out
    }
}

private struct SkipEntry: Decodable {
    init(from decoder: Decoder) {}
}

struct Toast: Identifiable, Equatable {
    enum Kind { case success, error, info, progress }
    let id = UUID()
    var kind: Kind
    var title: String
    var detail: String? = nil
    /// Clicking the toast opens this session.
    var sessionID: String? = nil
}

/// Native alert for destructive and production actions.
struct Confirmation: Identifiable {
    let id = UUID()
    var title: String
    var message: String
    var confirmTitle: String
    var destructive = true
    /// The user has to type this exactly to confirm (a Production database's name).
    var typeToConfirm: String? = nil
    var action: () -> Void
    var onCancel: (() -> Void)? = nil
    /// A third button (AI control's "Always Allow"): its own answer, run instead of `action`.
    var alwaysTitle: String? = nil
    var always: (() -> Void)? = nil
}

enum ActiveSheet: Identifiable {
    case addProject
    /// Add Project, starting with a new folder to name.
    case newProject
    case editHost(SSHHost?)
    case editDatabase(DatabaseConnection?)
    case addDocker
    /// nil saves the default layout from Customize.
    case savePreset(ProjectID?)
    case chooseAgent(ProjectID)
    case importConnections
    case editFile(FileRef)
    case editAgent(AgentConfig?)
    case newFile(ProjectID, isDirectory: Bool, parent: String)
    case renameFile(ProjectID, path: String)
    case newBranch(ProjectID)
    /// A worktree on a new branch, with an agent in it.
    case newWorktree(ProjectID)
    case stash(ProjectID)
    /// Saved prompts; with text, starts a new one from it.
    case prompts(String?)
    case newPullRequest(ProjectID)
    case pullRequest(ProjectID, GitHubPR)
    case renameSession(String)
    case renamePanel(ProjectID, String)
    /// Copy tables from a connection; optionally starting at a schema and tables.
    case copyDatabase(ResourceID, schema: String?, tables: [String]?)

    var id: String {
        switch self {
        case .addProject: "addProject"
        case .newProject: "newProject"
        case .editHost(let h): "host-\(h?.id ?? "new")"
        case .editDatabase(let d): "db-\(d?.id ?? "new")"
        case .addDocker: "docker"
        case .savePreset(let p): "preset-\(p ?? "default")"
        case .chooseAgent(let p): "agent-\(p)"
        case .importConnections: "import"
        case .editFile(let f): "file-\(f.id)"
        case .editAgent(let a): "edit-agent-\(a?.id ?? "new")"
        case .newFile(let p, let d, let parent): "new-\(p)-\(d)-\(parent)"
        case .renameFile(let p, let path): "rename-\(p)-\(path)"
        case .newBranch(let p): "branch-\(p)"
        case .newWorktree(let p): "worktree-\(p)"
        case .stash(let p): "stash-\(p)"
        case .prompts: "prompts"
        case .newPullRequest(let p): "newpr-\(p)"
        case .pullRequest(let p, let pr): "pr-\(p)-\(pr.number)"
        case .renameSession(let s): "session-\(s)"
        case .renamePanel(let p, let id): "panel-\(p)-\(id)"
        case .copyDatabase(let d, let s, let t): "copy-\(d)-\(s ?? "")-\(t?.joined(separator: ",") ?? "")"
        }
    }
}

enum InspectorSelection: Equatable {
    case none
    case file(ProjectID, String)
    case project(ProjectID)
    case session(String)
    case host(ResourceID)
    case table(ResourceID, DBObject)
    case commit(ProjectID, String)
}

/// Grid of agent/terminal panes in the "Agents & Terminals" centre mode.
struct PaneTab: Codable, Hashable, Identifiable {
    var id: String = UUID().uuidString
    var title: String
    var panes: [String]
    var vertical = false
}

/// Enough to recreate a live terminal after relaunch.
struct SessionDescriptor: Codable, Hashable {
    var id: String
    var title: String
    var kind: SessionKind
    var hostID: ResourceID?
    var cwd: String
    var command: String?
    var agentID: String?
    /// Agent conversation id for resume (Claude Code session id, Codex session id).
    var externalID: String?
    var task: String?
    /// Shown as a chat rather than a terminal (Claude Code); nil before this existed.
    var isChat: Bool?
    /// Finished work you hadn't looked at when Brix quit (shown as Done again); nil when read.
    var unread: Bool? = nil
    /// TerminalSession.envTag; nil before this existed.
    var envTag: EnvTag? = nil
    var envDatabases: Bool? = nil
}

extension SessionDescriptor {
    init(_ s: TerminalSession) {
        self.init(id: s.id, title: s.title, kind: s.kind, hostID: s.hostID, cwd: s.cwd, command: Self.command(of: s),
                  agentID: s.agentID, externalID: s.externalID, task: s.task.isEmpty ? nil : s.task, isChat: s.kind == .agent ? s.isChat : nil,
                  unread: s.unseen ? true : nil, envTag: s.envTag, envDatabases: s.envDatabases ? true : nil)
    }

    /// What a logs tail or server shell runs, so it comes back running it (a
    /// logs session used to come back as a bare shell). Their `process` keeps
    /// the command they were started with; a plain server shell's is "ssh".
    private static func command(of s: TerminalSession) -> String? {
        switch s.kind {
        case .agent: "agent"
        case .logs: s.process
        case .server: s.process == "ssh" ? nil : s.process
        case .shell: nil
        }
    }

    /// A logs session saved without its command would come back as an empty
    /// shell (and piled up as orphan "logs" shells): it isn't restored.
    var restorable: Bool { kind != .logs || command != nil }
}

enum DiffMode: String, Codable { case unified, split }

/// Per-project workspace state, persisted to workspaces/<id>.json.
struct WorkspaceState: Codable {
    var layout: DockLayout
    var openFiles: [String] = []
    var activeFile: String? = nil
    var splitFile: String? = nil
    var expanded: Set<String> = []
    var selection: String? = nil
    /// Split groups of terminal and agent tabs in the centre.
    var panes = PaneTree()
    var panelSession: [String: String] = [:]
    var sessions: [SessionDescriptor] = []
    var diffMode: DiffMode = .unified
    var reviewFile: String? = nil
    var markdownRendered = true
    /// This project's own arrangement for each layout it has used (docks and
    /// tiles), keyed by preset name, so switching Code ↔ Agent comes back as left.
    var presetArrangements: [String: CustomPreset] = [:]
    /// The API panel's requests, environments and history.
    var api = APIWorkspace()

    init(layout: DockLayout) { self.layout = layout }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        layout = (try? c.decode(DockLayout.self, forKey: .layout)) ?? .preset(.code)
        openFiles = (try? c.decode([String].self, forKey: .openFiles)) ?? []
        activeFile = try? c.decode(String.self, forKey: .activeFile)
        splitFile = try? c.decode(String.self, forKey: .splitFile)
        expanded = (try? c.decode(Set<String>.self, forKey: .expanded)) ?? []
        selection = try? c.decode(String.self, forKey: .selection)
        if let tree = try? c.decode(PaneTree.self, forKey: .panes) {
            panes = tree
        } else {
            // Files from before split groups.
            let old = try? decoder.container(keyedBy: LegacyKeys.self)
            let tabs = (try? old?.decode([PaneTab].self, forKey: .paneTabs)) ?? []
            panes = PaneTree(legacy: tabs, active: (try? old?.decode(String.self, forKey: .activePaneTab)) ?? nil)
        }
        panelSession = (try? c.decode([String: String].self, forKey: .panelSession)) ?? [:]
        // Like the default layout: an unchanged preset follows the preset's current panels,
        // unless a docked terminal holds a session it would lose.
        if panelSession.isEmpty, let p = BuiltinPreset(rawValue: layout.presetName ?? "") { layout = .preset(p) }
        sessions = (try? c.decode([SessionDescriptor].self, forKey: .sessions)) ?? []
        diffMode = (try? c.decode(DiffMode.self, forKey: .diffMode)) ?? .unified
        reviewFile = try? c.decode(String.self, forKey: .reviewFile)
        markdownRendered = (try? c.decode(Bool.self, forKey: .markdownRendered)) ?? true
        presetArrangements = (try? c.decode([String: CustomPreset].self, forKey: .presetArrangements)) ?? [:]
        if c.contains(.api) {
            do { api = try c.decode(APIWorkspace.self, forKey: .api) } catch { api.dropped = 1 }
        }
    }

    private enum LegacyKeys: String, CodingKey { case paneTabs, activePaneTab }
}

/// A custom popover drawn above all islands (dock menu, Add panel menu).
struct PopoverRequest: Identifiable {
    enum Kind: Equatable {
        case dock(String)
        case addPanel(DockSide)
        /// Add Panel menu adding into a pane of the tiled centre.
        case addTab(String)
    }
    let id = UUID()
    var kind: Kind
    /// Anchor in the root coordinate space.
    var anchor: CGRect
    var projectID: ProjectID?
    /// Centre in the window instead of anchoring (used by toolbar and menus).
    var centred = false
}

/// One agent alert, kept in the notification list.
struct AgentNotice: Codable, Identifiable, Hashable {
    var id = UUID().uuidString
    var date = Date()
    var title: String
    var body: String
    var sessionID: String
    var read = false
}
