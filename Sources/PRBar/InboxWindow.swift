import AppKit
import Observation
import PRBarCore
import SwiftUI

@MainActor
final class InboxWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private let model = InboxModel()

    func show(repos: [TrackedRepo]) {
        if window == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: InboxView(model: model)))
            window.title = "PRBar Inbox"
            window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
            window.setContentSize(NSSize(width: 980, height: 600))
            window.center()
            window.setFrameAutosaveName("PRBarInbox")
            window.isReleasedWhenClosed = false
            window.delegate = self
            self.window = window
        }
        model.load(repos: repos)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        model.cancel()
    }
}

@MainActor
@Observable
private final class InboxModel {
    private(set) var repos: [TrackedRepo] = []
    private(set) var snapshot = InboxSnapshot()
    private(set) var items: [InboxItem] = []
    private(set) var loading = false
    private(set) var failure: String?
    private(set) var refreshedAt: Date?
    @ObservationIgnored private var task: Task<Void, Never>?

    func load(repos: [TrackedRepo]) {
        self.repos = repos
        let ids = Set(repos.map(\.id))
        apply(InboxSnapshot(results: snapshot.results.filter { ids.contains($0.repo.id) }))
        refresh()
    }

    func refresh() {
        cancel()
        failure = nil
        guard !repos.isEmpty else { return }
        loading = true
        task = Task { [repos] in
            do {
                let next = try await GitHubClient().fetchInbox(repos: repos)
                guard !Task.isCancelled else { return }
                apply(next.retainingItems(from: snapshot))
                if next.results.contains(where: \.loaded) { refreshedAt = Date() }
            } catch {
                guard !Task.isCancelled else { return }
                failure = error.localizedDescription
            }
            loading = false
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        loading = false
    }

    private func apply(_ next: InboxSnapshot) {
        snapshot = next
        items = next.items
    }
}

private struct InboxView: View {
    let model: InboxModel
    @State private var filter = InboxFilter.all
    @State private var search = ""
    @State private var selection = Set<InboxItem.ID>()
    @State private var showProblems = false
    @FocusState private var searchFocused: Bool

    var body: some View {
        let found = model.items.filter { $0.matches(search: search) }
        let visible = found.filter { $0.matches(filter) }
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Picker("Show", selection: $filter) {
                    ForEach(InboxFilter.allCases, id: \.self) { option in
                        Text("\(option.rawValue)  \(found.filter { $0.matches(option) }.count)").tag(option)
                    }
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
                Spacer()
                TextField("Search title, number, author or repo", text: $search)
                    .textFieldStyle(.roundedBorder).frame(minWidth: 160, maxWidth: 260)
                    .focused($searchFocused)
                    .onExitCommand { search = "" }
                    .background {
                        Button("Search") { searchFocused = true }
                            .keyboardShortcut("f").opacity(0).accessibilityHidden(true)
                    }
                Button { model.refresh() } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }.keyboardShortcut("r").disabled(model.loading || model.repos.isEmpty)
            }.padding(16)

