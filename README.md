# prBar

Tiny macOS menu extra that shows how many GitHub pull requests are open on the repos you care about.

Inspired by [CodexBar](https://github.com/steipete/codexbar), but it is a separate app. It talks to GitHub through the `gh` CLI already logged in on your Mac. No extra token is stored.

The bar is a compact run of counts in repo order, for example `19·10·7·16`. Repos with zero open PRs are left out of the bar (all-zero shows `0`). Hover for names. Open a repo in the menu to see every open PR.

## Install

macOS 14+, [Swift 6.0+ / Xcode CLT](https://developer.apple.com/xcode/), and [`gh`](https://cli.github.com/) (`brew install gh && gh auth login`). Private repos need `repo` scope.

```bash
curl -fsSL https://raw.githubusercontent.com/sburl/prBar/main/install.sh | bash
```

That clones, builds, and drops `~/Applications/prBar.app` (no Dock icon). On first launch, **Repos…** opens so you can add repositories. **Open at Login** is in the menu.

From a checkout:

```bash
./scripts/run.sh
```

The CLI is named `prbar-cli` because macOS filesystems treat `prbar` and `prBar` as the same file.

See [`config.example.json`](config.example.json) for the file format (`~/.config/prbar/config.json`).

## PR Inbox

Choose **PR Inbox…** from the menu to browse open PRs across your configured repositories, including drafts and dependency updates. Filter by **Needs my review** or **Failing CI** and search by repository, author, number or title. Click the title to open a PR, or the failure or review link to inspect checks or files. Press ⌘R to refresh. If a repository fails to load, previously loaded items are marked as earlier results.

## Features

- Pick any GitHub repos (`owner/name` or a github.com URL)
- Set a display name and two-letter abbreviation when adding; edit them later in the list
- Drag to reorder; add and remove from **Repos…** (⌘,)
- Menu header totals open PRs, branches, and worktrees across all repos; each repo row shows its own counts, e.g. `Acorn-Compute  28 PRs | 151 branches | 64 worktrees`
- Repos with zero open PRs sink to the bottom of the menu (and are hidden from the bar)
- Branch counts come from GitHub; worktree counts come from a local clone, auto-detected at `~/developer/<name>` or `~/Developer/<name>`, or set per repo with `localPath` in the config file
- PR rows show the opened date in your Mac's time zone, then CI for the head commit: `✓` passing, `✗` failing, `⧖` pending, `·` no checks; `⇢` follows when the PR is in the merge queue
  - Known limit: the per-repo `gh pr list` fallback does not fetch CI or merge-queue state, so rows show `·` whenever the batched GraphQL call fails
- PR rows mark review status: `✓` approved, `±` changes requested (hover for details)
- Dependabot PRs always show in each repo list, grouped under a **Dependabot** header at the bottom
- **Count Dependabot PRs** only changes the numbers in the menu bar, not the list
- Refresh defaults to every two minutes (one batched GraphQL call for all repos, with a per-repo `gh pr list` fallback). **Refresh Every** in the menu can go to 1 / 2 / 5 / 15 / 30 minutes or manual-only; ⌘R always fetches now

### How local clones are matched

prBar checks the GitHub `origin` of folders directly under `~/developer` and `~/Developer`. A folder can have a different name from the GitHub repository. A same-named folder belonging to another owner is skipped. Standard GitHub HTTPS and SSH remotes are supported. To use a custom remote or choose a particular clone, set `localPath` in the config file.

## Workspace dashboard

Open **Workspace…** from the menu bar. The window scans the visible Git checkouts directly inside `~/developer`. Click the folder at the top to choose another directory. prBar remembers the directory separately from your tracked repositories. The open window checks for new or removed checkouts every 15 seconds. Click the folder or chain icon to open a checkout in Finder, Terminal or T3 Code (requires the running desktop app and its installed `t3` CLI), or to copy its path. Click a repository name to open GitHub.

- Search by folder, repository or branch. Filter for changed files, commits ahead or behind, branches without an upstream, and linked worktrees.
- **Local upstream** compares HEAD with the configured tracking ref on disk. ↑ counts commits ahead and ↓ counts commits behind. Refresh rescans without fetching, so these numbers may differ from GitHub. A missing upstream gives no comparison.
- **Quiet** highlights linked worktrees whose HEAD commit is at least 30 days old. Check for local changes before deciding whether a worktree is still needed.
- Turn on **Live GitHub** to check PRs and compare HEAD with the live origin upstream, or the default branch when there’s no origin upstream. Hover over a count to see its base. This uses the GitHub CLI on refresh and every five minutes while the window is open. It sends repository and branch names and may compare previously fetched origin commit IDs via GitHub. It does not run git fetch. Missing branches and incomplete history can make comparisons unavailable. Click a PR number to open it. Matches use the origin tracking branch name if available, otherwise the checkout branch, and require the same head repository. Unavailable results are distinct from confirmed empty results. The option resets when you close the window or change folders.

Choose **Cleanup…** for a read-only review of duplicate clones, old local branches and linked worktrees. Suggestions use local refs, include missing upstream branches and flag last commits at least 30 days old. They never remove files or branches. Verify local changes and remote history before acting.

## CLI

```bash
~/Applications/prBar.app/Contents/MacOS/prbar-cli
~/Applications/prBar.app/Contents/MacOS/prbar-cli --include-dependabot
~/Applications/prBar.app/Contents/MacOS/prbar-cli --json
```

### Map a workspace to GitHub

Run `swift run prbar-cli --workspace ~/developer` from a checkout, or use the installed CLI with the same arguments. Add `--json` for scripts.

This lists each visible checkout directly under the directory, its GitHub `origin`, whether it is primary or linked, and the current branch. Detached checkouts have no branch. Missing or unsupported origins appear as `—`. JSON omits unavailable fields. Unreadable checkouts include an error field in JSON and are reported on stderr in text mode. The CLI returns 1 after printing partial results. The command uses local Git metadata only. It does not fetch, require `gh`, or change your prBar configuration.

## Notes

Menu-bar apps do not inherit your shell `PATH`. prBar looks for `gh` in `/opt/homebrew/bin`, `/usr/local/bin`, `/usr/bin`, then `PATH`.

`refreshInterval` in the config file is seconds. `0` means manual refresh only.

MIT licensed. Copyright BestPriceLC.
