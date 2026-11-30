#!/usr/bin/env bash
# Test harness for scripts/check-ops-drift.sh. Builds a fake repo scripts dir,
# fake HERMES home (scripts + cron/jobs.json), and asserts drift behaviour.
# Run from anywhere: bash scripts/test-check-ops-drift.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHECKER="$SCRIPT_DIR/check-ops-drift.sh"

PASSED=0
FAILURES=0

pass() { PASSED=$((PASSED + 1)); echo "PASS: $1"; }
fail() { FAILURES=$((FAILURES + 1)); echo "FAIL: $1"; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

REPO="$TMP/repo/scripts"
FAKEHOME="$TMP/fakehome"
HERMES_SCRIPTS="$FAKEHOME/scripts"
CRON_DIR="$FAKEHOME/cron"
mkdir -p "$REPO" "$HERMES_SCRIPTS" "$CRON_DIR"

FIX_OK="fixture_ok.sh"
printf '%s\n' '#!/usr/bin/env bash' 'echo ok' > "$REPO/$FIX_OK"
printf '%s\n' '#!/usr/bin/env bash' 'echo ok' > "$HERMES_SCRIPTS/$FIX_OK"

write_jobs() {
  printf '%s' "$1" > "$CRON_DIR/jobs.json"
}

run_checker() {
  set +e
  HERMES_SCRIPTS_DIR="$HERMES_SCRIPTS" \
  HERMES_CRON_JOBS="$CRON_DIR/jobs.json" \
  REPO_SCRIPTS_DIR="$REPO" \
    "$CHECKER" "$@" 2>&1
  local rc=$?
  set -e
  return "$rc"
}

capture() {
  set +e
  OUT="$(run_checker "$@")"
  RC=$?
  set -e
}

# Like capture, but keeps stdout and stderr in separate files so tests can
# assert the stdout/stderr contract. SPLIT_OUT/SPLIT_ERR hold the file paths.
capture_split() {
  SPLIT_OUT="$TMP/split-stdout.log"
  SPLIT_ERR="$TMP/split-stderr.log"
  set +e
  HERMES_SCRIPTS_DIR="$HERMES_SCRIPTS" \
  HERMES_CRON_JOBS="$CRON_DIR/jobs.json" \
  REPO_SCRIPTS_DIR="$REPO" \
    "$CHECKER" "$@" >"$SPLIT_OUT" 2>"$SPLIT_ERR"
  RC=$?
  set -e
}

# --- scenario A: everything matches ----------------------------------------
write_jobs '[{"script": "fixture_ok.sh"}]'
capture
if [ "$RC" -eq 0 ] && printf '%s' "$OUT" | grep -q "OK: $FIX_OK"; then
  pass "matching script -> OK: + exit 0"
else
  fail "matching script -> OK: + exit 0 (rc=$RC, out=$OUT)"
fi

# --- scenario B: script missing from repo side ------------------------------
write_jobs '[{"script": "fixture_ok.sh"}, {"script": "missing_repo.sh"}]'
printf '%s\n' '#!/usr/bin/env bash' 'echo present-here-only' > "$HERMES_SCRIPTS/missing_repo.sh"
capture
if [ "$RC" -eq 1 ] && printf '%s' "$OUT" | grep -q "ERROR: missing_repo.sh missing from repo scripts dir"; then
  pass "script missing from repo -> ERROR: + exit 1"
else
  fail "script missing from repo -> ERROR: + exit 1 (rc=$RC, out=$OUT)"
fi

# --- scenario C: script missing from HERMES side ----------------------------
write_jobs '[{"script": "fixture_ok.sh"}, {"script": "missing_local.sh"}]'
printf '%s\n' '#!/usr/bin/env bash' 'echo repo-only-here' > "$REPO/missing_local.sh"
capture
if [ "$RC" -eq 1 ] && printf '%s' "$OUT" | grep -q "ERROR: missing_local.sh missing from HERMES scripts dir"; then
  pass "script missing from HERMES -> ERROR: + exit 1"
else
  fail "script missing from HERMES -> ERROR: + exit 1 (rc=$RC, out=$OUT)"
fi

# --- scenario D: content differs -> WARN:, exit 3 ---------------------------
write_jobs '[{"script": "fixture_diff.sh"}]'
printf '%s\n' '#!/usr/bin/env bash' 'echo v1' > "$REPO/fixture_diff.sh"
printf '%s\n' '#!/usr/bin/env bash' 'echo v2' > "$HERMES_SCRIPTS/fixture_diff.sh"
capture
if [ "$RC" -eq 3 ] && printf '%s' "$OUT" | grep -q "WARN: fixture_diff.sh content differs" \
     && printf '%s' "$OUT" | grep -q "fix: .* --reconcile"; then
  pass "content diff -> WARN: + fix: + exit 3"
else
  fail "content diff -> WARN: + fix: + exit 3 (rc=$RC, out=$OUT)"
fi

# --- scenario E: --quiet suppresses INFO lines ------------------------------
capture --quiet
if printf '%s' "$OUT" | grep -q "^INFO:"; then
  fail "--quiet suppresses INFO lines (out=$OUT)"
else
  pass "--quiet suppresses INFO lines"
fi

# --- scenario G: --help -> exit 0 and documents exit codes -------------------
capture --help
if [ "$RC" -eq 0 ] && printf '%s' "$OUT" | grep -q "3   content drift"; then
  pass "--help -> exit 0 + exit-code table"
else
  fail "--help -> exit 0 + exit-code table (rc=$RC, out=$OUT)"
fi

# --- scenario H: reconcile requires an explicit direction -------------------
write_jobs '[{"script": "fixture_diff.sh"}]'
repo_before="$(<"$REPO/fixture_diff.sh")"
hermes_before="$(<"$HERMES_SCRIPTS/fixture_diff.sh")"
capture --reconcile
if [ "$RC" -eq 64 ] && [ "$(<"$REPO/fixture_diff.sh")" = "$repo_before" ] \
    && [ "$(<"$HERMES_SCRIPTS/fixture_diff.sh")" = "$hermes_before" ]; then
  pass "reconcile without --toward -> exit 64 + unchanged fixtures"
else
  fail "reconcile without --toward -> exit 64 + unchanged fixtures (rc=$RC, out=$OUT)"
fi

# --- scenario I: reconcile repo dry run --------------------------------------
capture --reconcile --toward=repo
if [ "$RC" -eq 0 ] && printf '%s' "$OUT" | grep -q "PLAN: cp $HERMES_SCRIPTS/fixture_diff.sh $REPO/fixture_diff.sh" \
    && ! cmp -s "$REPO/fixture_diff.sh" "$HERMES_SCRIPTS/fixture_diff.sh" \
    && grep -q 'v1' "$REPO/fixture_diff.sh"; then
  pass "reconcile toward repo dry run -> repo PLAN: + unchanged repo"
else
  fail "reconcile toward repo dry run -> repo PLAN: + unchanged repo (rc=$RC, out=$OUT)"
fi

# --- scenario J: reconcile deployed apply -----------------------------------
capture --reconcile --toward=deployed --apply
if [ "$RC" -eq 0 ] && cmp -s "$REPO/fixture_diff.sh" "$HERMES_SCRIPTS/fixture_diff.sh"; then
  capture
  if [ "$RC" -eq 0 ]; then
    pass "reconcile toward deployed apply -> equal + plain exit 0"
  else
    fail "reconcile toward deployed apply -> plain exit 0 (rc=$RC, out=$OUT)"
  fi
else
  fail "reconcile toward deployed apply -> equal + plain exit 0 (rc=$RC, out=$OUT)"
fi

# Re-diverge after scenario J so this direction exercises an actual copy.
printf '%s\n' '#!/usr/bin/env bash' 'echo v3-deployed' > "$HERMES_SCRIPTS/fixture_diff.sh"

# --- non-git repo now fails closed before copying anything -------------------
write_jobs '[{"script": "fixture_diff.sh"}]'
repo_before_nongit="$(<"$REPO/fixture_diff.sh")"
capture --reconcile --toward=repo --apply
if [ "$RC" -eq 1 ] \
    && printf '%s' "$OUT" | grep -q "cannot verify repo worktree cleanliness (not a git work tree)" \
    && [ "$(<"$REPO/fixture_diff.sh")" = "$repo_before_nongit" ]; then
  pass "non-git repo apply -> fail closed + exit 1 + file unchanged"
else
  fail "non-git repo apply -> fail closed + exit 1 + file unchanged (rc=$RC, out=$OUT)"
fi

# --- --force still applies on an unverifiable worktree -----------------------
# Stream contract: the override WARN goes to STDOUT, never stderr.
capture_split --reconcile --toward=repo --apply --force
if [ "$RC" -eq 0 ] && grep -q "continuing because --force was given" "$SPLIT_OUT" \
    && ! grep -q "continuing because --force was given" "$SPLIT_ERR" \
    && ! grep -qE '^WARN.*force' "$SPLIT_ERR" \
    && cmp -s "$REPO/fixture_diff.sh" "$HERMES_SCRIPTS/fixture_diff.sh"; then
  pass "non-git repo apply --force -> WARN on stdout (not stderr) + copy + exit 0"
else
  fail "non-git repo apply --force -> WARN on stdout (not stderr) + copy + exit 0 (rc=$RC, stdout=$(<"$SPLIT_OUT"), stderr=$(<"$SPLIT_ERR"))"
fi

# Scenario K now runs after a clean git init so the cleanliness check passes.
printf '%s\n' '#!/usr/bin/env bash' 'echo v3b-deployed' > "$HERMES_SCRIPTS/fixture_diff.sh"
REPO_ROOT="$TMP/repo"
git -C "$REPO_ROOT" -c init.defaultBranch=main init -q
cp "$SCRIPT_DIR/../.gitignore" "$REPO_ROOT/.gitignore"
git -C "$REPO_ROOT" add -A
git -C "$REPO_ROOT" -c user.email=test@example.invalid -c user.name=test \
  -c commit.gpgsign=false commit -q -m baseline-before-k

# --- scenario K: reconcile repo apply ---------------------------------------
capture --reconcile --toward=repo --apply
if [ "$RC" -eq 0 ] && cmp -s "$REPO/fixture_diff.sh" "$HERMES_SCRIPTS/fixture_diff.sh" \
    && grep -q 'v3b-deployed' "$REPO/fixture_diff.sh"; then
  capture
  if [ "$RC" -eq 0 ]; then
    pass "reconcile toward repo apply -> equal + plain exit 0"
  else
    fail "reconcile toward repo apply -> plain exit 0 (rc=$RC, out=$OUT)"
  fi
else
  fail "reconcile toward repo apply -> equal + plain exit 0 (rc=$RC, out=$OUT)"
fi

# --- scenario L: no drift with apply -> informational exit 0 ----------------
write_jobs '[{"script": "fixture_ok.sh"}]'
capture --reconcile --toward=deployed --apply
if [ "$RC" -eq 0 ] && printf '%s' "$OUT" | grep -q "INFO: no content drift; nothing to reconcile"; then
  pass "no drift reconcile apply -> INFO: + exit 0"
else
  fail "no drift reconcile apply -> INFO: + exit 0 (rc=$RC, out=$OUT)"
fi

# --- scenario F: unreadable jobs.json -> exit 2 -----------------------------
rm "$CRON_DIR/jobs.json"
capture
if [ "$RC" -eq 2 ]; then
  pass "missing jobs.json -> exit 2"
else
  fail "missing jobs.json -> exit 2 (rc=$RC, out=$OUT)"
fi

# --- additional usage and parse/error-precedence coverage --------------------
write_jobs '[{"script": "fixture_ok.sh"}]'
capture --unknown
if [ "$RC" -eq 64 ]; then
  pass "unknown argument -> exit 64"
else
  fail "unknown argument -> exit 64 (rc=$RC, out=$OUT)"
fi

capture --apply
if [ "$RC" -eq 64 ]; then
  pass "--apply without --reconcile -> exit 64"
else
  fail "--apply without --reconcile -> exit 64 (rc=$RC, out=$OUT)"
fi

capture --toward=repo
if [ "$RC" -eq 64 ]; then
  pass "--toward without --reconcile -> exit 64"
else
  fail "--toward without --reconcile -> exit 64 (rc=$RC, out=$OUT)"
fi

write_jobs '{malformed json'
capture
if [ "$RC" -eq 2 ]; then
  pass "malformed jobs.json -> exit 2"
else
  fail "malformed jobs.json -> exit 2 (rc=$RC, out=$OUT)"
fi

write_jobs '[{"script": "fixture_diff.sh"}, {"script": "missing-hard-error.sh"}]'
printf '%s\n' '#!/usr/bin/env bash' 'echo drift-repo' > "$REPO/fixture_diff.sh"
printf '%s\n' '#!/usr/bin/env bash' 'echo drift-deployed' > "$HERMES_SCRIPTS/fixture_diff.sh"
capture
if [ "$RC" -eq 1 ] && printf '%s' "$OUT" | grep -q 'ERROR: missing-hard-error.sh'; then
  pass "ERROR masks drift -> exit 1"
else
  fail "ERROR masks drift -> exit 1 (rc=$RC, out=$OUT)"
fi

write_jobs '[{"script": "../unsafe.sh"}]'
capture --reconcile --toward=repo --apply
if [ "$RC" -eq 1 ] && printf '%s' "$OUT" | grep -q "ERROR: unsafe script name"; then
  pass "unsafe script name -> ERROR + exit 1"
else
  fail "unsafe script name -> ERROR + exit 1 (rc=$RC, out=$OUT)"
fi

# --- scenario A: --quiet with no-drift reconcile -> no INFO: line ------------
write_jobs '[{"script": "fixture_ok.sh"}]'
capture --quiet --reconcile --toward=deployed
if [ "$RC" -eq 0 ] && ! printf '%s' "$OUT" | grep -q "INFO:"; then
  pass "--quiet no-drift reconcile -> exit 0 without INFO:"
else
  fail "--quiet no-drift reconcile -> exit 0 without INFO: (rc=$RC, out=$OUT)"
fi

# --- git-based scenarios: dirty-worktree refusal and --force -----------------
# These scenarios re-init a git repo over the fixture root after scenarios A-L
# have already run, so they cannot affect any earlier result.
REPO_ROOT="$TMP/repo"
git_commit() {
  git -C "$REPO_ROOT" -c user.email=test@example.invalid -c user.name=test \
    -c commit.gpgsign=false commit -q -m "$1"
}
git -C "$REPO_ROOT" -c init.defaultBranch=main init -q
git -C "$REPO_ROOT" add -A
git_commit baseline

# --- scenario B: dirty repo worktree refuses --toward=repo --apply -----------
printf '%s\n' '#!/usr/bin/env bash' 'echo v4-deployed' > "$HERMES_SCRIPTS/fixture_diff.sh"
write_jobs '[{"script": "fixture_diff.sh"}]'
printf '%s\n' '#!/usr/bin/env bash' 'echo uncommitted-repo-edit' > "$REPO/$FIX_OK"
repo_diff_before="$(<"$REPO/fixture_diff.sh")"
capture --reconcile --toward=repo --apply
if [ "$RC" -eq 1 ] && printf '%s' "$OUT" | grep -q "repo worktree is dirty" \
    && printf '%s' "$OUT" | grep -q "fixture_ok.sh" \
    && [ "$(<"$REPO/fixture_diff.sh")" = "$repo_diff_before" ]; then
  pass "dirty repo worktree -> refuse apply + exit 1 + offending path + file unchanged"
else
  fail "dirty repo worktree -> refuse apply + exit 1 + file unchanged (rc=$RC, out=$OUT)"
fi

# --- scenario C: --force overrides the refusal and applies the copy ----------
# Stream contract: the override WARN goes to STDOUT, never stderr.
capture_split --reconcile --toward=repo --apply --force
if [ "$RC" -eq 0 ] && grep -q "continuing because --force was given" "$SPLIT_OUT" \
    && ! grep -q "continuing because --force was given" "$SPLIT_ERR" \
    && ! grep -qE '^WARN.*force' "$SPLIT_ERR" \
    && cmp -s "$REPO/fixture_diff.sh" "$HERMES_SCRIPTS/fixture_diff.sh"; then
  pass "--force on dirty worktree -> WARN on stdout (not stderr) + exit 0 + repo file equals deployed"
else
  fail "--force on dirty worktree -> WARN on stdout (not stderr) + exit 0 + repo file equals deployed (rc=$RC, stdout=$(<"$SPLIT_OUT"), stderr=$(<"$SPLIT_ERR"))"
fi

# --- scenario D: --force is only valid with --reconcile --apply --toward=repo -
capture --force
if [ "$RC" -eq 64 ]; then
  pass "--force alone -> exit 64"
else
  fail "--force alone -> exit 64 (rc=$RC, out=$OUT)"
fi

capture --reconcile --toward=deployed --apply --force
if [ "$RC" -eq 64 ]; then
  pass "--force with --toward=deployed -> exit 64"
else
  fail "--force with --toward=deployed -> exit 64 (rc=$RC, out=$OUT)"
fi

# --- scenario E: clean repo worktree applies without --force ------------------
git -C "$REPO_ROOT" add -A
git_commit clean
printf '%s\n' '#!/usr/bin/env bash' 'echo v5-deployed' > "$HERMES_SCRIPTS/fixture_diff.sh"
capture --reconcile --toward=repo --apply
if [ "$RC" -eq 0 ] && cmp -s "$REPO/fixture_diff.sh" "$HERMES_SCRIPTS/fixture_diff.sh" \
    && grep -q 'v5-deployed' "$REPO/fixture_diff.sh"; then
  pass "clean repo worktree -> apply succeeds + exit 0"
else
  fail "clean repo worktree -> apply succeeds + exit 0 (rc=$RC, out=$OUT)"
fi

# --- atomicity: late validation failure must not apply earlier files --------
ATOMIC_A="fixture_atomic_a.sh"
ATOMIC_B="fixture_atomic_b.sh"
printf '%s\n' '#!/usr/bin/env bash' 'echo atomic-a-repo' > "$REPO/$ATOMIC_A"
printf '%s\n' '#!/usr/bin/env bash' 'echo atomic-a-deployed' > "$HERMES_SCRIPTS/$ATOMIC_A"
printf '%s\n' 'echo atomic-b-target' > "$TMP/atomic-target.txt"
ln -s "$TMP/atomic-target.txt" "$REPO/$ATOMIC_B"
printf '%s\n' '#!/usr/bin/env bash' 'echo atomic-b-deployed' > "$HERMES_SCRIPTS/$ATOMIC_B"
write_jobs "[{\"script\": \"$ATOMIC_A\"}, {\"script\": \"$ATOMIC_B\"}]"
cp "$REPO/$ATOMIC_A" "$TMP/atomic-a-before"
capture --reconcile --toward=repo --apply --force
if [ "$RC" -eq 1 ] && printf '%s' "$OUT" | grep -q "refusing to write through symlink" \
    && cmp -s "$REPO/$ATOMIC_A" "$TMP/atomic-a-before"; then
  pass "second destination symlink -> exit 1 + first file unmodified"
else
  fail "second destination symlink -> exit 1 + first file unmodified (rc=$RC, out=$OUT)"
fi

# --- --quiet still prints PLAN:/APPLIED: ------------------------------------
QUIET_FIX="fixture_quiet.sh"
printf '%s\n' '#!/usr/bin/env bash' 'echo quiet-repo' > "$REPO/$QUIET_FIX"
printf '%s\n' '#!/usr/bin/env bash' 'echo quiet-deployed' > "$HERMES_SCRIPTS/$QUIET_FIX"
write_jobs "[{\"script\": \"$QUIET_FIX\"}]"
capture --quiet --reconcile --toward=deployed
if [ "$RC" -eq 0 ] && printf '%s' "$OUT" | grep -q "^PLAN: cp " \
    && ! printf '%s' "$OUT" | grep -q "^INFO:"; then
  pass "--quiet reconcile dry run -> PLAN: printed"
else
  fail "--quiet reconcile dry run -> PLAN: printed (rc=$RC, out=$OUT)"
fi

capture --quiet --reconcile --toward=deployed --apply
if [ "$RC" -eq 0 ] && printf '%s' "$OUT" | grep -q "^APPLIED: cp "; then
  pass "--quiet reconcile apply -> APPLIED: printed"
else
  fail "--quiet reconcile apply -> APPLIED: printed (rc=$RC, out=$OUT)"
fi

# --- Finding 2: cleanliness scope is $REPO_RESOLVED only (scripts/) ---------
# Reset to a clean git baseline with a drifted script.
git -C "$REPO_ROOT" reset -q --hard
git -C "$REPO_ROOT" clean -qfd
SCOPE_FIX="fixture_scope.sh"
printf '%s\n' '#!/usr/bin/env bash' 'echo scope-repo' > "$REPO/$SCOPE_FIX"
printf '%s\n' '#!/usr/bin/env bash' 'echo scope-deployed' > "$HERMES_SCRIPTS/$SCOPE_FIX"
write_jobs "[{\"script\": \"$SCOPE_FIX\"}]"
git -C "$REPO_ROOT" add -A
git_commit scope-baseline

# Dirty file OUTSIDE the checked dir (repo root) must NOT block reconcile.
printf '%s\n' 'outside dirty' > "$REPO_ROOT/outside.txt"
capture --reconcile --toward=repo --apply
if [ "$RC" -eq 0 ] && cmp -s "$REPO/$SCOPE_FIX" "$HERMES_SCRIPTS/$SCOPE_FIX" \
    && grep -q 'scope-deployed' "$REPO/$SCOPE_FIX"; then
  pass "dirty file outside scripts/ -> reconcile still applies (scope = scripts/ only)"
else
  fail "dirty file outside scripts/ -> reconcile still applies (rc=$RC, out=$OUT)"
fi

# Untracked/dirty file INSIDE scripts/ must still block.
rm -f "$REPO_ROOT/outside.txt"
git -C "$REPO_ROOT" add -A
git_commit scope-clean-inside
printf '%s\n' '#!/usr/bin/env bash' 'echo scope-deployed-2' > "$HERMES_SCRIPTS/$SCOPE_FIX"
write_jobs "[{\"script\": \"$SCOPE_FIX\"}]"
repo_scope_before="$(<"$REPO/$SCOPE_FIX")"
printf '%s\n' 'untracked inside' > "$REPO/untracked_inside.txt"
capture --reconcile --toward=repo --apply
if [ "$RC" -eq 1 ] && printf '%s' "$OUT" | grep -q "repo worktree is dirty" \
    && printf '%s' "$OUT" | grep -q "REFUSED: dirty-worktree" \
    && [ "$(<"$REPO/$SCOPE_FIX")" = "$repo_scope_before" ]; then
  pass "untracked file inside scripts/ -> refuse apply + REFUSED: dirty-worktree + unchanged"
else
  fail "untracked file inside scripts/ -> refuse apply + exit 1 (rc=$RC, out=$OUT)"
fi
rm -f "$REPO/untracked_inside.txt"

# --- interrupted apply leftover stays ignored and out of cleanliness probe ---
CRASH_LEFTOVER="$REPO/$SCOPE_FIX.tmp.Ab12Cd"
printf '%s\n' 'interrupted copy' > "$CRASH_LEFTOVER"
CRASH_STATUS="$(git -C "$REPO_ROOT" status --porcelain -- scripts/)"
capture --quiet --reconcile --toward=repo --apply
if [ -z "$CRASH_STATUS" ] && [ "$RC" -eq 0 ] \
    && ! printf '%s' "$OUT" | grep -Fq "$SCOPE_FIX.tmp." \
    && ! printf '%s' "$OUT" | grep -q "REFUSED: dirty-worktree" \
    && cmp -s "$REPO/$SCOPE_FIX" "$HERMES_SCRIPTS/$SCOPE_FIX"; then
  pass "interrupted apply leftover (foo.sh.tmp.XXXXXX) is gitignored and not reported as drift"
else
  fail "interrupted apply leftover (foo.sh.tmp.XXXXXX) is gitignored and not reported as drift (rc=$RC, status=$CRASH_STATUS, out=$OUT)"
fi
rm -f "$CRASH_LEFTOVER"

# The checker's stderr/stdout split is by redirection in scripts/check-ops-drift.sh;
# this harness asserts on merged output (run_checker captures 2>&1).
# --- directory at repo path (apply) -> reachable contract ------------------
git -C "$REPO_ROOT" add -A
git_commit dir-dest-baseline 2>/dev/null || true
DIRDEST_FIX="fixture_dirdest.sh"
printf '%s\n' '#!/usr/bin/env bash' 'echo dirdest-repo' > "$REPO/$DIRDEST_FIX"
printf '%s\n' '#!/usr/bin/env bash' 'echo dirdest-deployed' > "$HERMES_SCRIPTS/$DIRDEST_FIX"
git -C "$REPO_ROOT" add -A
git_commit dir-dest-commit
# Replace the repo-side path with a directory; drift detection requires [ -f ]
# on both sides, so the -d guard in reconcile is not reachable via this path.
rm -f "$REPO/$DIRDEST_FIX"
mkdir -p "$REPO/$DIRDEST_FIX"
write_jobs "[{\"script\": \"$DIRDEST_FIX\"}]"
capture --reconcile --toward=repo --apply --force
DIRDEST_TMP_LITTER="$(find "$REPO/$DIRDEST_FIX" -name '*.tmp.*' -print)"
if [ "$RC" -eq 1 ] && printf '%s' "$OUT" | grep -q "missing from repo scripts dir" \
    && [ -d "$REPO/$DIRDEST_FIX" ] && [ -z "$DIRDEST_TMP_LITTER" ] \
    && ! printf '%s' "$OUT" | grep -q "APPLIED:"; then
  pass "directory at repo path (apply) -> exit 1, no APPLIED:, dir preserved, no temp litter"
else
  fail "directory at repo path (apply) -> exit 1, no APPLIED:, dir preserved, no temp litter (rc=$RC, dir=$([ -d "$REPO/$DIRDEST_FIX" ] && echo yes || echo no), litter=$DIRDEST_TMP_LITTER, out=$OUT)"
fi
rm -rf "$REPO/$DIRDEST_FIX"

# --- dry-run reconcile onto a symlink destination -> refused on stdout ------
SYMLINK_DRY_FIX="fixture_symlink_dry.sh"
printf '%s\n' '#!/usr/bin/env bash' 'echo symlink-dry-repo' > "$REPO/$SYMLINK_DRY_FIX"
printf '%s\n' '#!/usr/bin/env bash' 'echo symlink-dry-deployed' > "$HERMES_SCRIPTS/$SYMLINK_DRY_FIX"
git -C "$REPO_ROOT" add -A
git_commit symlink-dry-baseline 2>/dev/null || true
printf '%s\n' 'symlink-target-unchanged' > "$TMP/symlink-dry-target.txt"
rm -f "$REPO/$SYMLINK_DRY_FIX"
ln -s "$TMP/symlink-dry-target.txt" "$REPO/$SYMLINK_DRY_FIX"
write_jobs "[{\"script\": \"$SYMLINK_DRY_FIX\"}]"
capture --reconcile --toward=repo
if [ "$RC" -eq 1 ] && printf '%s' "$OUT" | grep -q "REFUSED: validation — see stderr" \
    && [ "$(<"$TMP/symlink-dry-target.txt")" = "symlink-target-unchanged" ]; then
  pass "dry-run reconcile onto symlink destination -> REFUSED stdout + target unchanged"
else
  fail "dry-run reconcile onto symlink destination -> REFUSED stdout + target unchanged (rc=$RC, out=$OUT)"
fi
rm -f "$REPO/$SYMLINK_DRY_FIX"
rm -f "$TMP/symlink-dry-target.txt"


# --- directory at repo path (dry-run) -> reachable contract ----------------
DIRDEST_DRY_FIX="fixture_dirdest_dry.sh"
printf '%s\n' '#!/usr/bin/env bash' 'echo dirdest-dry-repo' > "$REPO/$DIRDEST_DRY_FIX"
printf '%s\n' '#!/usr/bin/env bash' 'echo dirdest-dry-deployed' > "$HERMES_SCRIPTS/$DIRDEST_DRY_FIX"
git -C "$REPO_ROOT" add -A
git_commit dirdest-dry-baseline 2>/dev/null || true
rm -f "$REPO/$DIRDEST_DRY_FIX"
mkdir -p "$REPO/$DIRDEST_DRY_FIX"
write_jobs "[{\"script\": \"$DIRDEST_DRY_FIX\"}]"
capture --reconcile --toward=repo
DIRDEST_DRY_TMP_LITTER="$(find "$REPO/$DIRDEST_DRY_FIX" -name '*.tmp.*' -print)"
if [ "$RC" -eq 1 ] && printf '%s' "$OUT" | grep -q "missing from repo scripts dir" \
    && [ -d "$REPO/$DIRDEST_DRY_FIX" ] && [ -z "$DIRDEST_DRY_TMP_LITTER" ] \
    && ! printf '%s' "$OUT" | grep -q "APPLIED:"; then
  pass "directory at repo path (dry-run) -> exit 1, no APPLIED:, dir preserved"
else
  fail "directory at repo path (dry-run) -> exit 1, no APPLIED:, dir preserved (rc=$RC, dir=$([ -d "$REPO/$DIRDEST_DRY_FIX" ] && echo yes || echo no), litter=$DIRDEST_DRY_TMP_LITTER, out=$OUT)"
fi
rm -rf "$REPO/$DIRDEST_DRY_FIX"

# --- hardening: stdout/stderr split, destination mode, git-status failure ----

# --- content-drift WARN goes to stderr, never stdout -------------------------
printf '%s\n' '#!/usr/bin/env bash' 'echo warn-split-repo' > "$REPO/fixture_diff.sh"
printf '%s\n' '#!/usr/bin/env bash' 'echo warn-split-deployed' > "$HERMES_SCRIPTS/fixture_diff.sh"
write_jobs '[{"script": "fixture_diff.sh"}]'
capture_split
if [ "$RC" -eq 3 ] && ! grep -q "WARN:" "$SPLIT_OUT" && ! grep -q "fix:" "$SPLIT_OUT" \
    && grep -q "WARN: fixture_diff.sh content differs" "$SPLIT_ERR" \
    && grep -q "fix: .* --reconcile" "$SPLIT_ERR"; then
  pass "content-drift WARN + fix hints on stderr, stdout clean"
else
  fail "content-drift WARN + fix hints on stderr, stdout clean (rc=$RC, stdout=$(<"$SPLIT_OUT"), stderr=$(<"$SPLIT_ERR"))"
fi

# --- mode preservation: toward=repo keeps the repo file's 0755 ---------------
# NOTE: the two mode-preservation tests below assert only the final content and
# mode, so they would also pass if chmod ran after mv instead of before. They do
# not pin operation ordering; the chmod --reference failure test further down
# covers the ordering-sensitive fail-closed guard.
MODE_FIX="fixture_mode.sh"
printf '%s\n' '#!/usr/bin/env bash' 'echo mode-repo' > "$REPO/$MODE_FIX"
printf '%s\n' '#!/usr/bin/env bash' 'echo mode-deployed' > "$HERMES_SCRIPTS/$MODE_FIX"
chmod 0755 "$REPO/$MODE_FIX"
chmod 0644 "$HERMES_SCRIPTS/$MODE_FIX"
write_jobs "[{\"script\": \"$MODE_FIX\"}]"
git -C "$REPO_ROOT" add -A
git_commit mode-baseline
capture_split --reconcile --toward=repo --apply
if [ "$RC" -eq 0 ] && cmp -s "$REPO/$MODE_FIX" "$HERMES_SCRIPTS/$MODE_FIX" \
    && grep -q 'mode-deployed' "$REPO/$MODE_FIX" \
    && [ "$(stat -c '%a' "$REPO/$MODE_FIX")" = "755" ] \
    && [ "$(stat -c '%a' "$HERMES_SCRIPTS/$MODE_FIX")" = "644" ]; then
  pass "toward=repo apply -> content copied, repo keeps 0755, deployed stays 0644"
else
  fail "toward=repo apply -> content copied, repo keeps 0755, deployed stays 0644 (rc=$RC, repo-mode=$(stat -c '%a' "$REPO/$MODE_FIX"), deployed-mode=$(stat -c '%a' "$HERMES_SCRIPTS/$MODE_FIX"), out=$(<"$SPLIT_OUT"), err=$(<"$SPLIT_ERR"))"
fi

# --- mode preservation: toward=deployed keeps the deployed file's 0644 -------
printf '%s\n' '#!/usr/bin/env bash' 'echo mode-repo-2' > "$REPO/$MODE_FIX"
chmod 0755 "$REPO/$MODE_FIX"
chmod 0644 "$HERMES_SCRIPTS/$MODE_FIX"
capture_split --reconcile --toward=deployed --apply
if [ "$RC" -eq 0 ] && cmp -s "$REPO/$MODE_FIX" "$HERMES_SCRIPTS/$MODE_FIX" \
    && grep -q 'mode-repo-2' "$HERMES_SCRIPTS/$MODE_FIX" \
    && [ "$(stat -c '%a' "$HERMES_SCRIPTS/$MODE_FIX")" = "644" ] \
    && [ "$(stat -c '%a' "$REPO/$MODE_FIX")" = "755" ]; then
  pass "toward=deployed apply -> content copied, deployed stays 0644 (not 0755)"
else
  fail "toward=deployed apply -> content copied, deployed stays 0644 (rc=$RC, deployed-mode=$(stat -c '%a' "$HERMES_SCRIPTS/$MODE_FIX"), out=$(<"$SPLIT_OUT"), err=$(<"$SPLIT_ERR"))"
fi

# --- chmod --reference failure -> fail closed -------------------------------
# Guard protected: the `chmod --reference="$DST"` failure branch in
# check-ops-drift.sh. If that branch is removed (or chmod errors are ignored),
# the copy is applied and this test fails.
CHMOD_SHIM_DIR="$TMP/chmod-shim"
mkdir -p "$CHMOD_SHIM_DIR"
REAL_CHMOD="$(command -v chmod)"
cat > "$CHMOD_SHIM_DIR/chmod" <<EOF
#!/usr/bin/env bash
for a in "\$@"; do
  case "\$a" in
    --reference|--reference=*) echo "chmod: simulated --reference failure" >&2; exit 1 ;;
  esac
