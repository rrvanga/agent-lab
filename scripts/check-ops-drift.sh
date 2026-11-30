#!/usr/bin/env bash
# Ops-script drift checker: reconcile cron-referenced scripts between the repo
# canonical copies (scripts/) and the deployed HERMES scripts dir.
#
# Plain runs are read-only — safe to run at any time. Each referenced script is
# reported once: OK (present & identical in both places), ERROR (missing from
# the repo or HERMES side; exit 1), WARN (contents differ; exit 3), or INFO
# (repo-only / local-only files, informational).
# Stream contract: stdout carries only OK / INFO / PLAN / APPLIED / REFUSED /
# WARN (--force override) lines. Content-drift WARN lines and their
# `fix:` hints go to stderr, as do all ERROR lines and refusal details.
# Exit codes: 0 = clean; 1 = at least one hard ERROR (which masks drift); 2 =
# jobs.json missing, unreadable, or unparseable; 3 = content drift; 64 = usage
# error.
# Reconcile mode: --reconcile --toward=repo|deployed [--apply] plans changes by
# default and applies only content-drifted files when --apply is specified. A
# reconcile with an ERROR exits 1; jobs.json errors still exit 2. PLAN: and
# APPLIED: lines are always printed, even under --quiet.
# `--toward=repo --apply` fails closed (exit 1, no files copied) if the git
# worktree containing $REPO_RESOLVED is dirty or its cleanliness cannot be
# verified; `--force` downgrades these to a WARN and continues. Refusal causes:
# rev-parse-failed / git-unavailable / not-a-work-tree, status-failed (git
# status exited non-zero), status-incomplete (git status exited 0 but wrote to
# stderr, so cleanliness is unverifiable), dirty-worktree, and validation. On a
# hard refusal, stdout emits one `REFUSED: <cause> — see stderr` line (always
# printed, never gated by --quiet) and stderr carries the full `ERROR: ...`.
# The cleanliness check covers $REPO_RESOLVED only (normally scripts/), via
# `git status --porcelain -- .`: uncommitted edits elsewhere in the repo are
# ignored, while any untracked file inside scripts/ counts as dirty.
# --quiet suppresses OK/INFO lines; content-drift WARNs and ERROR lines are
# still printed (on stderr), as are --force override WARNs (on stdout).
# Deps: bash, coreutils, diffutils (cmp), python3 (jobs.json parsing only; no jq required)
set -u

TMP_DST=""
GIT_ERR_TMP=""
RESCAN_OUT_TMP=""
RESCAN_ERR_TMP=""
cleanup_tmp() {
  if [ -n "$TMP_DST" ]; then
    rm -f "$TMP_DST"
  fi
  if [ -n "$GIT_ERR_TMP" ]; then
    rm -f "$GIT_ERR_TMP"
  fi
  if [ -n "$RESCAN_OUT_TMP" ]; then
    rm -f "$RESCAN_OUT_TMP"
  fi
  if [ -n "$RESCAN_ERR_TMP" ]; then
    rm -f "$RESCAN_ERR_TMP"
  fi
}
trap cleanup_tmp EXIT
trap 'cleanup_tmp; exit 130' INT
trap 'cleanup_tmp; exit 143' TERM
trap 'cleanup_tmp; exit 129' HUP

REPO_SCRIPTS="${REPO_SCRIPTS_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
HERMES_SCRIPTS="${HERMES_SCRIPTS_DIR:-$HOME/.hermes/scripts}"
CRON_JOBS="${HERMES_CRON_JOBS:-$HOME/.hermes/cron/jobs.json}"

