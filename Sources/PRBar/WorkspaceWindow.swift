import AppKit
import SwiftUI
import PRBarCore

@MainActor
final class WorkspaceWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?

    func show() {
        if window == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: WorkspaceView()))
            window.title = "PRBar Workspace"
            window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
            window.setContentSize(NSSize(width: 1080, height: 630))
            window.center()
            window.setFrameAutosaveName("PRBarWorkspace")
            window.isReleasedWhenClosed = false
            window.delegate = self
            self.window = window
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
    }
}

struct WorkspaceView: View {
    private enum Scope: String, CaseIterable {
        case all = "All", changed = "Changed", ahead = "Ahead", behind = "Behind"
        case untracked = "No upstream", linked = "Linked", quiet = "Quiet", prs = "Open PRs"
    }

    @AppStorage("workspaceFolder") private var path = WorktreeCounter.defaultSearchRoots()[0].path
    @State private var rows: [WorkspaceRow] = []
    @State private var pulls: [WorkspaceBranch: [WorkspacePR]] = [:]
    @State private var comparisons: [URL: LiveComparison] = [:]
    @State private var issues: [URL: String] = [:]
    @State private var syncing = false
    @State private var remoteMessage: String?
    @State private var showingAdvice = false
    @State private var search = ""
    @State private var scope = Scope.all
    @State private var includePRs = false
    @State private var request = UUID()
    @State private var loading = true
    @State private var message: String?
    @State private var scanned = Date()

    private func includes(_ row: WorkspaceRow, in filter: Scope) -> Bool {
        switch filter {
        case .all: true
        case .changed: (row.status?.changedFiles ?? 0) > 0
        case .ahead: ((includePRs ? comparisons[row.id]?.ahead : row.status?.ahead) ?? 0) > 0
        case .behind: ((includePRs ? comparisons[row.id]?.behind : row.status?.behind) ?? 0) > 0
        case .untracked: row.checkout?.branch != nil && row.status != nil && row.status?.upstream == nil
        case .linked: row.checkout?.isLinked == true
        case .quiet: row.quietWorktree(at: scanned)
        case .prs: row.key.flatMap { pulls[$0] }?.isEmpty == false
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button(action: chooseFolder) {
                    Label((path as NSString).abbreviatingWithTildeInPath, systemImage: "folder")
                        .lineLimit(1).truncationMode(.middle)
                }.help("Choose a workspace folder")
                Spacer()
                TextField("Filter folders, repos or branches", text: $search)
                    .textFieldStyle(.roundedBorder).frame(width: 230)
                Toggle("Live GitHub", isOn: $includePRs)
                    .help("Compare with GitHub and find open PRs now and every five minutes")
                    .onChange(of: includePRs) {
                        if !includePRs && scope == .prs { scope = .all }
                        if !includePRs { remoteMessage = nil }
                    }
                Button("Cleanup…") { showingAdvice = true }
                    .disabled(loading || rows.isEmpty)
                Button { request = UUID() } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }.keyboardShortcut("r").disabled(loading)
            }.padding(.bottom, 12)
            .padding([.horizontal, .top], 16)

            Picker("Show", selection: $scope) {
                ForEach(Scope.allCases.filter { includePRs || $0 != .prs }, id: \.self) { filter in
                    Text("\(filter.rawValue)  \(rows.filter { includes($0, in: filter) }.count)")
                        .tag(filter)
                }
            }.labelsHidden().pickerStyle(.segmented)
                .padding(.horizontal, 16).padding(.bottom, 14)