done
exec "$REAL_CHMOD" "\$@"
EOF
chmod +x "$CHMOD_SHIM_DIR/chmod"
MODE_FAIL_FIX="fixture_mode_fail.sh"
printf '%s\n' '#!/usr/bin/env bash' 'echo modefail-repo' > "$REPO/$MODE_FAIL_FIX"
printf '%s\n' '#!/usr/bin/env bash' 'echo modefail-deployed' > "$HERMES_SCRIPTS/$MODE_FAIL_FIX"
write_jobs "[{\"script\": \"$MODE_FAIL_FIX\"}]"
mode_fail_before="$(<"$HERMES_SCRIPTS/$MODE_FAIL_FIX")"
SPLIT_OUT="$TMP/split-stdout.log"
SPLIT_ERR="$TMP/split-stderr.log"
set +e
PATH="$CHMOD_SHIM_DIR:$PATH" \
HERMES_SCRIPTS_DIR="$HERMES_SCRIPTS" \
HERMES_CRON_JOBS="$CRON_DIR/jobs.json" \
REPO_SCRIPTS_DIR="$REPO" \
  "$CHECKER" --reconcile --toward=deployed --apply >"$SPLIT_OUT" 2>"$SPLIT_ERR"
RC=$?
set -e
MODE_FAIL_LITTER="$(find "$HERMES_SCRIPTS" -maxdepth 1 -name "$MODE_FAIL_FIX.tmp.*" -print)"
if [ "$RC" -eq 1 ] \
    && grep -q "ERROR: cannot preserve destination mode" "$SPLIT_ERR" \
    && ! grep -q "APPLIED" "$SPLIT_OUT" \
    && [ "$(<"$HERMES_SCRIPTS/$MODE_FAIL_FIX")" = "$mode_fail_before" ] \
    && [ -z "$MODE_FAIL_LITTER" ]; then
  pass "chmod --reference failure -> ERROR + exit 1 + destination untouched + no temp litter"
