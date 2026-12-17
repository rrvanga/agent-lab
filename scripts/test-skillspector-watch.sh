#!/usr/bin/env bash
# Test harness for scripts/skillspector_watch.sh. Builds a fake home with a
# stub skillspector binary and asserts exit-code propagation and JSON shape
# validation behaviour. Never touches the real $HOME.
# Run from anywhere: bash scripts/test-skillspector-watch.sh
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WATCH="$SCRIPT_DIR/skillspector_watch.sh"

PASSED=0
FAILURES=0

pass() { PASSED=$((PASSED + 1)); echo "PASS: $1"; }
fail() { FAILURES=$((FAILURES + 1)); echo "FAIL: $1"; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

FAKEHOME="$TMP/home"
mkdir -p "$FAKEHOME/.hermes/skills/foo" "$FAKEHOME/.local/bin"
printf '%s\n' '# dummy skill' > "$FAKEHOME/.hermes/skills/foo/SKILL.md"
printf '%s' '{}' > "$FAKEHOME/.hermes/skillspector-baseline.json"

cat > "$FAKEHOME/.local/bin/skillspector" <<'EOS'
#!/usr/bin/env bash
set -u
out=""
prev=""
for arg in "$@"; do
  if [ "$prev" = "-o" ]; then
    out="$arg"
  fi
  prev="$arg"
done
if [ "${SK_STUB_NOWRITE:-}" != "1" ] && [ -n "$out" ]; then
  printf '%s' "${SK_STUB_JSON:-}" > "$out"
fi
exit "${SK_STUB_RC:-0}"
EOS
chmod +x "$FAKEHOME/.local/bin/skillspector"

RC=0
run_watch() {
  HOME="$FAKEHOME" \
  SK_STUB_RC="${SK_STUB_RC:-0}" \
  SK_STUB_JSON="${SK_STUB_JSON:-}" \
  SK_STUB_NOWRITE="${SK_STUB_NOWRITE:-}" \
    bash "$WATCH" >"$TMP/stdout.txt" 2>"$TMP/stderr.txt"
  RC=$?
}

stdout_contains() { grep -qF -- "$1" "$TMP/stdout.txt"; }
stderr_contains() { grep -qF -- "$1" "$TMP/stderr.txt"; }

# --- 1. clean scan -----------------------------------------------------------
SK_STUB_RC=0; SK_STUB_NOWRITE=0; SK_STUB_JSON='{"issues": []}'
run_watch
if [ "$RC" -eq 0 ] && [ ! -s "$TMP/stdout.txt" ] && [ ! -s "$TMP/stderr.txt" ]; then
  pass "clean scan -> rc 0, stdout empty, stderr empty"
else
  fail "clean scan -> rc 0, stdout empty, stderr empty (rc=$RC, out=$(cat "$TMP/stdout.txt"), err=$(cat "$TMP/stderr.txt"))"
fi

# --- 2. findings present -----------------------------------------------------
SK_STUB_RC=0; SK_STUB_NOWRITE=0
SK_STUB_JSON='{"issues": [{"id": "PE2", "confidence": 0.7, "location": {"file": "devops/x/SKILL.md", "start_line": 36}, "finding": "uses sudo"}]}'
run_watch
if [ "$RC" -eq 0 ] \
    && [ "$(head -n 1 "$TMP/stdout.txt")" = "skillspector: 1 NEW finding(s) vs baseline" ] \
    && stdout_contains '- [PE2 conf 0.7] devops/x/SKILL.md:36' \
    && stdout_contains 'uses sudo' \
    && stdout_contains 'Review: env -u PYTHONPATH ~/.local/bin/skillspector scan ~/.hermes/skills'; then
  pass "findings present -> rc 0, header, detail line, Review line"
else
  fail "findings present -> rc 0, header, detail line, Review line (rc=$RC, out=$(cat "$TMP/stdout.txt"), err=$(cat "$TMP/stderr.txt"))"
fi

# --- 3. scan exit code propagated over filter rc 0 ----------------------------
SK_STUB_RC=1; SK_STUB_NOWRITE=0; SK_STUB_JSON='{"issues": []}'
run_watch
if [ "$RC" -eq 1 ] && [ ! -s "$TMP/stdout.txt" ]; then
  pass "scan rc 1 propagated over filter rc 0"
else
  fail "scan rc 1 propagated over filter rc 0 (rc=$RC, out=$(cat "$TMP/stdout.txt"))"
fi

# --- 4. arbitrary scan failure code propagated --------------------------------
SK_STUB_RC=5; SK_STUB_NOWRITE=0; SK_STUB_JSON='{"issues": []}'
run_watch
if [ "$RC" -eq 5 ] && [ ! -s "$TMP/stdout.txt" ]; then
  pass "arbitrary scan rc 5 propagated"
else
  fail "arbitrary scan rc 5 propagated (rc=$RC, out=$(cat "$TMP/stdout.txt"))"
fi

# --- 5. max(scan_rc, filter_rc) when filter fails -----------------------------
SK_STUB_RC=5; SK_STUB_NOWRITE=0; SK_STUB_JSON='{not json'
run_watch
if [ "$RC" -eq 5 ] && [ ! -s "$TMP/stdout.txt" ] && stderr_contains 'cannot parse'; then
  pass "max(scan_rc, filter_rc): scan rc 5 wins over filter rc 2"
else
  fail "max(scan_rc, filter_rc): scan rc 5 wins over filter rc 2 (rc=$RC, out=$(cat "$TMP/stdout.txt"), err=$(cat "$TMP/stderr.txt"))"
fi

# --- 6. missing issues key -----------------------------------------------------
SK_STUB_RC=0; SK_STUB_NOWRITE=0; SK_STUB_JSON='{"skill": "x", "findings": []}'
run_watch
if [ "$RC" -eq 2 ] && [ ! -s "$TMP/stdout.txt" ] && stderr_contains 'unexpected scan JSON shape'; then
  pass "missing issues key -> rc 2, unexpected shape"
else
  fail "missing issues key -> rc 2, unexpected shape (rc=$RC, out=$(cat "$TMP/stdout.txt"), err=$(cat "$TMP/stderr.txt"))"
fi

# --- 7. wrong issues type -------------------------------------------------------
SK_STUB_RC=0; SK_STUB_NOWRITE=0; SK_STUB_JSON='{"issues": "nope"}'
run_watch
if [ "$RC" -eq 2 ] && [ ! -s "$TMP/stdout.txt" ] && stderr_contains 'unexpected'; then
  pass "wrong issues type -> rc 2, unexpected"
else
  fail "wrong issues type -> rc 2, unexpected (rc=$RC, out=$(cat "$TMP/stdout.txt"), err=$(cat "$TMP/stderr.txt"))"
fi

# --- 8. bare list payload -------------------------------------------------------
SK_STUB_RC=0; SK_STUB_NOWRITE=0; SK_STUB_JSON='[]'
run_watch
if [ "$RC" -eq 2 ] && [ ! -s "$TMP/stdout.txt" ] && stderr_contains 'unexpected'; then
  pass "bare list payload -> rc 2, unexpected"
else
  fail "bare list payload -> rc 2, unexpected (rc=$RC, out=$(cat "$TMP/stdout.txt"), err=$(cat "$TMP/stderr.txt"))"
fi

# --- 9. malformed JSON -----------------------------------------------------------
SK_STUB_RC=0; SK_STUB_NOWRITE=0; SK_STUB_JSON='{not json'
run_watch
if [ "$RC" -eq 2 ] && [ ! -s "$TMP/stdout.txt" ] && stderr_contains 'skillspector_watch:' \
    && grep -qE 'parse|JSON' "$TMP/stderr.txt"; then
  pass "malformed JSON -> rc 2, skillspector_watch parse diagnostic"
else
  fail "malformed JSON -> rc 2, skillspector_watch parse diagnostic (rc=$RC, out=$(cat "$TMP/stdout.txt"), err=$(cat "$TMP/stderr.txt"))"
fi

# --- 10. unreadable/missing output file -----------------------------------------
SK_STUB_RC=0; SK_STUB_NOWRITE=1; SK_STUB_JSON='{"issues": []}'
# Ensure the output file the watchdog creates via mktemp does not leak stale
# content: NOWRITE leaves the mktemp-empty file, which is invalid JSON -> rc 2.
# To exercise the true missing-file path as well, the stub not writing at all
# still must fail loud via the parse diagnostic.
run_watch
if [ "$RC" -eq 2 ] && [ ! -s "$TMP/stdout.txt" ] && stderr_contains 'skillspector_watch:'; then
  pass "missing/unreadable output -> rc 2, skillspector_watch diagnostic"
else
  fail "missing/unreadable output -> rc 2, skillspector_watch diagnostic (rc=$RC, out=$(cat "$TMP/stdout.txt"), err=$(cat "$TMP/stderr.txt"))"
fi
SK_STUB_NOWRITE=0

# --- 11a. noise filter: .archive/.curator_backups only --------------------------
SK_STUB_RC=0; SK_STUB_NOWRITE=0
SK_STUB_JSON='{"issues": [{"id": "PE2", "confidence": 0.7, "location": {"file": "autonomous-ai-agents/x/.archive/SKILL.md", "start_line": 1}, "finding": "archived"}, {"id": "PE3", "confidence": 0.6, "location": {"file": ".curator_backups/old/SKILL.md", "start_line": 2}, "finding": "backup"}]}'
run_watch
if [ "$RC" -eq 0 ] && [ ! -s "$TMP/stdout.txt" ]; then
  pass "noise filter: .archive/.curator_backups only -> rc 0, stdout empty"
else
  fail "noise filter: .archive/.curator_backups only -> rc 0, stdout empty (rc=$RC, out=$(cat "$TMP/stdout.txt"), err=$(cat "$TMP/stderr.txt"))"
fi

# --- 11b. noise filter is component-wise, not substring -------------------------
SK_STUB_RC=0; SK_STUB_NOWRITE=0
SK_STUB_JSON='{"issues": [{"id": "PE2", "confidence": 0.7, "location": {"file": "autonomous-ai-agents/x/.archive/SKILL.md", "start_line": 1}, "finding": "archived"}, {"id": "PE4", "confidence": 0.8, "location": {"file": "foo.archive/SKILL.md", "start_line": 9}, "finding": "live finding"}]}'
run_watch
if [ "$RC" -eq 0 ] \
    && stdout_contains 'foo.archive/SKILL.md:9' \
    && [ "$(head -n 1 "$TMP/stdout.txt")" = "skillspector: 1 NEW finding(s) vs baseline" ] \
    && ! stdout_contains '.archive/SKILL.md:1'; then
  pass "noise filter component-wise: foo.archive IS reported, .archive excluded"
else
  fail "noise filter component-wise: foo.archive IS reported, .archive excluded (rc=$RC, out=$(cat "$TMP/stdout.txt"), err=$(cat "$TMP/stderr.txt"))"
fi

# --- 12. dedupe ------------------------------------------------------------------
SK_STUB_RC=0; SK_STUB_NOWRITE=0
SK_STUB_JSON='{"issues": [{"id": "PE2", "confidence": 0.7, "location": {"file": "devops/x/SKILL.md", "start_line": 36}, "finding": "uses sudo"}, {"id": "PE2", "confidence": 0.7, "location": {"file": "devops/x/SKILL.md", "start_line": 36}, "finding": "uses sudo"}, {"id": "PE9", "confidence": 0.9, "location": {"file": "devops/y/SKILL.md", "start_line": 5}, "finding": "other"}]}'
run_watch
detail_count=$(grep -c '^- \[' "$TMP/stdout.txt" || true)
if [ "$RC" -eq 0 ] \
    && [ "$(head -n 1 "$TMP/stdout.txt")" = "skillspector: 2 NEW finding(s) vs baseline" ] \
    && [ "$detail_count" -eq 2 ]; then
  pass "dedupe: duplicate (id,file,start_line) collapsed -> 2 findings, 2 detail blocks"
else
  fail "dedupe: duplicate (id,file,start_line) collapsed -> 2 findings, 2 detail blocks (rc=$RC, count=$detail_count, out=$(cat "$TMP/stdout.txt"), err=$(cat "$TMP/stderr.txt"))"
fi

echo
echo "$PASSED passed, $FAILURES failed"
if [ "$FAILURES" -ne 0 ]; then
  exit 1
fi
exit 0
