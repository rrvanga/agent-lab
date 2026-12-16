# 2026-12-01 — gemini-4-argon back to list price + GO_RATES parity guard

Follow-up to issue #45. Promo expiry, honestly billed.

## What changed

- **`gemini-4-argon` rates: 2.00 / 10.00 / 0.10 → 4.00 / 20.00 / 0.20** (cache-read = 5% of input, no cache-write charge) in both
  `scripts/morning_context.py` and `scripts/token_usage_report.py`.
- **Repo meter copies reconciled with the deployed ones first.** Twelve `GO_RATES` rows existed only in
  `~/.hermes/scripts/` (`gemini-4-argon`, `longcat-2.5`, `qwen4-max`, `hy4`, plus nine free SKUs) and
  `skillspector_watch.sh` carried an unmerged `.archive/` + `.curator_backups/` noise filter. Without the
  reconcile step the argon fix had no row to land on — the repo copy simply didn't have the model.
- **New `scripts/check-go-rates-parity.py`**: parses both `GO_RATES` blocks out of the source (values only,
  comments/whitespace ignored) and fails loudly. Exit 0 prints `PARITY OK` with the row count it compared
  in both meters (the count is whatever the script prints, currently 89, not a number to hardcode here),
  exit 1 on any key/value divergence, exit 2 if a block won't parse.