else
  fail "chmod --reference failure -> ERROR + exit 1 (rc=$RC, stdout=$(<"$SPLIT_OUT"), stderr=$(<"$SPLIT_ERR"), litter=$MODE_FAIL_LITTER)"
fi

# --- dirty-worktree refusal: stdout is exactly one REFUSED line --------------
# --quiet isolates the refusal line from the pre-reconcile INFO listing; the
# REFUSED line itself must never be gated by --quiet.
printf '%s\n' '#!/usr/bin/env bash' 'echo split-repo' > "$REPO/fixture_diff.sh"
printf '%s\n' '#!/usr/bin/env bash' 'echo split-deployed' > "$HERMES_SCRIPTS/fixture_diff.sh"
write_jobs '[{"script": "fixture_diff.sh"}]'
git -C "$REPO_ROOT" add -A
git_commit split-baseline
for i in {1..12}; do
  printf 'dirty\n' > "$REPO/untracked_split_$i.txt"
done
repo_split_before="$(<"$REPO/fixture_diff.sh")"
capture_split --quiet --reconcile --toward=repo --apply
if [ "$RC" -eq 1 ] \
    && [ "$(<"$SPLIT_OUT")" = "REFUSED: dirty-worktree — see stderr" ] \
    && grep -q "untracked_split_1.txt" "$SPLIT_ERR" \
    && grep -q "\.\.\. 2 more" "$SPLIT_ERR" \
    && grep -q "ERROR: repo worktree is dirty" "$SPLIT_ERR" \
    && [ "$(<"$REPO/fixture_diff.sh")" = "$repo_split_before" ]; then
  pass "dirty-worktree refusal -> stdout exactly one REFUSED line, listing + '2 more' on stderr"