            if let failure = model.failure {
                Label(failure, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16).padding(.bottom, 12)
            } else if !model.snapshot.problems.isEmpty {
                problemBanner
            }
            Divider()
            table(visible)
            Divider()
            HStack(spacing: 8) {
                if model.loading { ProgressView().controlSize(.small) }
                Text(status)
                Spacer()
                Text("\(visible.count) of \(model.items.count) pull requests")
            }.font(.caption).foregroundStyle(.secondary).padding(10)
        }
        .frame(minWidth: 820, minHeight: 380)
    }

    private var status: String {
        if model.loading { return "Refreshing…" }
        guard let date = model.refreshedAt else { return "Not loaded" }
        return "Updated \(date.formatted(date: .omitted, time: .shortened))"
    }

    private var problemBanner: some View {
        let problems = model.snapshot.problems
        return HStack {
            Label("\(problems.count) of \(model.snapshot.results.count) repositories had problems",
                  systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Button("Details") { showProblems = true }
                .popover(isPresented: $showProblems, arrowEdge: .bottom) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            ForEach(problems, id: \.repo.id) { result in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(result.repo.fullName).fontWeight(.medium)
                                    Text(result.problem ?? "").foregroundStyle(.secondary)
                                }
                            }
                        }.textSelection(.enabled).padding(16)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(width: 420, height: 220)
                }
            Spacer()
        }.padding(.horizontal, 16).padding(.bottom, 12)
    }

    private func table(_ visible: [InboxItem]) -> some View {
        Table(visible, selection: $selection) {
            TableColumn("Pull request") { item in
                let pull = item.pullRequest
                VStack(alignment: .leading, spacing: 3) {
                    Link(destination: pull.url) {
                        Text(verbatim: pull.title).fontWeight(.medium).lineLimit(1).truncationMode(.tail)
                    }.help(pull.title)
                    Text(verbatim: "#\(pull.number) by \(pull.authorLogin)\(pull.isDraft ? " · Draft" : "")")
                        .font(.caption).foregroundStyle(.secondary)
                }.lineLimit(1).padding(.vertical, 5)
            }.width(min: 260, ideal: 440)
            TableColumn("Repository") { item in
                Link(item.repo.displayName, destination: item.repo.pullsURL)
                    .lineLimit(1).help(item.repo.fullName)
            }.width(min: 90, ideal: 140)
            TableColumn("CI") { item in ciLabel(item) }.width(90)
            TableColumn("Review") { item in reviewLabel(item) }.width(145)
            TableColumn("Updated") { item in
                Text(item.updatedAt, format: .relative(presentation: .named))
                    .foregroundStyle(.secondary).help(item.updatedAt.formatted())
            }.width(115)
        }
        .tableStyle(.inset(alternatesRowBackgrounds: true))
        .contextMenu(forSelectionType: InboxItem.ID.self) { urls in
            if !urls.isEmpty {
                Button("Open in Browser") { open(urls) }
                Button(urls.count == 1 ? "Copy Link" : "Copy Links") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(
                        urls.map(\.absoluteString).sorted().joined(separator: "\n"), forType: .string
                    )
                }
            }
        } primaryAction: { open($0) }
        .overlay { if visible.isEmpty { emptyState } }
    }

    @ViewBuilder private var emptyState: some View {
        if model.repos.isEmpty {
            ContentUnavailableView("No repositories", systemImage: "tray",
                description: Text("Add repositories in PRBar’s Repos window."))
        } else if !model.items.isEmpty {
            ContentUnavailableView("No matching pull requests", systemImage: "line.3.horizontal.decrease.circle",
                description: Text("Try another filter or search term."))
        } else if model.loading {
            ProgressView("Loading pull requests…")
        } else if model.failure != nil || !model.snapshot.problems.isEmpty {
            ContentUnavailableView("Couldn’t load everything", systemImage: "exclamationmark.triangle",
                description: Text("No pull requests were found in the repositories that loaded."))
        } else {
            ContentUnavailableView("No open pull requests", systemImage: "checkmark.circle")
        }
    }

    @ViewBuilder private func ciLabel(_ item: InboxItem) -> some View {
        switch item.ci {
        case .failing:
            Link(destination: item.pullRequest.url.appendingPathComponent("checks")) {
                Label("Failing", systemImage: "xmark.circle.fill").foregroundStyle(.red)
            }.help("Open checks")
        case .pending: Label("Pending", systemImage: "clock").foregroundStyle(.orange)
        case .passing: Label("Passing", systemImage: "checkmark.circle").foregroundStyle(.green)
        case .none: Text("—").foregroundStyle(.secondary).help("No checks reported")
        }
    }

    @ViewBuilder private func reviewLabel(_ item: InboxItem) -> some View {
        if item.viewerReviewRequested {
            Link(destination: item.pullRequest.url.appendingPathComponent("files")) {
                Label("Review requested", systemImage: "eye.fill")
            }.help("Your review is requested. Open the changed files.")
        } else {
            Text(item.pullRequest.reviewDecision?.label ?? "—").foregroundStyle(.secondary)
        }
    }

    private func open(_ urls: Set<URL>) {
        urls.forEach { NSWorkspace.shared.open($0) }
    }
}
