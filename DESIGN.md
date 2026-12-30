# Git Tasks — DESIGN.md

Base: **Apple HIG** (clarity, hierarchy, accessibility) adapted to Tern's native
controls. Tokens below are the single source of truth for `lib/views.luau`
(node props) and `ui/*.css` (plugin surface). Tern's own host controls
(`sf-button`, etc.) keep their theme; we only set props/CSS that cross our seam.

## Spacing scale — 4 px

Use only these values for `gap`, `padding*`, `margin*`:

`0 · 4 · 8 · 12 · 16 · 20 · 24 · 32 · 40 · 48`

- Row/field gaps: `xs` = 4, `sm` = 8, `md` = 12.
- Container padding: 8 (dense rows) / 12 (cards).
- Section separation: 16–24.
- **Exempt:** 1 px strokes/borders and ≤ 2 px optical-centering nudges
  (badge/keycap insets in `ui/styles.css`). Not layout spacing.

## Type scale

`11 · 12 · 13 · 14 · 16 · 20 · 24` px only.

| Role | Size | Notes |
|---|---|---|
| Micro (chips, keycaps, meta) | 11 | uppercase chips need tracking ≥ 0.02em |
| Secondary / labels | 12 | muted section labels stay `strong` |
| Body (compact UI) | 13 | default row text |
| Body strong / titles | 14 | card titles |
| Section heading | 16 | tight leading 1.2 |
| Display | 20 | panel headings |

Tracking is size-specific: body 0, headings −0.01em, chips +0.02em. Leading
1.35 body, 1.2 headings; chips/keycaps line-height 1.

## Radius

`4` (keycaps, inputs) · `8` (cards, rows, selects) · `12` (popovers) · `999` (pills).

## Color & contrast

Theme variables only (`--fg`, `--muted`, `--border`, `--surface`, `--accent`,
`--success`, `--warning`, `--error`, `--fill-3`, `--l2`). Never hard-code a
palette color except translucent white on accent fills per spec. Contract:
body text AA ≥ 4.5:1, large/bold text ≥ 3:1 — rely on theme vars and verify
in dark and light themes when changing a surface.

## Form rules (readability over density)

- Inputs, selects and editors are wrapped in Tern's `field` primitive.
  Forms and detail cards share one look: `variant = "grid"` with
  `labelWidth = "12ch"` (aligned label column left, value/control right,
  28px rows) — the PR-details look. `input` has no `label` prop; `field` is
  the only labelled-input pattern. Sole search/filter fields may rely on
  their placeholder. Multi-line settings editors may use `stacked`.
- Forms are split into the same section cards as the PR detail view
  (`section_card` / `agent_card` in `views.luau`): `ui.card` with a
  `{ icon, title }` head and the field grid inside. The three forms share
  **Worktree** (or **Repository**) + **Agent**; the Agent card holds
  `Provider` and, only when the provider has a model catalog, `Model`.
- A field can hold several controls (e.g. Repository select + **New repo**
  button); they sit in the control column on one row. Node ids of field
  children are `main.f_<name>.<input>` and must match `FIELD_IDS` in
  `host.luau`.
- Read-only detail facts (Details) and the Description body use the same
  `field` look with `variant = "grid"` (`labelWidth = "12ch"`): aligned
  label column left, value/prose right, 28px rows, muted "None"/"No one
  assigned" for empty facts.
- **Back is always the first button** in an action row (`← Back`, then
  primary, then secondary). Esc is equivalent.
- Disabled state carries the reason; no hint paragraphs. Show a hint only
  when the user must act differently (e.g. missing local clone).
- Every interactive control has a visible label or `aria` name.

## States

hover (host), focus-visible (host ring), disabled (dim, non-interactive),
loading (`busy`/progress), empty (one sentence + next action), error (inline
`error` span under the field, not only a toast).

## Files

- `ui/*.css` — plugin surface styles; all spacing/type values follow the
  scales above.
- Tern node props (`size = "sm"`, `gap = "xs"|"sm"`, variants) already map to
  Tern's token system; prefer props over raw px in views.