else
  fail "dirty-worktree refusal -> stdout exactly one REFUSED line (rc=$RC, stdout=$(<"$SPLIT_OUT"), stderr=$(<"$SPLIT_ERR"))"
fi
rm -f "$REPO"/untracked_split_*.txt

# --- non-quiet dirty-worktree refusal: still exactly one REFUSED line --------
# Guard protected: the refusal path must emit exactly one REFUSED line on
# stdout even when ordinary OK/INFO lines are also printed (--quiet only hides
# those; it must not change the refusal contract).
for i in {1..3}; do
  printf 'dirty\n' > "$REPO/untracked_nq_$i.txt"
done
repo_nq_before="$(<"$REPO/fixture_diff.sh")"
capture_split --reconcile --toward=repo --apply
REFUSED_LINES="$(grep -c '^REFUSED:' "$SPLIT_OUT" || true)"
if [ "$RC" -eq 1 ] && [ "$REFUSED_LINES" = "1" ] \
    && [ "$(<"$REPO/fixture_diff.sh")" = "$repo_nq_before" ]; then
  pass "non-quiet dirty-worktree refusal -> exactly one REFUSED line on stdout"
else
  fail "non-quiet dirty-worktree refusal -> exactly one REFUSED line (rc=$RC, count=$REFUSED_LINES, stdout=$(<"$SPLIT_OUT"))"
