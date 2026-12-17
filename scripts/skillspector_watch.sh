#!/usr/bin/env bash
# skillspector weekly delta watchdog: prints ONLY new findings vs baseline (empty output = silent)
# Exit codes: 0 = clean/no new findings; scanner exit code (1=risk threshold, 2=failure)
# propagated via max(scan_rc, filter_rc); 2 = malformed/unexpected scan JSON.
set -u
BASE="$HOME/.hermes/skillspector-baseline.json"
SCAN_JSON=$(mktemp /tmp/sk_watch.XXXXXX.json)

env -u PYTHONPATH "$HOME/.local/bin/skillspector" scan "$HOME/.hermes/skills" \
  --baseline "$BASE" --no-llm -f json -o "$SCAN_JSON" >/dev/null 2>&1
scan_rc=$?

env -u PYTHONPATH python3 - "$SCAN_JSON" <<'EOF'
import json, sys
try:
    with open(sys.argv[1]) as f:
        d = json.load(f)
except Exception as e:
    print(f"skillspector_watch: cannot parse scan JSON: {e}", file=sys.stderr)
    sys.exit(2)
if not isinstance(d, dict) or not isinstance(d.get('issues'), list):
    print("skillspector_watch: unexpected scan JSON shape (expected object with list 'issues')", file=sys.stderr)
    sys.exit(2)
issues = d['issues']
# Skip non-live trees: retired skills (.archive/) and curator snapshot backups
# are not actionable and caused ~88% alarm noise. Detection itself is untouched.
# Component-wise path matching (not substring): split the file path on '/'
# and skip when a whole path component is .archive or .curator_backups.
def _is_noise(issue):
    loc = issue.get('location', {}) if isinstance(issue, dict) else {}
    loc_file = loc.get('file', '') if isinstance(loc, dict) else ''
    parts = str(loc_file).replace('\\', '/').split('/')
    return bool({'.archive', '.curator_backups'} & set(parts))
issues = [issue for issue in issues
          if isinstance(issue, dict) and not _is_noise(issue)]
if not issues:
    sys.exit(0)
seen = set()
deduped = []
for i in issues:
    loc = i.get('location', {})
    if not isinstance(loc, dict):
        loc = {}
    key = (i.get('id'), loc.get('file'), loc.get('start_line'))
    if key in seen:
        continue
    seen.add(key)
    deduped.append(i)
print(f"skillspector: {len(deduped)} NEW finding(s) vs baseline")
for i in deduped:
    loc = i.get('location', {})
    if not isinstance(loc, dict):
        loc = {}
    print(f"- [{i.get('id')} conf {i.get('confidence', '?')}] {loc.get('file')}:{loc.get('start_line')}")
    print(f"  {str(i.get('finding', ''))[:160]}")
print("Review: env -u PYTHONPATH ~/.local/bin/skillspector scan ~/.hermes/skills")
EOF
filter_rc=$?
rm -f "$SCAN_JSON"
exit $(( scan_rc > filter_rc ? scan_rc : filter_rc ))