- Duplicate-table padding in `token_usage_report.py` aligned to `morning_context.py`, so
  `diff` of the two `GO_RATES` blocks is now empty (issue #45 criterion 1).

## Why

Live Go docs footnote: *"Gemini 4 Argon: The 50% discount applies through November 30, 2026."*
From 2026-12-01 the meters priced every argon token at half its real cost — a silent 2x under-count.
Nothing in the 30-day window had touched argon (`session_model_usage`: 0 argon rows, only
`deepseek-v4.1-flash` 968 calls), so no reported figure was wrong historically; the risk was forward-looking.

## Lessons

1. **Promo prices are time bombs inside constants.** Any row written as "X% off through <date>" needs the
   end date in the comment *and* a tracked issue opened the day it is entered — not discovered later by a
   research pass. This one survived because the 2026-11-28 docs sweep caught the footnote.
2. **Run `check-ops-drift.sh --reconcile --toward=repo` before editing either meter.** The 07:30 meter writes
   to the deployed copies, so the live table drifts ahead of git; editing the repo first produces a change to
   a table that is missing the row you meant to edit (exactly what happened here).
3. **Two copies of one table is a bug generator.** Diff-based review misses reordering; the new parity script
   compares parsed dicts, which is the check that actually catches divergence.
4. **Deploy is part of the fix.** Merging the repo fix without syncing `~/.hermes/scripts/` leaves the live
   meter wrong until someone notices — always finish with `--toward=deployed` and confirm `check-ops-drift.sh`
   is clean.

## Next watch items

- `gemini-4-argon` list price itself: re-verify against the live docs table on the next monthly research pass
  (the promo footnote is gone but list pricing has moved twice this quarter).
- `iceman-contributor-free` is priced `0.0` yet sits on the zen/go **paid** catalog — possible hidden spend
  (issue #43). Next rate-audit candidate.
- `longcat-2.5`, `qwen4-max`, `hy4` entered git this run at deployed values that were never date-stamped as
  verified; verify + stamp them next pass.
- **Rate audits should start at `GET https://opencode.ai/inference/go/v1/models`, not the docs page.** The
  docs `/go/` page no longer carries a per-model price table (it renders client-side from the catalog), and
  the endpoint returns `cost: {input, output, cache: {read, write}}` per model — machine-readable, dated by
  the fetch, and it covers SKUs the table never listed.

## 2026-12-04 close-out — why the 12-01 branch never shipped

- The 12-01 run built the fix but could not deploy it: the live copies in `~/.hermes/scripts/` kept advancing
  (`beam-free` retired, `beam-contributor` added on 12-01), so a plain `--toward=deployed` would have silently
  reverted that catalog coverage. Resolution: reconcile repo ← deployed **first**, then re-apply the argon
  change on top. Order matters; the reverse order loses whichever side moved last.
- List price re-verified from the catalog API (not the footnote): `gemini-4-argon` → input 4, output 20,
  cache-read 0.20, no cache-write. Matches what the 11-28 docs footnote implied.
- Parity guard upgraded: it now also asserts the two `GO_RATES` blocks are **byte-identical**, not merely
  value-equal. Divergence prints a capped unified diff and exits 1; issue #45 criterion 1 is now enforced by
  the script instead of by a one-off manual `diff`.
- Final state: 78 rate rows, `PARITY OK` + `GO_RATES blocks byte-identical`, `py_compile` clean, deployed
  copies synced, `check-ops-drift.sh` clean.
- Lesson: a pricing constant that is correct in git but unshipped is not fixed — the meter runs the deployed
  copy. Treat "deploy + drift-clean" as the definition of done, and reconcile toward the side that is ahead
  before editing either copy.

## 2026-12-11 close-out — MOA review findings

- The deployed copies — the ones cron actually runs — still carried the 2x argon under-count at review
  time; the fix is only real once `check-ops-drift.sh --reconcile --toward=deployed --apply` has run
  and the parity guard (now deployed-aware) reports repo == deployed.
- The guard had been structurally blind to repo↔deployed drift (it resolved paths relative to its own
  tree); it now parses the deployed pair when present and `--require-deployed` makes absence fatal.
- `skillspector_watch.sh` noise filter switched from substring to path-component matching, and the
  script now propagates the scan's exit code instead of masking a crash behind `rm -f` + exit 0.
- `kimi-k3` cache-write corrected 0.0 → 3.00 (catalog-verified 2026-12-11).
- GO_MODEL_MONTHLY caps added for argon/glm-5.4/minimax-m4/hy4-flash/step-5/longcat-2.5 so the
  nearest-ceiling readout tracks them (GUESS values flagged).
- One accepted nit, documented as a decision: regex block parsing was kept (fail-loud on a column-0
  `}` violation, multi-definition now fatal) instead of converting to ast.literal_eval.

## 2026-12-15 close-out — flash-fast sync while the gate ran

- A live write to `~/.hermes/scripts/` at 17:58 added `deepseek-v4.1-flash-fast` (GO_RATES, DS_PEAK_TIERS,
  GO_MODEL_MONTHLY, PER_MODEL_REQ_CAPS) to the deployed meters after the review gate had started, so
  `check-ops-drift.sh` went WARN (rc=3) and the parity guard failed. Re-verified against
  `GET https://opencode.ai/inference/go/v1/models` (base 0.30/1.20/0.006, 2x peak multiplier in the same
  UTC windows, go $20 / go-plus $80) — blend 0.3624/1.4496/0.007248 is arithmetically correct — then
  reconciled repo ← deployed via `check-ops-drift.sh --reconcile --toward=repo --apply`.
- Final state: 90 rate rows, repo == deployed (`DEPLOYED PARITY OK`), `check-ops-drift.sh` clean (rc=0).
  `deepseek-v4.1-flash-fast` req cap 8,670 is a GUESS scaled by monthly tier.
- Lesson: a live write can land between gate launch and merge. Re-run both the parity guard and
  `check-ops-drift.sh` after the gate returns and before merging, not only at the start of the run.
- Merged as PR #46 (squash, `main` = `8399968`) after the MOA gate returned **APPROVE** on head
  `23220e8` (5 files, +448/-40). Two non-blocking MINORs on `skillspector_watch.sh` (scan exit code
  still discarded; unexpected JSON shape maps to zero findings) were split out to issue #47. Post-merge
  deploy check: `--toward=deployed` reported no content drift, parity 90 rows OK, drift rc=0.