fi
rm -f "$REPO"/untracked_nq_*.txt

# --- git status failure -> ERROR (unverifiable), not a dirty-worktree claim --
# PATH shim: real git for everything except `git -C <dir> status`, which fails.
GIT_SHIM_DIR="$TMP/git-shim"
mkdir -p "$GIT_SHIM_DIR"
REAL_GIT="$(command -v git)"
cat > "$GIT_SHIM_DIR/git" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = "-C" ] && [ "\${3:-}" = "status" ]; then
  echo "fatal: simulated git status failure" >&2
  exit 128
fi
exec "$REAL_GIT" "\$@"
EOF
chmod +x "$GIT_SHIM_DIR/git"
printf '%s\n' '#!/usr/bin/env bash' 'echo status-fail-repo' > "$REPO/fixture_diff.sh"
git -C "$REPO_ROOT" add -A
git_commit status-fail-baseline
printf '%s\n' '#!/usr/bin/env bash' 'echo status-fail-deployed' > "$HERMES_SCRIPTS/fixture_diff.sh"
write_jobs '[{"script": "fixture_diff.sh"}]'
repo_status_before="$(<"$REPO/fixture_diff.sh")"
SPLIT_OUT="$TMP/split-stdout.log"
SPLIT_ERR="$TMP/split-stderr.log"
set +e
PATH="$GIT_SHIM_DIR:$PATH" \
HERMES_SCRIPTS_DIR="$HERMES_SCRIPTS" \
HERMES_CRON_JOBS="$CRON_DIR/jobs.json" \
REPO_SCRIPTS_DIR="$REPO" \
  "$CHECKER" --quiet --reconcile --toward=repo --apply >"$SPLIT_OUT" 2>"$SPLIT_ERR"