            if let message = message ?? remoteMessage {
                Label(message, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary).textSelection(.enabled)
                    .padding(.horizontal).padding(.bottom, 10)
            }
            Divider()
            results
            Divider()
            HStack {
                if loading || syncing { ProgressView().controlSize(.small) }
                Text(loading ? "Refreshing…" : syncing ? "Checking GitHub…" : "Scanned \(scanned.formatted(date: .omitted, time: .standard))")
                Spacer()
                Text(includePRs ? "Live comparison against the origin upstream or default branch. Hover over counts for details." : "Local upstream refs only. Quiet means the last commit in a linked checkout is at least 30 days old.")
            }.font(.caption).foregroundStyle(.secondary).padding(10)
        }
        .frame(minWidth: 900, minHeight: 420)
        .sheet(isPresented: $showingAdvice) { WorkspaceAdviceView(rows: rows) }
        .task(id: request) { await refresh() }
        .task(id: includePRs ? scanned : nil) {
            guard includePRs else { syncing = false; return }
            await refreshGitHub()
        }
        .task(id: path) { await watchFolders(URL(fileURLWithPath: path)) }
    }

    private var results: some View {
        let visible = rows.filter { includes($0, in: scope) && $0.matches(search) }
        return Table(visible) {
            TableColumn("Checkout") { row in
                HStack(spacing: 8) {
                    CheckoutActions(folder: row.id, linked: row.checkout?.isLinked == true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(row.id.lastPathComponent).fontWeight(.medium)
                        if let repo = row.checkout?.repository, let url = URL(string: "https://github.com/\(repo)") {
                            Link(repo, destination: url).font(.caption)
                        } else {
                            Text(row.checkout == nil ? "Unreadable" : "Local").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }.lineLimit(1).padding(.vertical, 6)
            }.width(min: 170, ideal: 218)
            TableColumn("Branch") { row in
                if let checkout = row.checkout {
                    Text(checkout.branch ?? "Detached HEAD").font(.system(.callout, design: .monospaced))
                        .lineLimit(1).truncationMode(.middle).help(checkout.branch ?? "Detached HEAD")
                } else { Text("Unavailable") }
            }.width(min: 130, ideal: 225)
            TableColumn("Files") { row in
                if let status = row.status {
                    Text(status.changedFiles == 0 ? "Clean" : "\(status.changedFiles) changed")
                        .foregroundStyle(status.changedFiles == 0 ? Color.secondary : Color.orange)
                } else {
                    Label("Error", systemImage: "exclamationmark.triangle").help(row.error ?? "")
                }
            }.width(96)
            TableColumn(includePRs ? "GitHub" : "Local upstream") { row in
                if includePRs {
                    if let live = comparisons[row.id] {
                        counts(live.ahead, live.behind).help("Compared with " + live.base)
                    } else {
                        Text(syncing ? "…" : "Unavailable").foregroundStyle(.secondary)
                            .help(issues[row.id] ?? "No GitHub origin")
                    }
                } else {
                    syncLabel(row.status).help(row.status?.upstream ?? "No tracked branch")
                }
            }.width(123)
            TableColumn("Last commit") { row in
                if let date = row.status?.lastCommit {
                    Text(date, style: .relative).help(date.formatted())
                        .foregroundStyle(row.quietWorktree(at: scanned) ? Color.orange : Color.secondary)
                } else { Text("—") }
            }.width(105)
            TableColumn("Open PR") { row in pullLinks(row) }.width(118)
        }
        .tableStyle(.inset(alternatesRowBackgrounds: true))
        .overlay {
            if visible.isEmpty {
                if loading { ProgressView() }
                else if rows.isEmpty {
                    ContentUnavailableView("No checkouts", systemImage: "folder",
                        description: Text("Choose a folder containing Git repositories."))
                } else {
                    ContentUnavailableView("No matching checkouts", systemImage: "line.3.horizontal.decrease.circle",
                        description: Text("Try another filter or search term."))
                }
            }
        }
    }

    private func syncLabel(_ status: WorkspaceStatus?) -> Text {
        guard let status else { return Text("—") }
        guard let ahead = status.ahead, let behind = status.behind else {
            return Text(status.upstream == nil ? "No upstream" : "Unavailable").foregroundColor(.secondary)
        }
        return counts(ahead, behind)
    }

    private func counts(_ ahead: Int, _ behind: Int) -> Text {
        if ahead == 0 && behind == 0 { return Text("Even").foregroundColor(.secondary) }
        return Text([ahead > 0 ? "↑ \(ahead)" : nil, behind > 0 ? "↓ \(behind)" : nil]
            .compactMap { $0 }.joined(separator: "  ")).bold()
    }

    @ViewBuilder private func pullLinks(_ row: WorkspaceRow) -> some View {
        if includePRs, let key = row.key {
            if let matches = pulls[key] {
                if let first = matches.first {
                    if matches.count == 1 {
                        Link(first.isDraft ? "#\(first.number) · Draft" : "#\(first.number)", destination: first.url)
                            .help(first.title)
                    } else {
                        Menu("\(matches.count) PRs") {
                            ForEach(matches, id: \.number) { pr in
                                Link("#\(pr.number) \(pr.title)", destination: pr.url)
                            }
                        }
                    }
                } else { Text("No same-repo PR").font(.caption).foregroundStyle(.secondary) }
            } else { Text(syncing ? "…" : "Unavailable").foregroundStyle(.secondary) }
        } else { Text("—").foregroundStyle(.secondary) }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.directoryURL = URL(fileURLWithPath: path)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        path = url.path
        rows = []
        resetRemote()
        search = ""
        scope = .all
        includePRs = false
        request = UUID()
    }

    // A shallow directory check catches both new folders and clones created
    // inside existing folders. Skip Git and network work while the set is stable.
    private func watchFolders(_ root: URL) async {
        var lastRefresh = Date()
        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            guard !loading, !syncing else { continue }
            let folders = await Task.detached { try? WorktreeCounter().checkoutFolders(at: root) }.value
            guard !Task.isCancelled else { return }
            if (includePRs && Date().timeIntervalSince(lastRefresh) >= 300) ||
                folders.map({ Set($0.map(\.path)) != Set(rows.map(\.id.path)) }) == true {
                lastRefresh = Date()
                request = UUID()
            }
        }
    }

    private func refresh() async {
        loading = true
        message = nil
        defer { if !Task.isCancelled { loading = false } }
        do {
            let next = try await WorktreeCounter().dashboardRows(at: URL(fileURLWithPath: path))
            try Task.checkCancellation()
            resetRemote()
            rows = next
            scanned = Date()
        } catch {
            guard !Task.isCancelled else { return }
            rows = []
            message = error.localizedDescription
            return
        }
    }

    private func resetRemote() {
        pulls = [:]
        comparisons = [:]
        issues = [:]
        remoteMessage = nil
    }

    private func refreshGitHub() async {
        syncing = true
        defer { if !Task.isCancelled { syncing = false } }
        let candidates = rows.filter { $0.checkout?.repository != nil }
        let keys = candidates.compactMap(\.key)
        guard !candidates.isEmpty else { return }
        let client: GitHubClient
        do { client = try GitHubClient() }
        catch { remoteMessage = error.localizedDescription; return }
        async let matches = client.workspacePullRequests(for: keys)
        await withTaskGroup(of: (URL, LiveComparison?, String?).self) { group in
            var pending = candidates.makeIterator()
            func enqueue() {
                guard !Task.isCancelled, let row = pending.next() else { return }
                group.addTask {
                    do { return (row.id, try await client.liveComparison(for: row), nil) }
                    catch { return (row.id, nil, error.localizedDescription) }
                }
            }
            for _ in 0..<4 { enqueue() }
            for await (id, comparison, issue) in group {
                guard !Task.isCancelled else { return }
                comparisons[id] = comparison
                issues[id] = issue
                enqueue()
            }
        }
        do {
            let result = try await matches
            try Task.checkCancellation()
            pulls = result
            if result.count < Set(keys).count { remoteMessage = "GitHub could not verify some branches." }
        } catch {
            guard !Task.isCancelled else { return }
            remoteMessage = "PR lookup failed. \(error.localizedDescription)"
        }
    }
}