SELF_SOURCE="${BASH_SOURCE[0]-$0}"
case "$SELF_SOURCE" in
  */*) ;;
  *) SELF_SOURCE="$(command -v "$SELF_SOURCE" 2>/dev/null || printf '%s' "$0")" ;;
esac
SELF_PATH="$(cd "$(dirname "$SELF_SOURCE")" 2>/dev/null && pwd -P)/$(basename "$SELF_SOURCE")" || SELF_PATH="$0"

QUIET=0
RECONCILE=0
APPLY=0
FORCE=0
TOWARD=""

usage() {
  cat <<'EOF'
Usage: check-ops-drift.sh [--quiet] [--help]
       check-ops-drift.sh --reconcile --toward=repo|deployed [--apply] [--force]

Options:
  --quiet            suppress OK/INFO output (WARN/ERROR are still printed;
                     PLAN:/APPLIED: and REFUSED: are always printed, even with --quiet)
  --force            allow --toward=repo --apply when the repo worktree is dirty
                     or its cleanliness cannot be verified (including a
                     status-incomplete check: git status exited 0 but wrote a
                     warning to stderr, so cleanliness is unverifiable)

Cleanliness check scope: only $REPO_RESOLVED (normally scripts/) is checked
(`git status --porcelain -- .`). Uncommitted edits elsewhere in the repo are
ignored; any untracked file inside that directory counts as dirty.

Refusal causes (fail-closed --toward=repo --apply):
  rev-parse-failed | git-unavailable | not-a-work-tree | status-failed |
  status-incomplete | dirty-worktree | validation

Stdout contract: stdout carries only OK / INFO / PLAN / APPLIED / REFUSED /
WARN (--force override) lines. Content-drift WARN lines and their
`fix:` hints go to stderr, as do all ERROR lines and refusal details. On
refusal, stdout prints exactly one short `REFUSED: <cause> — see stderr` line
(never gated by --quiet); stderr carries the full ERROR detail.

When run from the deployed copy, set REPO_SCRIPTS_DIR=/path/to/agent-lab/scripts.

Exit codes:
  0   clean: no findings
  1   at least one hard ERROR (masks content drift; reconcile also fails)
  2   jobs.json missing, unreadable, or unparseable
  3   content drift present
  64  usage error

Examples:
  check-ops-drift.sh
  check-ops-drift.sh --reconcile --toward=deployed --apply
EOF
}

for arg in "$@"; do
  if [ "$arg" = "--help" ]; then
    usage
    exit 0
  fi
done

for arg in "$@"; do
  case "$arg" in
    --quiet) QUIET=1 ;;
    --reconcile) RECONCILE=1 ;;
    --apply) APPLY=1 ;;
    --force) FORCE=1 ;;
    --toward=repo) TOWARD=repo ;;
    --toward=deployed) TOWARD=deployed ;;
    *) echo "Usage: check-ops-drift.sh [--quiet] [--help] or --reconcile --toward=repo|deployed [--apply]" >&2; exit 64 ;;
  esac
done

if [ "$APPLY" -eq 1 ] && [ "$RECONCILE" -ne 1 ]; then
  echo "Usage: check-ops-drift.sh [--quiet] [--help] or --reconcile --toward=repo|deployed [--apply]" >&2
  exit 64
fi
if [ "$RECONCILE" -eq 1 ] && [ -z "$TOWARD" ]; then
  echo "Usage: check-ops-drift.sh [--quiet] [--help] or --reconcile --toward=repo|deployed [--apply]" >&2
  exit 64
fi
if [ "$RECONCILE" -ne 1 ] && [ -n "$TOWARD" ]; then
  echo "Usage: check-ops-drift.sh [--quiet] [--help] or --reconcile --toward=repo|deployed [--apply]" >&2
  exit 64
fi
if [ "$FORCE" -eq 1 ] && \
   { [ "$RECONCILE" -ne 1 ] || [ "$APPLY" -ne 1 ] || [ "$TOWARD" != "repo" ]; }; then
  echo "Usage: check-ops-drift.sh [--quiet] [--help] or --reconcile --toward=repo|deployed [--apply]" >&2
  exit 64
fi

if [ -z "$REPO_SCRIPTS" ] || [ -z "$HERMES_SCRIPTS" ] || \
   [ ! -d "$REPO_SCRIPTS" ] || [ ! -d "$HERMES_SCRIPTS" ]; then
  echo "ERROR: script directories must be non-empty existing directories" >&2
  exit 64
fi
REPO_RESOLVED="$(cd "$REPO_SCRIPTS" 2>/dev/null && pwd -P)" || { echo "ERROR: invalid repo scripts directory" >&2; exit 64; }
HERMES_RESOLVED="$(cd "$HERMES_SCRIPTS" 2>/dev/null && pwd -P)" || { echo "ERROR: invalid HERMES scripts directory" >&2; exit 64; }
if [ "$REPO_RESOLVED" = "/" ] || [ "$HERMES_RESOLVED" = "/" ]; then
  echo "ERROR: script directories must not resolve to /" >&2
  exit 64
fi

if [ ! -r "$CRON_JOBS" ]; then
  echo "ERROR: jobs.json not found or unreadable at: $CRON_JOBS" >&2
  exit 2
fi

PY_OUTPUT="$(python3 - "$CRON_JOBS" <<'PYEOF'
import json, sys

try:
    with open(sys.argv[1], encoding="utf-8") as fh:
        data = json.load(fh)
except Exception as exc:
    sys.stderr.write(f"ERROR: could not parse jobs.json ({sys.argv[1]}): {exc}\n")
    sys.exit(2)

names = set()

def walk(node):
    if isinstance(node, dict):
        for key, value in node.items():
            if key == "script" and isinstance(value, str):
                names.add(value)
            else:
                walk(value)
    elif isinstance(node, list):
        for item in node:
            walk(item)

walk(data)
print("\n".join(sorted(names)))
PYEOF
)"
PY_RC=$?

if [ "$PY_RC" -ne 0 ]; then
  exit 2
fi

CRON_SCRIPTS=()
if [ -n "$PY_OUTPUT" ]; then
  mapfile -t CRON_SCRIPTS <<< "$PY_OUTPUT"
fi

RC=0
DRIFT_COUNT=0
DRIFT_FILES=()
if [ "${#CRON_SCRIPTS[@]}" -gt 0 ]; then
  for S in "${CRON_SCRIPTS[@]:-}"; do
    if ! [[ "$S" =~ ^[A-Za-z0-9._-]+$ ]] || [[ "$S" = .* ]] || [[ "$S" = */* ]]; then
      echo "ERROR: unsafe script name '$S' in $CRON_JOBS" >&2
      RC=1
      continue
    fi
    REPO_FILE="$REPO_SCRIPTS/$S"
    HERMES_FILE="$HERMES_SCRIPTS/$S"
    if [ -f "$REPO_FILE" ] && [ -f "$HERMES_FILE" ]; then
      cmp -s "$REPO_FILE" "$HERMES_FILE"
      CMP_RC=$?
      if [ "$CMP_RC" -eq 0 ]; then
        if [ "$QUIET" -eq 0 ]; then
          echo "OK: $S"
        fi
      elif [ "$CMP_RC" -ge 2 ]; then
        echo "ERROR: cannot compare $REPO_FILE and $HERMES_FILE (cmp exit $CMP_RC)" >&2
        RC=1
      else
        echo "WARN: $S content differs (one side edited; reconcile via repo then re-deploy)" >&2
        echo "      fix: $SELF_PATH --reconcile --toward=repo --apply     # deployed copy -> repo" >&2
        echo "      fix: $SELF_PATH --reconcile --toward=deployed --apply # repo -> deployed" >&2
        DRIFT_FILES+=("$S")
        DRIFT_COUNT=$((DRIFT_COUNT + 1))
      fi
    else
      if [ ! -f "$REPO_FILE" ]; then
        echo "ERROR: $S missing from repo scripts dir" >&2
        RC=1
      fi
      if [ ! -f "$HERMES_FILE" ]; then
        echo "ERROR: $S missing from HERMES scripts dir" >&2
        RC=1
      fi
    fi
  done