RC=$?
set -e
if [ "$RC" -eq 1 ] \
    && grep -q "ERROR: cannot verify repo worktree cleanliness (git status failed)" "$SPLIT_ERR" \
    && grep -q "simulated git status failure" "$SPLIT_ERR" \
    && [ "$(<"$SPLIT_OUT")" = "REFUSED: status-failed — see stderr" ] \
    && ! grep -q "REFUSED: dirty-worktree" "$SPLIT_OUT" "$SPLIT_ERR" \
    && ! grep -q "repo worktree is dirty" "$SPLIT_ERR" \
    && [ "$(<"$REPO/fixture_diff.sh")" = "$repo_status_before" ]; then
  pass "git status failure -> exit 1 + ERROR cannot verify + REFUSED: status-failed, no dirty claim"
else
  fail "git status failure -> exit 1 + ERROR cannot verify (rc=$RC, stdout=$(<"$SPLIT_OUT"), stderr=$(<"$SPLIT_ERR"))"
fi

# --- FIX 1: git status warning with rc 0 means cleanliness is UNVERIFIABLE ---
# Guard protected: the `[ -s "$GIT_ERR_TMP" ]` (status-incomplete) branch in
# check-ops-drift.sh. If that branch is removed, the empty porcelain output is
# treated as clean and the copy is applied, so all three tests below fail.
#
# Shim: warning on stderr, exit 0, empty stdout -- hiding any real dirty state.
cat > "$GIT_SHIM_DIR/git" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = "-C" ] && [ "\${3:-}" = "status" ]; then
  echo "warning: could not open directory 'scripts/lost+found': Permission denied" >&2
  exit 0
