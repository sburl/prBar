import AppKit
import PRBarCore
import SwiftUI

struct CheckoutActions: View {
    let folder: URL
    let linked: Bool
    @State private var failure: String?

    var body: some View {
        Menu {
            Button("Open in Finder") { NSWorkspace.shared.open(folder) }
            Button("Open in Terminal") { run("/usr/bin/open", ["-b", "com.apple.Terminal", folder.path]) }
            Button("Open in T3 Code") {
                let home = FileManager.default.homeDirectoryForCurrentUser.path
                let candidates = ["\(home)/.local/bin/t3", "/opt/homebrew/bin/t3", "/usr/local/bin/t3"]
                guard let cli = candidates.first(where: FileManager.default.isExecutableFile(atPath:)) else {
                    failure = "Install the t3 command to open this checkout in T3 Code."
                    return
                }
                run(cli, ["app", folder.path])
            }
            Button("Copy Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(folder.path, forType: .string)
            }
        } label: {
            Image(systemName: linked ? "link" : "folder")
                .foregroundStyle(Color.accentColor)
        }
        .menuStyle(.borderlessButton).fixedSize()
        .accessibilityLabel("Open \(folder.lastPathComponent)")
        .help("Open \(folder.path) in Finder, Terminal or T3 Code")
        .alert("Couldn’t open checkout", isPresented: Binding(
            get: { failure != nil }, set: { if !$0 { failure = nil } }
        )) { Button("OK") {} } message: { Text(failure ?? "") }
    }

    private func run(_ executable: String, _ arguments: [String]) {
        Task {
            do {
                let result = try await FoundationProcessRunner().run(
                    executable: URL(fileURLWithPath: executable), arguments: arguments,
                    environment: GitHubClient.defaultEnvironment()
                )
                if result.exitCode != 0 {
                    failure = result.stderrString.isEmpty ? "Check that the application is running." : result.stderrString
                }
            } catch { failure = error.localizedDescription }
        }
    }
}
