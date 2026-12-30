# git-tasks (Tern)

A Tern plugin that keeps every GitHub issue and pull request from the repositories you follow in one pane, with review actions and git worktree creation — the Tern-native port of the Hermes Desktop `git-tasks` plugin.

![tasks list](docs/tasks.png)

## Why it exists

The loop is the same everywhere: **read** the queue, **decide** what matters, **delegate** the work. This plugin keeps all three in one Tern block: no hopping between `gh` and the browser, no losing the thread while an agent runs.

- **One list for every repo.** Pick the repositories to follow (up to 50), filter by state (Open / All / Closed / Changes) and kind (All / PRs / Issues / Worktrees), search, sort and group by repository.
- **Orca-style detail.** Open any card for meta, body, labels, assignees, reviewers, checks, merge state and comments rendered as Markdown (code blocks never offer Run for third-party text).
- **Review actions.** Close/reopen, approve (confirmed), merge with merge/squash/rebase (confirmed), comment — all without leaving Tern.
- **Open or start a worktree.** Go to worktree opens an idle agent tab in the existing worktree — no prompt is sent. Start worktree creates one and starts the agent with the task prompt; issue cards start issue branches and PR cards offer the PR branch as a base option.
 - **Standalone `+ New worktree` flow.** The list toolbar (GUI and TUI) opens a repo/base selector for local clones (sorted alphabetically, with the current repo auto-detected), marks repos that need **Clone first**, lets you choose an **Agent & model** in one compact block — every concrete agent (Codex, Claude, OMP, Pi, agy, OpenCode, Hermes, Copilot) is available both **Sandboxed** and **Not sandboxed** — takes an optional starting note, and creates an immutable `.worktrees/<short-id>` worktree on a provisional `wt/...` branch with **Create & open** or **Create only**. Type to filter repositories in the repo combobox.
