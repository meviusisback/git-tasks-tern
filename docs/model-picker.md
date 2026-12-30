# Model picker — per-provider catalog design

Status: Phase 1 implemented (omp/pi discovery, claude/copilot alias seeds).
Providers without a verified interactive flag or catalog show a disabled
picker ("provider default") — never a guessed model id.

## Verified facts (probed on this machine, 2026-12-30)

| Provider | Interactive model flag | List/discovery command | Picker |
|---|---|---|---|
| omp | `--model=<v>` (fuzzy or `provider/id` exact) | `omp models --json` → `models[].selector`, `kind=="chat"` | discovery |
| pi | `--model <provider/id[:thinking]>` | `pi --list-models` → table `provider model ...` | discovery |
| claude | `--model <alias\|name>`; help documents aliases `fable`, `opus`, `sonnet` | none | alias seed (+`haiku`) |
| copilot | `--model <model\|auto>` (`auto` = Copilot picks) | none (`copilot models` invalid) | `auto` seed |
| codex | `-m/--model <MODEL>` | none | disabled: no verified catalog |
| agy | `--model <v>` (Go flags) | none found | disabled: no verified catalog |
| hermes | `-m/--model` — help: "Applies to -z/--oneshot and --tui" only | `hermes model` is interactive | disabled: flag not for plain interactive launch |
| opencode | **none for interactive TUI** (`--model` only on `run`) | `opencode models` → `provider/model` lines | disabled: appending `--model` to bare `opencode` errors |
| default | unknown CLI (configured agent command) | — | disabled (combined agent select) |

A wrong model id is worse than no picker: launch fails and the window half
retries with Tern's default agent, silently losing provider+model. Hence
catalog-only selection (no free text), and only verified ids/flags.

## Seam

`lib/providers.luau` is the deep module: callers learn five facts —
`model_flag(base)`, `model_options(base, discovered)`, `normalize_model(id, raw)`,
`command_for(id, model?)`, `discover(base, cb)` — and nothing about argv,
parsers, or flag spellings (`--model=` vs `-m`). Parsers are pure
(`model_ids_from_omp_json`, `model_ids_from_pi_table`) so tests cross the
same seam; `discover` is the thin process adapter behind it.

## Flow

1. Views (setup + standalone new-worktree): Model select under the combined agent select (provider+sandbox in one list).
   Disabled when busy, provider is Default, flag is nil, or catalog empty.
   First option always `""` = "Provider default (…)".
2. Host: on form open / provider change, `discover(base)` fires once per
   base per block (cached in state, generation-guarded); failure/timeout
   leaves seed-only options. Choice remembered per base in KV
   `providerModel:<base>` (nil = provider default).
3. Host stores `agentModel` on worktree meta (validated charset, only with
   a concrete provider) and in the pending-open payload
   (`providers.normalize_model` re-validates in both halves).
4. Window: `resolve_command(provider, configured, model)` appends the flag
   token; Default provider ignores model entirely.

## Validation

Model token: 1–128 chars, `[A-Za-z0-9._\-/:@+]`, no leading `-`, no spaces
or shell metacharacters (`#`, `;`, quotes… excluded). Catalog membership is
a UI property; charset is the security property enforced at both seams
(host queue + window launch + meta normalize).

## Failure modes

- CLI missing/slow/authless at discovery → seed/default options only, form
  unaffected (15s timeout, spawn/timeout swallowed by design).
- Discovered id stale at launch → existing fallback (retry default agent).
- Provider switched mid-discovery → generation guard drops stale result.

## Phase 2 (not built)

- codex/agy catalogs once a list command or stable alias set is verified.
- hermes: launch via `--tui` variant if that mode proves equivalent.
- opencode: only if interactive TUI gains `--model`.
- Discovery cache across blocks (KV with TTL) if per-block spawns annoy.
