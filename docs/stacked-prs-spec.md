# PRBar: Stacked PR support (feature spec)

**Created:** 2026-08-28
**Status:** Implemented (GIT-10051). Not yet checked against a live stacked PR.

## Why

GitHub shipped stacked pull requests in public preview on 2026-07-30. PRBar
currently renders each repo's open PRs as a flat list; stacked PRs from the
same series appear as unrelated rows.

## What GitHub exposes

- GraphQL (read-only), introspected on github.com 2026-11-02:
  `PullRequest.stackEntry: PullRequestStackEntry` (nullable) with
  `position: Int!` and `stack: PullRequestStack` (`id`, `number`, `size`,
  `baseRefName`). Position lives only on the entry, so PRBar selects
  `stackEntry { position stack { id number size } }`.
- REST: a dedicated Stacks API (list/read/create/extend/dissolve) plus a
  `stack` property on pull_request webhook payloads.
- Reference: https://docs.github.com/en/pull-requests/reference/stacked-pull-requests-apis-and-webhooks
- Announcement: https://github.blog/changelog/2026-07-30-stacked-pull-requests-are-now-in-public-preview/

## Proposed behavior

1. Extend the batched GraphQL query in `GitHubClient.repoFragment` to request
   the stack fields above on each PR node. If the schema rejects them (GHES,
   a preview rename), `fetchDashboard` retries the same batched query once
   without them; any other error goes straight to the per-repo REST fallback.
2. Model: add optional stack info to `PullRequest` (stack id/number, position,
   size) as `StackInfo`. Position is taken as 1-based with 1 = bottom;
   anything outside `1...size` is treated as not stacked.
3. Menu rendering (`StatusItemController.repoSubmenu`): group PRs belonging to
   the same stack — the stack's bottom PR at the top level with the rest
   indented beneath it, each row marked with its position, e.g. `2/4`.
   Non-stacked PRs keep the current flat rows. Ordering is the pure
   `StackGrouping.rows(for:)`: a stack takes the slot of its first member in
   the list, and when the bottom PR is not open the lowest open member leads.
4. Counting: stacked PRs still count individually in the menu-bar totals.

## Known limits and open questions

- The per-repo REST fallback carries no stack data, so those rows stay flat.
- Tests decode a synthetic fixture built from the introspected schema. A
  response captured from a real stacked PR is still owed, and with it a check
  that position is 1-based from the bottom.
- Public-preview schema may change before GA; stack fields decode leniently
  and the retry above keeps the dashboard working without them.
- Indented flat rows were chosen over a per-stack submenu.