fi

if [ "$QUIET" -ne 1 ]; then
  for f in "$REPO_SCRIPTS"/*; do
    [ -f "$f" ] || continue
    name="$(basename "$f")"
    if [ ! -e "$HERMES_SCRIPTS/$name" ]; then
      echo "INFO: repo-only: $name"
    fi
  done
  for f in "$HERMES_SCRIPTS"/*; do
    [ -f "$f" ] || continue
    name="$(basename "$f")"
    if [ ! -e "$REPO_SCRIPTS/$name" ]; then
      echo "INFO: local-only: $name"
    fi
  done
fi

if [ "$RECONCILE" -eq 1 ]; then
  if [ "$RC" -ne 0 ]; then
    exit 1
  fi
  if [ "$DRIFT_COUNT" -eq 0 ]; then
    if [ "$QUIET" -ne 1 ]; then
      echo "INFO: no content drift; nothing to reconcile"
    fi
    exit 0
  fi
  if [ "$TOWARD" = "repo" ] && [ "$APPLY" -eq 1 ]; then
    # Git-probe temp, created once up front and reused for the later `git
    # status` probe (2>"$GIT_ERR_TMP" truncates it); removed by the EXIT trap.
    GIT_ERR_TMP="$(mktemp)" || { echo "ERROR: cannot create temp file" >&2; exit 1; }
    # Capture stdout only: a benign warning on stderr with rc 0 must not be
    # mistaken for part of the answer. Cause is decided from rc + stdout alone;
    # stderr is kept separate for detail and echoed as `git: <line>`.
    GIT_CHECK="$(git -C "$REPO_RESOLVED" rev-parse --is-inside-work-tree 2>"$GIT_ERR_TMP")"
    GIT_RC=$?
    GIT_ERR_FIRST="$(head -n 1 "$GIT_ERR_TMP")"
    GIT_ERR_ALL="$(<"$GIT_ERR_TMP")"
    # Echo git's own words so the failure is diagnosable.
    while IFS= read -r git_err_line; do
      printf 'git: %s\n' "$git_err_line" >&2
    done < "$GIT_ERR_TMP"
    if [ "$GIT_RC" -ne 0 ] || [ "$GIT_CHECK" != "true" ]; then
      if [ "$GIT_RC" -eq 127 ]; then
        GIT_CAUSE="git-unavailable"
        GIT_DETAIL="${GIT_ERR_FIRST:-no output from git}"
        REFUSED_CAUSE="git-unavailable"
      elif [ "$GIT_RC" -eq 0 ]; then
        GIT_CAUSE="not a git work tree"
        GIT_DETAIL="${GIT_ERR_FIRST:-git reported not a work tree}"
        REFUSED_CAUSE="not-a-work-tree"
      elif [[ "$GIT_ERR_ALL" == *"not a git repository"* ]]; then
        GIT_CAUSE="not a git work tree"
        GIT_DETAIL="${GIT_ERR_FIRST:-git reported not a work tree}"
        REFUSED_CAUSE="not-a-work-tree"
      else
        GIT_CAUSE="git rev-parse failed"
        GIT_DETAIL="${GIT_ERR_FIRST:-no output from git}"
        REFUSED_CAUSE="rev-parse-failed"
      fi
      if [ "$FORCE" -eq 1 ]; then
        echo "WARN: cannot verify repo worktree cleanliness ($GIT_CAUSE): $REPO_RESOLVED: $GIT_DETAIL (continuing because --force was given)"
      else
        echo "ERROR: cannot verify repo worktree cleanliness ($GIT_CAUSE): $REPO_RESOLVED: $GIT_DETAIL" >&2
        echo "REFUSED: $REFUSED_CAUSE — see stderr"
        exit 1
      fi
    else
      # Capture stdout only: git warnings on stderr (rc 0) must not be mistaken
      # for dirty files. Keep stderr separate for accurate failure reporting.
      GIT_STATUS="$(git -C "$REPO_RESOLVED" status --porcelain -- . 2>"$GIT_ERR_TMP")"
      GIT_RC=$?
      if [ "$GIT_RC" -ne 0 ]; then
        # Echo git's own words so the failure is diagnosable.
        while IFS= read -r git_err_line; do
          printf 'git: %s\n' "$git_err_line" >&2
        done < "$GIT_ERR_TMP"
        GIT_ERR_FIRST="$(head -n 1 "$GIT_ERR_TMP")"
        GIT_DETAIL="${GIT_ERR_FIRST:-no output from git}"
        if [ "$FORCE" -eq 1 ]; then
          echo "WARN: cannot verify repo worktree cleanliness (git status failed): $REPO_RESOLVED: $GIT_DETAIL (continuing because --force was given)"
        else
          echo "ERROR: cannot verify repo worktree cleanliness (git status failed): $REPO_RESOLVED: $GIT_DETAIL" >&2
          echo "REFUSED: status-failed — see stderr"
          exit 1
        fi
      elif [ -s "$GIT_ERR_TMP" ]; then
        # rc 0 but git warned (e.g. an unreadable directory): an uncommitted
        # change could be hidden there, so cleanliness is NOT verifiable.
        # Fail closed; --force is the only override.
        while IFS= read -r git_err_line; do
          printf 'git: %s\n' "$git_err_line" >&2
        done < "$GIT_ERR_TMP"
        if [ "$FORCE" -eq 1 ]; then
          echo "WARN: git status incomplete (unverifiable cleanliness) — continuing because --force"
        else
          echo "ERROR: cannot verify repo worktree cleanliness (git status incomplete): $REPO_RESOLVED; commit or stash first, or pass --force" >&2
          echo "REFUSED: status-incomplete — see stderr"
          exit 1
        fi
      elif [ -n "$GIT_STATUS" ]; then
        if [ "$FORCE" -eq 1 ]; then
          echo "WARN: repo worktree is dirty: $REPO_RESOLVED (continuing because --force was given)"
        else
          DIRTY_LINES=()
          while IFS= read -r line; do
            [ -n "$line" ] && DIRTY_LINES+=("$line")
          done <<< "$GIT_STATUS"
          DIRTY_SHOWN=0
          for line in "${DIRTY_LINES[@]}"; do
            if [ "$DIRTY_SHOWN" -ge 10 ]; then
              break
            fi
            echo "       $line" >&2
            DIRTY_SHOWN=$((DIRTY_SHOWN + 1))
          done
          if [ "${#DIRTY_LINES[@]}" -gt 10 ]; then
            echo "       ... $((${#DIRTY_LINES[@]} - 10)) more" >&2
          fi
          echo "ERROR: repo worktree is dirty: $REPO_RESOLVED; commit or stash first, or pass --force" >&2
          echo "REFUSED: dirty-worktree — see stderr"
          exit 1
        fi
      fi
    fi
  fi

  # Validate every pending write before touching anything so a bad entry cannot
  # leave a half-applied pair behind.
  if [ "$APPLY" -eq 1 ]; then
    VALIDATION_ERRORS=0
    for S in "${DRIFT_FILES[@]:-}"; do
      if ! [[ "$S" =~ ^[A-Za-z0-9._-]+$ ]] || [[ "$S" = .* ]] || [[ "$S" = */* ]]; then
        echo "ERROR: unsafe script name '$S' in $CRON_JOBS" >&2
        VALIDATION_ERRORS=$((VALIDATION_ERRORS + 1))
        continue
      fi
      if [ "$TOWARD" = "deployed" ]; then
        SRC="$REPO_SCRIPTS/$S"
        DST="$HERMES_SCRIPTS/$S"
      else
        SRC="$HERMES_SCRIPTS/$S"
        DST="$REPO_SCRIPTS/$S"
      fi
      if [ ! -r "$SRC" ]; then
        echo "ERROR: source not readable: $SRC" >&2
        VALIDATION_ERRORS=$((VALIDATION_ERRORS + 1))
      fi
      if [ -L "$DST" ]; then
        echo "ERROR: refusing to write through symlink $DST" >&2
        VALIDATION_ERRORS=$((VALIDATION_ERRORS + 1))
      elif [ -d "$DST" ]; then
        echo "ERROR: refusing to overwrite existing directory $DST" >&2
        VALIDATION_ERRORS=$((VALIDATION_ERRORS + 1))
      fi
      DST_DIR="$(dirname "$DST")"
      if [ ! -d "$DST_DIR" ]; then
        echo "ERROR: destination directory does not exist: $DST_DIR" >&2
        VALIDATION_ERRORS=$((VALIDATION_ERRORS + 1))
      elif [ ! -w "$DST_DIR" ]; then
        echo "ERROR: destination directory is not writable: $DST_DIR" >&2
        VALIDATION_ERRORS=$((VALIDATION_ERRORS + 1))
      fi
    done
    if [ "$VALIDATION_ERRORS" -ne 0 ]; then
      echo "REFUSED: validation — see stderr"
      exit 1
    fi
    # Pre-create the post-apply rescan capture files before any write so a
    # mktemp failure cannot strand a half-applied state reported as failure;
    # removed by rm -f below and by the EXIT trap.
    RESCAN_OUT_TMP="$(mktemp)" || { echo "ERROR: cannot create temp file" >&2; exit 1; }
    RESCAN_ERR_TMP="$(mktemp)" || { echo "ERROR: cannot create temp file" >&2; exit 1; }
  fi

  for S in "${DRIFT_FILES[@]:-}"; do
    if ! [[ "$S" =~ ^[A-Za-z0-9._-]+$ ]] || [[ "$S" = .* ]] || [[ "$S" = */* ]]; then
      echo "ERROR: unsafe script name '$S' in $CRON_JOBS" >&2
      printf 'REFUSED: validation — see stderr\n'
      exit 1
    fi
    if [ "$TOWARD" = "deployed" ]; then
      SRC="$REPO_SCRIPTS/$S"
      DST="$HERMES_SCRIPTS/$S"
    else
      SRC="$HERMES_SCRIPTS/$S"
      DST="$REPO_SCRIPTS/$S"
    fi
    if [ -L "$DST" ]; then
      echo "ERROR: refusing to write through symlink $DST" >&2
      printf 'REFUSED: validation — see stderr\n'
      exit 1
    elif [ -d "$DST" ]; then
      echo "ERROR: refusing to overwrite existing directory $DST" >&2
      printf 'REFUSED: validation — see stderr\n'
      exit 1
    fi
    if [ "$APPLY" -eq 1 ]; then
      # mktemp in the destination's own directory: no symlink pre-planting, no
      # cross-filesystem rename; mv -f is an atomic rename within one fs. The
      # .tmp. token keeps a hard-killed copy's leftover gitignored.
      TMP_DST="$(mktemp "$DST.tmp.XXXXXX")" || { echo "ERROR: cannot create temp file next to $DST" >&2; exit 1; }
      if ! cp -p "$SRC" "$TMP_DST"; then
        rm -f "$TMP_DST"
        echo "ERROR: failed to copy $SRC -> $DST" >&2
        exit 1
      fi
      # cp -p carries the source mode; keep the live destination's mode instead.
      if [ -e "$DST" ] && ! chmod --reference="$DST" "$TMP_DST"; then
        rm -f "$TMP_DST"
        echo "ERROR: cannot preserve destination mode for $DST; refusing copy $SRC -> $DST" >&2
        exit 1
      fi
      if ! mv -f "$TMP_DST" "$DST"; then
        rm -f "$TMP_DST"
        echo "ERROR: failed to copy $SRC -> $DST" >&2
        exit 1
      fi
      TMP_DST=""
      echo "APPLIED: cp $SRC $DST"
    else
      echo "PLAN: cp $SRC $DST"
    fi
  done
  if [ "$APPLY" -eq 1 ]; then
    RESCAN_ARGS=()
    if [ "$QUIET" -eq 1 ]; then
      RESCAN_ARGS+=(--quiet)
    fi
    # Keep the rescan's streams separate: its stdout is safe to forward to our
    # stdout, but content-drift WARN/fix lines (stderr) must stay on stderr.
    # RESCAN_OUT_TMP/RESCAN_ERR_TMP were pre-created in the validation pre-pass.
    if [ "${#RESCAN_ARGS[@]}" -gt 0 ]; then
      "$SELF_PATH" "${RESCAN_ARGS[@]:-}" >"$RESCAN_OUT_TMP" 2>"$RESCAN_ERR_TMP"
    else
      "$SELF_PATH" >"$RESCAN_OUT_TMP" 2>"$RESCAN_ERR_TMP"
    fi
    RESCAN_RC=$?
    if [ "$RESCAN_RC" -ne 0 ]; then
      cat "$RESCAN_OUT_TMP"
      cat "$RESCAN_ERR_TMP" >&2
    fi
    rm -f "$RESCAN_OUT_TMP" "$RESCAN_ERR_TMP"
    RESCAN_OUT_TMP=""
    RESCAN_ERR_TMP=""
    exit "$RESCAN_RC"
  fi
  exit 0
fi

if [ "$RC" -ne 0 ]; then
  exit 1
elif [ "$DRIFT_COUNT" -gt 0 ]; then
  exit 3
fi
exit 0
