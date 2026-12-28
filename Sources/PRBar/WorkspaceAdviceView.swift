import AppKit
import SwiftUI
import PRBarCore

/// Suggests what to review. It has no actions that change a repository.
struct WorkspaceAdviceView: View {
    let rows: [WorkspaceRow]

    @Environment(\.dismiss) private var dismiss
    @State private var advice: WorkspaceAdvice?
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Cleanup suggestions").font(.title2.bold())
                Text("Based on local Git data as of your last fetch. PRBar won’t change anything, and being listed doesn’t mean something is safe to delete.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }.padding(16)
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }.padding(12)
        }
        .frame(width: 720, height: 540)
        .onExitCommand { dismiss() }
        .task {
            do {
                advice = try await WorktreeCounter().advice(for: rows)
            } catch {
                if !Task.isCancelled { message = error.localizedDescription }
            }
        }
    }

    @ViewBuilder private var content: some View {
        if let message {
            ContentUnavailableView("Couldn’t check this workspace", systemImage: "exclamationmark.triangle",
                description: Text(message))
        } else if let advice {
            if advice.items.isEmpty && advice.notes.isEmpty {
                ContentUnavailableView("Nothing to review", systemImage: "checkmark.circle",
                    description: Text("No stale branches, stale worktrees or duplicate clones were found."))
            } else {
                List {
                    ForEach(WorkspaceAdvice.Kind.allCases, id: \.self) { kind in
                        let items = advice.items.filter { $0.kind == kind }
                        if !items.isEmpty {
                            Section("\(title(kind)) (\(items.count))") {
                                ForEach(items) { itemView($0) }
                            }
                        }
                    }
                    if !advice.notes.isEmpty {
                        Section("Not checked") {
                            ForEach(Array(advice.notes.enumerated()), id: \.offset) { _, note in
                                Label(note, systemImage: "questionmark.circle").foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        } else {
            ProgressView("Checking local branches and worktrees…")
        }
    }

    private func title(_ kind: WorkspaceAdvice.Kind) -> String {
        switch kind {
        case .branch: "Stale branches"
        case .worktree: "Stale worktrees"
        case .duplicate: "Duplicate clones"
        }
    }

    private func itemView(_ item: WorkspaceAdvice.Item) -> some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                Text(item.title).fontWeight(.medium)
                Text(item.facts.joined(separator: item.kind == .duplicate ? "\n" : " · "))
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(item.steps, id: \.self) { step in
                    Text("• \(step)").font(.callout)
                }
            }
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button { NSWorkspace.shared.activateFileViewerSelecting(item.folders) } label: {
                Image(systemName: "folder")
            }
            .buttonStyle(.borderless)
            .help("Show in Finder")
            .accessibilityLabel("Show \(item.title) in Finder")
        }.padding(.vertical, 5)
    }
}