fi
exec "$REAL_GIT" "\$@"
EOF
chmod +x "$GIT_SHIM_DIR/git"

# (a) worktree actually clean, warning on stderr only -> still refused.
git -C "$REPO_ROOT" reset -q --hard
git -C "$REPO_ROOT" clean -qfd
printf '%s\n' '#!/usr/bin/env bash' 'echo status-warn-deployed' > "$HERMES_SCRIPTS/fixture_diff.sh"
write_jobs '[{"script": "fixture_diff.sh"}]'
repo_warn_before="$(<"$REPO/fixture_diff.sh")"
SPLIT_OUT="$TMP/split-stdout.log"
SPLIT_ERR="$TMP/split-stderr.log"
set +e
PATH="$GIT_SHIM_DIR:$PATH" \
HERMES_SCRIPTS_DIR="$HERMES_SCRIPTS" \
HERMES_CRON_JOBS="$CRON_DIR/jobs.json" \
REPO_SCRIPTS_DIR="$REPO" \
  "$CHECKER" --quiet --reconcile --toward=repo --apply >"$SPLIT_OUT" 2>"$SPLIT_ERR"
RC=$?
set -e
if [ "$RC" -eq 1 ] \
    && grep -q "REFUSED: status-incomplete" "$SPLIT_OUT" \
    && grep -q "could not open directory" "$SPLIT_ERR" \
    && [ "$(<"$REPO/fixture_diff.sh")" = "$repo_warn_before" ] \
    && ! grep -q "APPLIED" "$SPLIT_OUT"; then
  pass "git status warning (rc 0), clean tree -> REFUSED: status-incomplete, file unchanged"
else
  fail "git status warning (rc 0), clean tree -> REFUSED: status-incomplete (rc=$RC, stdout=$(<"$SPLIT_OUT"), stderr=$(<"$SPLIT_ERR"))"
fi

# (b) anti-fail-open: a tracked file IS modified, but the shim hides it. A real
# git status would list it; the warning alone must force a refusal.
git -C "$REPO_ROOT" reset -q --hard
git -C "$REPO_ROOT" clean -qfd
printf '%s\n' '# tracked modification hidden by the shim' >> "$REPO/fixture_diff.sh"
write_jobs '[{"script": "fixture_diff.sh"}]'
repo_hidden_before="$(<"$REPO/fixture_diff.sh")"
set +e
PATH="$GIT_SHIM_DIR:$PATH" \
HERMES_SCRIPTS_DIR="$HERMES_SCRIPTS" \
HERMES_CRON_JOBS="$CRON_DIR/jobs.json" \
REPO_SCRIPTS_DIR="$REPO" \
  "$CHECKER" --quiet --reconcile --toward=repo --apply >"$SPLIT_OUT" 2>"$SPLIT_ERR"
RC=$?
set -e
if [ "$RC" -eq 1 ] \
    && grep -q "REFUSED: status-incomplete" "$SPLIT_OUT" \
    && grep -q "could not open directory" "$SPLIT_ERR" \
    && [ "$(<"$REPO/fixture_diff.sh")" = "$repo_hidden_before" ] \
    && ! grep -q "APPLIED" "$SPLIT_OUT"; then
  pass "git status warning hiding a tracked edit -> REFUSED: status-incomplete, destination unchanged"
else
  fail "git status warning hiding a tracked edit -> REFUSED: status-incomplete (rc=$RC, stdout=$(<"$SPLIT_OUT"), stderr=$(<"$SPLIT_ERR"))"
fi

# (c) same shim + --force -> WARN on stdout and the copy is applied.
git -C "$REPO_ROOT" reset -q --hard
git -C "$REPO_ROOT" clean -qfd
printf '%s\n' '#!/usr/bin/env bash' 'echo status-warn-force-deployed' > "$HERMES_SCRIPTS/fixture_diff.sh"
write_jobs '[{"script": "fixture_diff.sh"}]'
set +e
PATH="$GIT_SHIM_DIR:$PATH" \
HERMES_SCRIPTS_DIR="$HERMES_SCRIPTS" \
HERMES_CRON_JOBS="$CRON_DIR/jobs.json" \
REPO_SCRIPTS_DIR="$REPO" \
  "$CHECKER" --reconcile --toward=repo --apply --force >"$SPLIT_OUT" 2>"$SPLIT_ERR"
RC=$?
set -e
if [ "$RC" -eq 0 ] \
    && grep -q "WARN: git status incomplete" "$SPLIT_OUT" \
    && ! grep -q "WARN.*force" "$SPLIT_ERR" \
    && grep -q "^APPLIED: cp " "$SPLIT_OUT" \
    && cmp -s "$REPO/fixture_diff.sh" "$HERMES_SCRIPTS/fixture_diff.sh" \
    && grep -q 'status-warn-force-deployed' "$REPO/fixture_diff.sh"; then
  pass "git status warning (rc 0) + --force -> WARN on stdout (not stderr) + APPLIED + exit 0"
else
  fail "git status warning (rc 0) + --force -> WARN on stdout (not stderr) + APPLIED (rc=$RC, stdout=$(<"$SPLIT_OUT"), stderr=$(<"$SPLIT_ERR"))"
fi

# --- post-apply rescan keeps stderr on stderr --------------------------------
# Guard protected: the rescan's separate stdout/stderr capture in
# check-ops-drift.sh. With the old `2>&1`, the rescan's WARN/fix lines land on
# stdout and this test fails.
CMP_SHIM_DIR="$TMP/cmp-shim"
mkdir -p "$CMP_SHIM_DIR"
REAL_CMP="$(command -v cmp)"
cat > "$CMP_SHIM_DIR/cmp" <<EOF
#!/usr/bin/env bash
case "\${1:-}" in
  -s) exit 1 ;;
esac
exec "$REAL_CMP" "\$@"
EOF
chmod +x "$CMP_SHIM_DIR/cmp"
RESCAN_FIX="fixture_rescan.sh"
printf '%s\n' '#!/usr/bin/env bash' 'echo rescan-repo' > "$REPO/$RESCAN_FIX"
printf '%s\n' '#!/usr/bin/env bash' 'echo rescan-deployed' > "$HERMES_SCRIPTS/$RESCAN_FIX"
write_jobs "[{\"script\": \"$RESCAN_FIX\"}]"
SPLIT_OUT="$TMP/split-stdout.log"
SPLIT_ERR="$TMP/split-stderr.log"
set +e
PATH="$CMP_SHIM_DIR:$PATH" \
HERMES_SCRIPTS_DIR="$HERMES_SCRIPTS" \
HERMES_CRON_JOBS="$CRON_DIR/jobs.json" \
REPO_SCRIPTS_DIR="$REPO" \
  "$CHECKER" --reconcile --toward=deployed --apply >"$SPLIT_OUT" 2>"$SPLIT_ERR"