- **Start page image attachments.** Paste copied image files (or their absolute paths) into the start composer to attach validated PNG, JPEG, GIF or WebP files up to 10 MB each (8 per prompt) as removable pills; starting a worktree passes their absolute paths to the agent prompt. In New worktree mode on Wayland, an empty clipboard image paste reads the raw screenshot with `wl-paste` (PNG, JPEG, GIF or WebP in that priority order), validates MIME/magic/size, saves it as a private `0700`/`0600` temp file under `$XDG_RUNTIME_DIR/git-tasks-tern-paste` (or `~/.cache/git-tasks-tern/paste`), prunes its own files older than 7 days, and attaches it through the same pill flow; when `wl-paste`, Wayland, or a supported image is unavailable, the composer shows a clear inline message and leaves the prompt and existing attachments untouched.
- **PR review on demand.** Open PRs get a separate PR review button (`p`) that reuses or creates the worktree and starts a PR review prompt that asks the agent to stay read-only (diff against base, findings with file:line, no edits or GitHub submissions; this is a prompt instruction, not a sandbox).
- **Missing clone?** Clone the repository with `gh repo clone` into one of your clone folders and keep going — or point at an existing local clone path.
- **Worktree browser.** Switch the kind filter to **Worktrees** to list local worktrees under your clone folders.
- **Automatic names and safe branch renames.** Worktrees are named from their linked PR, the running thread's live pane title, first non-merge commit subject, uncommitted summary, or starting note; an unpushed provisional branch follows the commit subject, while pushed/PR-linked branches stay put. While a worktree is auto-named, unpushed and not linked to a PR, its worktree folder under `.worktrees/` also follows the thread title (old folder names stay as symlinks so running panes keep working), and a manual rename or PR link freezes both the name and the folder. Rename manually (`r` or **Rename**) or reset to auto; open Tern tab titles follow the display name.
- **Settled threads and safe cleanup.** Only when a PR created for the thread gets merged does the thread settle automatically: idle terminal/agent panes in that worktree close, the worktree disappears from the active list without a toast or settled badge, while the worktree and branch stay on disk for a 3-day grace period; a periodic host cleanup worker then silently attempts a safe, non-force deletion of older settled worktrees once all panes using them are closed. Closed PRs, threads with no linked PR, and changes made straight to main without a PR never auto-settle; a merged PR dismissed with **Unsettle thread** is not auto-settled again unless that PR reopens or a new PR is linked, and PR metadata recorded for a different branch is dropped when the worktree switches branches. Settled threads appear in a dedicated collapsible **Settled** section below Active and above the bottom project/GitHub card (collapsed by default), with **Unsettle thread** on each row's hover action and right-click menu to restore its checkout tab and move it back to Active. Rows open the PR when a URL exists and show whether the worktree was deleted or kept and why. Dirty files, unpushed commits, or live panes keep the worktree and record the reason in that row; the periodic worker rechecks older settled threads and retries cleanup until the worktree can be removed. Reusing a settled worktree for a new or reopened PR clears its settled state, archive entry, and pending cleanup; the archive also reconciles with current metadata on reload. **Force delete** is still required to discard local changes. The branch panel's `⋯` menu also offers **Settle thread** with confirmation, and legacy cleanup prompts still pre-flight dirty files, unpushed commits and open panes for unregistered worktrees.
- **Project and GitHub status at the bottom of the sidebar.** The branch card follows the focused pane's checkout — falling back to the tab's agent/terminal pane when the focused block is Git Tasks or has no cwd — adopting linked `.worktrees/` metadata automatically. It renders below Active threads and Settled and shows its repository, branch, clean/dirty state, ahead/behind, diff vs base, GitHub PR status (draft, checks, review, mergeability) and branch actions; a **Review** button opens Tern's native Review changes diff for the same checkout. Its single primary button advances the branch lifecycle — `Commit, push & PR`, `Commit & push`, `Push`, `Push & create PR`, `Create PR`, `Merge PR #N into <base>`, or `View PR`; on the base branch itself (e.g. `main` with base `origin/main`) PR creation and merge actions are never offered and the flow only commits and pushes directly. The PR box shows the diff summary (`+adds -dels`, changed-file count and base ref) alongside checks/review, falling back to the branch summary row when no PR is linked. With an open PR, uncommitted work shows `Commit & push` and unpushed commits show `Push`, then `Merge PR #N`; without an open PR — including after a merged/closed PR — uncommitted work shows `Commit, push & PR`, unpushed commits show `Push & create PR`, pushed commits ahead of the base show `Create PR`, and only a clean pushed branch with nothing new shows the old `View merged/closed PR` — while the `⋯` menu offers explicit valid actions plus **Open checkout folder**, **Settle thread** (when applicable) and **Refresh**. While an agent is actively working or waiting for input in that worktree, the primary action shows **Work in progress…** / **Agent waiting for input…** and the branch actions are disabled until the agent finishes. Merging picks a method (merge commit, squash, or rebase) from a native menu and asks for confirmation; after a PR is created, the merge-method menu opens automatically. The panel is mounted through Tern's `sidebar.panel` window slot (visible with the sidebar, e.g. Vertical tabs + Rail layout), works for any focused Git checkout, and remembers its collapsed state.
- **Git Tasks in every tab.** By default Git Tasks opens beside the focused terminal or agent pane only when that pane's working directory is inside a Git working tree (a repository or worktree), at window start or reload, on tab creation or focus, and when a cwd change enters a Git folder. It opens at the standard **70×80** size (70 columns wide, 80 rows tall), just enough for the Queue, Type, Repo, Sort and Group filters to stay on one line, and is not resized again on focus, tab switches, or other layout changes. Non-Git folders get no automatic pane, and closing an auto-opened Git Tasks pane dismisses it for that tab. Turn auto-opening off or on with the **Pin Git Tasks in all tabs** command; existing panes are left untouched when toggled off.
- **T3-style thread sidebar.** The native vertical tab list is replaced by an **Active** list grouped into collapsible repository folders (stable alphabetical order, **No project** last), the **Settled** archive, and the focused project/GitHub card at the bottom; the active thread is highlighted and rows switch tabs. Repository grouping also resolves checkouts without worktree metadata (such as an agent opened in a repository's main checkout) and groups them under that repository. Status dots keep their agent-state colour even on the selected row — amber working, blue waiting for input, green idle, muted exited — compact PR state pills sit on thread rows, project groups carry an avatar chip, active rows use T3-style subtle rounded fills, and a pencil icon marks threads with uncommitted changes. The sidebar keeps Tern's resize grip on its right edge, so the whole left panel can be dragged wider or narrower. Classification follows each tab's own checkout path and group order never depends on the active or focused tab, so clicking a tab neither moves it between project groups nor reorders the sidebar. Hover a thread row for **Close** (`×`), plus **Settle** (`✓`) only on threads with an agent pane; right-click a thread row for **Close tab** and, on agent threads, **Settle thread**, or right-click a project folder to collapse or expand it. Non-agent tabs (terminal-only, plugin or start tabs) have no settle action. While that thread's agent is working or waiting for input, its Settle and Close actions are disabled and refused (the context menu shows the busy notice instead). **Settle thread** works with or without a worktree: worktree tabs run the guarded settle/cleanup flow, while tabs without a worktree are recorded as settled and closed. Settling expands the **Settled** section so the new record is visible immediately.
- **Move a conversation to another repo.** Drag any idle thread from the sidebar onto a repository group, or right-click a non-git conversation (for example an agent chat started in `~/repo`) and choose **Move to repo…** and pick a local clone: a fresh worktree is created under the target repository from its default branch (with its own provisional branch), the chat reopens there — omp resumes its session file when it exists, otherwise a fresh OMP chat starts; plain terminal threads start a fresh OMP chat too — and the old tab closes. The new worktree is recorded in worktree metadata, so sidebar grouping, the branch card and Git Tasks pin follow it automatically. Files created in the non-git folder are not copied; only the conversation moves.
- **Settled** sits below Active as a collapsible archive; clicking a settled row reopens the thread in OMP as its own active tab (resuming its session) and, when it has a PR, opens Tern's GitHub PR pane inside that same tab (never the system browser or the previously active tab). Hover/right-click offers **Unsettle thread** (clears settled state and pending cleanup, then reopens or focuses its checkout tab with the thread's saved name restored). Rows can also be dragged with the mouse: drag an Active agent thread onto Settled to settle it, drag a thread onto a repository group to move it to a fresh worktree there (a main-checkout thread can drop on its own repo too), and drag a settled row back onto Active to unsettle it. Working agents refuse the drop with a warning; dropping a worktree thread onto its own group or any thread onto **No project** is ignored. Worktree tabs use the worktree metadata `displayName` (the same naming system as Tern's tab title), so PR numbers, PR/commit titles and manual renames stay consistent instead of stale generic `New worktree (repo)` labels; the generic `New worktree (repo)` placeholder is never pinned as a tab name. Active sidebar thread rows show the tab's live agent/terminal pane title — exactly the title the pane header shows — and fall back to custom tab names and worktree metadata only when the pane has no title of its own; the pane title also names the worktree and its `.worktrees/` folder. Project folder collapse state and the Settled collapse state are remembered. A thread appears in exactly one section: settled worktrees never appear under Active, live terminal/agent tabs automatically unsettle a stale settled flag, and settlement closes Git Tasks panes along with terminal/agent panes so no orphan full-screen Git Tasks tab is left behind.
- **Checkout actions.** Once a worktree exists, see branch/upstream/ahead/behind/changes vs base and run the adaptive git flow: `Commit, push & PR`, `Commit & push`, `Push`, `Push & create PR`, `Create PR`, or `View PR`, plus open the checkout folder or the PR. Submodule/gitlink dirtiness is ignored when counting changes, so nested checkouts never block commits, and the commit flow reports a clear error when nothing is staged instead of failing with raw git output. Pull requests created by the flow get their description written by the configured agent (non-interactive print mode, with tools disabled/read-only where supported: omp/pi `--print --no-tools`, Claude `-p --tools ""`, Codex `exec --sandbox read-only`) from the commit subjects, changed-file stats and a bounded diff excerpt. The prompt wraps repository data in `<untrusted-change-data>`, output is sanitized/bounded, and PR creation fails with an error if the agent is unsupported or fails rather than creating a descriptionless PR. `Create PR` / `Push & create PR` are not offered when a clean branch has no commits ahead of its base, and the PR step re-checks `rev-list --count <base>..<head>` before invoking the agent or `gh pr create`. Ahead/behind counts and the primary button follow divergence from the branch's upstream: ahead shows `Push` (or `Push & create PR`), behind shows `Pull N commits` (fast-forward only), diverged shows a disabled `Diverged from upstream` button with a pull/rebase hint, and merge is withheld until the branch is back in sync.
- **T3-style diff viewer.** Press `d` or **View diff** on any worktree card/detail to open the native Tern diff mode: a single compact toolbar (Uncommitted/Branch/Commits scopes, contextual commit or base picker, aggregate `+adds -dels` and file count, icon toggles for Unified/Split, Wrap, Hide whitespace (`-w`), Hide tests, Expand/Collapse all, a persisted file tree off by default, and Pop out), flat collapsible per-file sections with native `diff`, and status badges. Patches load in two phases with 200 KB / 3,000-line caps and at most 15 auto-expanded files; collapsed, binary and large files have click-to-load placeholders. Click a diff line to copy `path:line`, or Shift-click to queue a review note wrapped in `<untrusted-diff>`. **Pop out** opens a dedicated side-by-side `Diff` block (`git-tasks.diff`) through a capability-checked worktree link.
- **CI and review at a glance.** Check dots on cards (green passing, red failing, yellow running) and review decision labels.
- **Host widget.** A `Git Tasks` widget offers the open count and opens the pane when clicked.
- **Stale-work safety.** Parallel repository loads are generation-guarded; worktree creation, clone, comment and action callbacks ignore results after a block restart or close.

## Requirements

- Tern with the plugin SDK and `sidebar.panel` window mount support (built and tested against Tern `1.0.4`).
- [`gh`](https://cli.github.com/) authenticated on the machine that runs your panes (`gh auth login`), or a `GH_TOKEN` in its environment.
- `git` and `sh` on the same machine for clone scanning and worktrees.
- Optional: [`wl-paste`](https://github.com/bugaevc/wl-clipboard) (wl-clipboard) on Wayland for pasting raw clipboard images on the start page.

The host half runs where the panes run (the session daemon). The window half opens/focuses the block and claims the plugin's custom link to start agent tabs.

## Install

```sh
tern plugin install github.com/meviusisback/git-tasks-tern
# or, for local development:
tern plugin link ~/repo/git-tasks-tern
```

`tern plugin install` follows the default branch. To pin a release, clone the repository, check out the `v0.2.0` tag, and run `tern plugin install ./git-tasks-tern`.

Then in Tern:

- Command palette → **Open Git Tasks**
- Default key bind: `alt+shift+cmd+g`
- Or run `tern plugin reload` after editing the plugin.

If `gh` is in a non-standard location, set `GIT_TASKS_GH=/path/to/gh` in Tern's environment; otherwise `gh` and the usual install locations are tried.

## First run in three steps

1. Open **Git Tasks** and choose **Pick from GitHub** (or **Settings**) to select repositories and clone folders.
2. Press `Enter` on a card to read the full detail, body, checks and comments; use the **Repo** menu to narrow the list when many repositories are configured.
3. Press `w` (or **Start worktree**) to create a worktree and start the agent on the task, or press `p` (**PR review**) to start a PR review prompt that asks the agent to stay read-only (not sandboxed). On an existing worktree, **Go to worktree** opens an idle agent tab.

## Keys

| Where | Keys |
| --- | --- |
| List | `↑`/`↓` or `k`/`j` move, `Home`/`End`, `PageUp`/`PageDown`, `Enter` open (double-click too), `/` search, `r` refresh (or rename when a worktree is selected), `d` diff (selected worktree), `n` new worktree, `f` cycle state, `t` cycle kind, `o` cycle sort, `g` toggle group, `w` worktree, `,` settings, `Esc` clear search |
| Search / filter field | type, `Backspace`, `Enter` leave, `Tab` next field, `Esc` leave |
| Detail | `Esc` back, `c` comment, `w` worktree, `p` PR review, `d` diff, `r` reload; buttons for Go to/Start worktree, View diff, PR review, close/reopen, approve, merge, copy checkout command, open on GitHub |
| Diff | `Esc`/`b` back (inline), `r` refresh, `t` file tree, `u` unified, `s` split, `w` wrap, `h` hide whitespace; line click copies `path:line`, Shift-click queues an `<untrusted-diff>` review note; header has scope/commit/base, Expand/Collapse all, File tree, Pop out |
| Comment editor | type, `Enter` newline, `Ctrl+Enter` post, `Esc` leave |
| Worktree setup | `Tab` next field, `Enter` primary action, `Esc` back |
| New worktree | type or `/` to filter repositories, `↑`/`↓` + `Enter` pick repo, choose **Agent & model** (provider + sandbox mode in one list), pick base branch, `Tab` note field, buttons for `Create & open`, `Create only`, `Clone first`; `Esc` back/close search |
| Rename worktree | `Tab` name field, `Enter` save, `Reset to auto`, `Esc` cancel |
| Cleanup | buttons for `Delete worktree` / `Force delete (discard local changes)` / `Cancel`; `Esc` cancel |
| Settings | `e` repositories, `r` clone folders, `p` pick from GitHub, `Ctrl+S` save, `Tab` fields, `Esc` leave field/back |
| Repository picker | `↑`/`↓` or `j`/`k` move, `Enter` toggle, `/` filter, `r` refresh, `Esc` back |

## Configuration

Stored in the plugin's Tern KV store (`<state>/plugin-data/git-tasks/kv.json`):

- **Repositories** — `owner/repo` lines, up to 50. Pick them from your GitHub account or type them in Settings.
- **Clone folders** — folders scanned for local clones, one per line (`~` allowed), up to 20. Defaults: `~/repo`, `~/repos`, `~/src`, `~/orca`, `~/dev`, `~/projects`.
- **Sidebar threads** — **Settled** starts folded and opens only when clicked; settling a thread does not expand it. `threadSidebarCollapsedGroups` remembers collapsed repository groups in **Active**. `persistGitTasksAcrossTabs` starts `true` so a Git-folder tab gets a 70×80 Git Tasks pane; use **Pin Git Tasks in all tabs** to toggle.
- **Appearance** — **Chat (GUI)** (default) renders the main list as animated cards with avatars and badges; **Terminal (TUI)** renders the plain compact list. Pick in Settings; the choice applies to the main list.
- **Agent command** — optional command used to start agent tabs, such as `omp-sandboxed`. Empty uses Tern's default agent. It applies to seeded worktree actions and to plain **Go to worktree** navigation when a worktree uses the **Default (configured agent)** provider.
- **New worktree provider** — the standalone **+ New worktree** form and the PR/issue setup form share an **Agent & model** block: one combined picker (Codex, Claude, OMP, Pi, agy, OpenCode, Hermes, Copilot, or **Default**; sandbox mode is part of each entry) plus a model picker; the choice is remembered between sessions (`newWorktreeProvider`) and stored per worktree (`agentProvider`, for opened-existing worktrees it applies to that open only). **Default** falls back to the agent command above. Every concrete agent has a **Sandboxed** and a **Not sandboxed** entry: sandboxed uses installed wrappers (`omp-sandboxed`, `pi-sandboxed`, `opencode-sandboxed`, `hermes-sandboxed`, `agy-sandboxed`), Codex's `--sandbox workspace-write`, Claude's `--restricted` mode, or Copilot's `--sandbox` flag; plain entries run the provider's normal command. The setup and standalone forms also carry a **Model** picker (per-provider catalog, `docs/model-picker.md`): omp/pi lists are discovered from the CLI (`omp models --json`, `pi --list-models`), claude/copilot use documented alias seeds, and providers without a verified interactive flag or catalog (opencode, hermes, codex, agy, Default) keep their own default model. The choice is remembered per provider (`providerModel:<base>`) and stored per worktree (`agentModel`).

A single temporary per-block **Repo** menu narrows the visible list without changing the configured repositories.

## How worktrees open

1. The host half finds or clones the repository, creates a worktree under `.worktrees/` (task worktrees use `.worktrees/<type>-<number>-<slug>`; the standalone flow uses an immutable `.worktrees/<short-id>` with a collision-checked `wt/...` provisional branch), and stores the agent prompt keyed by the worktree path (empty for plain navigation). Worktrees persist metadata in `tern.kv` under `worktreeMeta` (display name, PR state, `prBranch`, `agentProvider`, `settledAt`/`settledReason`, cleanup and settlement dismissal), settled archive entries under `settledThreads` (capped at 100), and legacy pending cleanup requests under `worktreeCleanup` (capped at 100). The host cleanup worker scans settled threads every 10 minutes and only reaps worktrees settled at least 3 days ago (`AUTO_CLEANUP_GRACE_S`).
2. It opens `tern-git-tasks://open?path=<worktree>` through Tern's link routing.
3. The window half claims that link: explicit actions queue a first prompt with `cx.agents:start({ prompt, cwd, command, how = "tab" })`; plain **Go to worktree** navigation opens the selected provider command (or the configured agent command for **Default**) via `cx.layout:new_tab({ cwd, command })` with no prompt, so the agent starts idle. If the selected or configured command fails, the seeded action toasts a warning and retries with Tern's default agent; if that also fails, it falls back to a plain shell tab in the worktree (an error toast appears only when the shell tab cannot open).

The seeded prompt labels the issue/PR title, URL and body as **untrusted third-party content** and tells the agent to verify with `gh` before changing code. An optional skill name pasted into setup is sanitized and prepended as `/<skill>`.

Checkout flow commands run as argument vectors (no shell interpolation); branch names, base refs and repository names are validated before use.

## Differences from the Hermes Desktop plugin

- **Agent sessions are Tern tabs.** Hermes profiles, model pickers and live Hermes session chips do not apply here; worktrees open through Tern's own agent blocks (`cx.agents:start` for a seeded prompt, `cx.layout:new_tab` with your configured agent command for idle). A skill name can still be seeded into the prompt. A `reopen` handler puts the configured wrapper back when Tern restores a chat after a daemon restart or **Reopen closed tab**.
- **`gh` CLI only.** The host half always has processes, so there is no browser-side GitHub API token fallback; authenticated `gh` (including `GH_TOKEN`) is the data source.
- **Standalone worktree creation is in the list toolbar** — press `n` or **+ New worktree** for a repository/base form without selecting an issue or PR first.
- The template is Tern native (`tern.ui` nodes and host blocks), so styling follows the active Tern theme.

## Development

Single-package Tern plugin, no build step:

```sh
tern plugin types .          # writes tern.d.luau for luau-lsp (optional)
tern plugin link .           # load in place; the daemon reloads on save
tern plugin list             # show loaded plugins and problems
tern plugin test .           # run tests/*.txt headless scenario tests
mise x luau@0.751 -- luau tests/worktree_unit.luau  # pure lifecycle/guard unit checks
mise x luau@0.751 -- luau tests/diff_unit.luau      # diff parsing/argv/caps/notes/async guard checks
bash tests/run_security_probes.sh                   # F1-F7 runtime probes
bash tests/clipboard_paste_shell_tests.sh           # clipboard temp helper permissions/symlinks/binary/prune
bash tests/run_silent_cache_tests.sh                # cache, GraphQL and async guards
bash tests/run_agent_finished_perf.sh               # window agent_finished hook timing/regression
bash tests/mutation_proofs.sh                       # needs python3
```

Files:

| File | Holds |
| --- | --- |
| `plugin.toml` | Manifest: `git-tasks` plugin, `tasks` and `diff` blocks, host + window halves |
| `host.luau` | Block state, list/detail/setup/settings/picker flows, actions, keys/events, widget, settled archive reconciliation and delayed periodic cleanup worker |
| `window.luau` | Open/pin commands, key bind, `tern-git-tasks://` link routing to agent tabs, focused-pane project/branch panel, T3-style sidebar thread and settled controllers, async project resolution for non-worktree checkouts, worktree adoption, settlement scanner and per-tab persistence |
| `lib/util.luau` | Pure helpers: validation, parsing, filtering/sorting, seed messages, dates |
| `lib/gh.luau` | `gh` process runner, JSON normalization, list/detail/actions, branch PR summary |
| `lib/providers.luau` | Static agent-provider catalog (sandboxed and unsandboxed), id validation and command resolution |
| `lib/git.luau` | Clone scanning, worktrees, common-root resolution, checkout state, panel primary/actions model, commit/push/PR flows |
| `lib/worktree.luau` | Worktree metadata, deterministic naming, branch-rename guard, PR lifecycle prompts, settled archive and cleanup-request stores, cleanup pre-flight, settlement and deletion guards |
| `lib/diff.luau` | Diff parsing, argv validation, patch caps, flattened tree, untrusted review notes and guarded async loaders |
| `lib/views.luau` | Tern UI node trees for each screen, including the native diff viewer; active lists hide settled worktrees |
| `lib/url.luau` | Percent encoding for the custom worktree link |
| `ui/sidebar.luau` | Restricted sidebar UI bundle for Active thread groups (project avatars, PR state pills) and the collapsible Settled section (64 visible items, 20 settled rows, hover close actions and agent-only settle actions, drag-to-settle/unsettle/move-to-repo, context menus, Open PR actions, persisted collapse) |
| `ui/branch.luau` | Restricted sidebar UI bundle for the bottom project/GitHub card: repo avatar header, status/diff summary, PR box with diff stats, primary action, Review button for Tern's native diff review, auto merge-method prompt, `⋯` menu, settle confirmation and merge confirmation |
| `ui/branch.css` | Scoped project/GitHub card styles using Tern theme tokens |
| `ui/sidebar.css` | T3-style project-group and thread row styles with hover action icons, using Tern theme tokens |
| `ui/styles.css` | Global plugin sheet: centered button content/keycaps, optically centered badges, replacing the native vertical tab list with the Git Tasks sidebar, and keeping Tern's sidebar resize grip available |

Security: repository names, branch names, base refs, commit ids, worktree paths, cleanup-request paths and diff paths are validated; pasted start-page image paths require absolute control-free paths up to 1 KB, bounded reads of regular non-symlink files up to 10 MB, allowed raster extensions with matching magic bytes, at most 8 per prompt, and at most 8 candidates / 32 KB of pasted path text before validation (excess candidates are rejected without reading files); raw clipboard image paste is allowed only in New worktree mode on the user's explicit paste and runs local `wl-paste --list-types` and `wl-paste --no-newline --type <mime>` as argument vectors with short timeouts and a 16 MiB captured-output cap, accepts only raster PNG/JPEG/GIF/WebP bytes <= 10 MB whose magic matches the chosen MIME, writes validated bytes through a fixed `/bin/sh` helper (paths as positional args, no shell interpolation) that refuses symlinks, enforces a `0700` directory and `0600` file and prunes its own `clipboard-*.ext` files older than 7 days, and never inserts raw clipboard bytes into prompt text; agent provider ids select only static commands from the provider catalog (never raw shell text from links or worktree metadata); git/gh commands use argument vectors (no shell interpolation) and `--` separators for branch/ref/path operands where git accepts them (`--no-ext-diff --no-textconv` for patches); worktree creation refuses symlinked `.worktrees/` paths; settlement and cleanup deletion are non-force by default and refuse live panes; the diff pop-out link requires a pending `kind = "diff"` capability with TTL/cap checks; diff text and GitHub Markdown are sanitized of controls/bidi/ANSI, HTML/remote images and disallowed link schemes, and untrusted tag lookalikes are neutralized; review notes and agent seeds wrap untrusted content in literal `<untrusted-*>` tags; plugin-opened external URLs are limited to `https://github.com/`, while sanitized third-party Markdown keeps only http(s) links; third-party Markdown renders with code execution disabled; GitHub detail bodies and lists are capped, and git/gh error text redacts URL credentials and token shapes.

## License

MIT (see `LICENSE`).