RC=$?
set -e
if [ "$RC" -eq 3 ] \
    && grep -q "^APPLIED: cp " "$SPLIT_OUT" \
    && ! grep -q "WARN:" "$SPLIT_OUT" \
    && ! grep -q "fix:" "$SPLIT_OUT" \
    && grep -q "WARN: $RESCAN_FIX content differs" "$SPLIT_ERR" \
    && grep -q "fix: .* --reconcile" "$SPLIT_ERR"; then
  pass "post-apply rescan -> drift WARN + fix hints stay on stderr, stdout clean"
else
  fail "post-apply rescan -> drift WARN on stderr only (rc=$RC, stdout=$(<"$SPLIT_OUT"), stderr=$(<"$SPLIT_ERR"))"
fi

# --- MOA review-gate regressions --------------------------------------------
# Req8 (defect 1): a `rev-parse` shim writing a benign warning to stderr,
# exiting 0, and printing `true` on stdout must NOT trip the cleanliness gate.
# Req9: one `--force` test per refusal cause -> override WARN on STDOUT,
# no WARN line on stderr.
MOA_FIX="fixture_moa.sh"
MOA_SHIM_DIR="$TMP/moa-git-shim"
mkdir -p "$MOA_SHIM_DIR"
MOA_OUT="$TMP/moa-stdout.log"
MOA_ERR="$TMP/moa-stderr.log"

moa_repo_reset() {
  git -C "$REPO_ROOT" reset -q --hard
  git -C "$REPO_ROOT" clean -qfd
}

# Clean committed repo side + drifted deployed side + jobs referencing only MOA_FIX.
moa_setup_drift() {
  moa_repo_reset
  printf '%s\n' '#!/usr/bin/env bash' 'echo moa-repo' > "$REPO/$MOA_FIX"
  git -C "$REPO_ROOT" add -A
  git_commit moa-baseline >/dev/null 2>&1 || true
  moa_repo_reset
  printf '%s\n' '#!/usr/bin/env bash' 'echo moa-deployed' > "$HERMES_SCRIPTS/$MOA_FIX"
  write_jobs "[{\"script\": \"$MOA_FIX\"}]"
}

# Run checker with MOA_SHIM_DIR prepended to PATH; split streams; sets RC.
moa_run_shim() {
  set +e
  PATH="$MOA_SHIM_DIR:$PATH" \
  HERMES_SCRIPTS_DIR="$HERMES_SCRIPTS" \
  HERMES_CRON_JOBS="$CRON_DIR/jobs.json" \
  REPO_SCRIPTS_DIR="$REPO" \
    "$CHECKER" "$@" >"$MOA_OUT" 2>"$MOA_ERR"
  RC=$?
  set -e
}

# --- Req8: benign rev-parse stderr warning (rc 0, stdout true) -> no gate ---
moa_setup_drift
cat > "$MOA_SHIM_DIR/git" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = "-C" ] && [ "\${3:-}" = "rev-parse" ]; then
  echo "warning: simulated benign git warning on rev-parse" >&2
  echo "true"
  exit 0
fi
exec "$REAL_GIT" "\$@"
EOF
chmod +x "$MOA_SHIM_DIR/git"
moa_run_shim --quiet --reconcile --toward=repo --apply
if [ "$RC" -eq 0 ] \
    && ! grep -q "REFUSED" "$MOA_OUT" \
    && ! grep -q "WARN" "$MOA_OUT" \
    && ! grep -qE '^WARN.*force' "$MOA_ERR" \
    && grep -q "^APPLIED: cp " "$MOA_OUT" \
    && cmp -s "$REPO/$MOA_FIX" "$HERMES_SCRIPTS/$MOA_FIX"; then
  pass "rev-parse stderr warning (rc 0, stdout true) -> no refusal, no WARN, apply proceeds"
else
  fail "rev-parse stderr warning (rc 0, stdout true) -> no refusal, no WARN, apply proceeds (rc=$RC, stdout=$(<"$MOA_OUT"), stderr=$(<"$MOA_ERR"))"
fi

# --- Req9a: rev-parse-failed + --force -> override WARN stdout, no WARN stderr
moa_setup_drift
cat > "$MOA_SHIM_DIR/git" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = "-C" ] && [ "\${3:-}" = "rev-parse" ]; then
  echo "fatal: simulated rev-parse failure" >&2
  exit 128
fi
exec "$REAL_GIT" "\$@"
EOF
chmod +x "$MOA_SHIM_DIR/git"
moa_run_shim --quiet --reconcile --toward=repo --apply --force
if [ "$RC" -eq 0 ] \
    && grep -qE '^WARN.*force' "$MOA_OUT" \
    && ! grep -qE '^WARN.*force' "$MOA_ERR" \
    && ! grep -q 'WARN.*force' "$MOA_ERR" \
    && grep -q "^APPLIED: cp " "$MOA_OUT"; then
  pass "rev-parse-failed + --force -> override WARN on stdout (not stderr) + applied"
else
  fail "rev-parse-failed + --force -> override WARN on stdout (not stderr) + applied (rc=$RC, stdout=$(<"$MOA_OUT"), stderr=$(<"$MOA_ERR"))"
fi

# --- Req9b: status-failed + --force -> override WARN stdout, no WARN stderr --
moa_setup_drift
cat > "$MOA_SHIM_DIR/git" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = "-C" ] && [ "\${3:-}" = "status" ]; then
  echo "fatal: simulated git status failure" >&2
  exit 128
fi
exec "$REAL_GIT" "\$@"
EOF
chmod +x "$MOA_SHIM_DIR/git"
moa_run_shim --quiet --reconcile --toward=repo --apply --force
if [ "$RC" -eq 0 ] \
    && grep -qE '^WARN.*force' "$MOA_OUT" \
    && ! grep -qE '^WARN.*force' "$MOA_ERR" \
    && ! grep -q 'WARN.*force' "$MOA_ERR" \
    && grep -q "^APPLIED: cp " "$MOA_OUT"; then
  pass "status-failed + --force -> override WARN on stdout (not stderr) + applied"
else
  fail "status-failed + --force -> override WARN on stdout (not stderr) + applied (rc=$RC, stdout=$(<"$MOA_OUT"), stderr=$(<"$MOA_ERR"))"
fi

# --- Req9c: dirty-worktree + --force -> override WARN stdout, no WARN stderr -
moa_setup_drift
rm -f "$MOA_SHIM_DIR/git"
printf 'dirty\n' > "$REPO/moa_dirty_marker.txt"
moa_run_shim --quiet --reconcile --toward=repo --apply --force
if [ "$RC" -eq 0 ] \
    && grep -qE '^WARN.*force' "$MOA_OUT" \
    && ! grep -qE '^WARN.*force' "$MOA_ERR" \
    && ! grep -q 'WARN.*force' "$MOA_ERR" \
    && grep -q "^APPLIED: cp " "$MOA_OUT"; then
  pass "dirty-worktree + --force -> override WARN on stdout (not stderr) + applied"
else
  fail "dirty-worktree + --force -> override WARN on stdout (not stderr) + applied (rc=$RC, stdout=$(<"$MOA_OUT"), stderr=$(<"$MOA_ERR"))"
fi
rm -f "$REPO/moa_dirty_marker.txt"

echo
echo "$PASSED passed, $FAILURES failed"
[ "$FAILURES" -eq 0 ]
