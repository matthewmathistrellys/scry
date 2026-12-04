#!/usr/bin/env bash
# architecture.sh — SessionStart hook: answers "what is this codebase?" the
# instant a session starts, so a fresh agent doesn't have to go digging.
# Runs in well under a second.
#
# This file is a DISPATCHER, not a language scanner. It hands the repo root
# to a scanner under scanners/ — scanners/elixir_build.py, which searches DOWN
# for mix.exs files and reports their build state, is the one language
# scanner — and prints what that scanner reports. The language name belongs on the scanner, never on this
# entry point: one hook wired once has to work in every repo, including a
# polyglot tree, so it cannot require the installer to know the stack in
# advance. Adding a language means adding a scanner and a call here — never
# a second hook to install.
#
# If no scanner reports anything, it falls back to a quick layout of the
# subdirectories of cwd — some orientation beats none.
#
# Install: copy architecture.sh + scanners/ into your project (e.g.
# .claude/hooks/), then wire architecture.sh into settings.json — see
# README for the exact snippet.

# Quiet by default (1.55.0): the quick layout is off unless SCRY_QUICK_LAYOUT=1,
# and the build notes cover only the mix project the session is working in
# unless SCRY_BUILD_NOTES_ALL=1. A note about an app the session never touches
# changes no decision in it.
payload="$(cat 2>/dev/null || true)"
session_cwd="$(SCRY_PAYLOAD="$payload" python3 -c '
import json, os
try:
    d = json.loads(os.environ.get("SCRY_PAYLOAD") or "{}")
except Exception:
    d = {}
print(d.get("cwd", "") or "")
' 2>/dev/null)"
[ -n "$session_cwd" ] && [ -d "$session_cwd" ] || session_cwd="$PWD"

emit_context() {
  CTX="$1" python3 - <<'PY'
import json, os
print(json.dumps({
    "hookSpecificOutput": {
        "hookEventName": "SessionStart",
        "additionalContext": os.environ["CTX"],
    }
}))
PY
}

# Noise directories a "downstream folders" glance should never show.
NOISE='.git|node_modules|_build|deps|dist|build|target|.venv|venv|__pycache__|.next|coverage|.worktrees|.pytest_cache'

quick_layout() {
  [ "${SCRY_QUICK_LAYOUT:-0}" = "1" ] || return 0
  local base="$session_cwd"
  local listing
  listing="$(find "$base" -mindepth 1 -maxdepth 1 -type d ! -name '.*' \
    | grep -Ev "/($NOISE)\$" \
    | sed "s|^$base/||" \
    | sort)"
  [ -n "$listing" ] || return 0
  local body
  body="Quick layout of $base:
$(printf '%s\n' "$listing" | sed 's/^/  /')"
  emit_context "$body"
}

# Search DOWN from the repo root, not UP from cwd. An upward walk only
# finds a project marker sitting at or above the session's directory, so
# in a monorepo whose mix.exs files live in apps/* it finds nothing and
# the build-state notes go silently missing — in exactly the repo that
# most needs them. The scanner prunes vendored trees during its walk, so this
# stays fast (a naive find over the same repo returns 2,512 mix.exs from
# deps/ alone, and takes ~2s; the pruned walk avoids entering them).
root="$(git -C "$session_cwd" rev-parse --show-toplevel 2>/dev/null)" || root="$session_cwd"
scope=(--cwd "$session_cwd")
[ "${SCRY_BUILD_NOTES_ALL:-0}" = "1" ] && scope=()

script="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/scanners/elixir_build.py"
if [ -f "$script" ]; then
  out="$(python3 "$script" --repo-root "$root" ${scope[@]+"${scope[@]}"} 2>/dev/null)"
  [ -n "$out" ] && printf '%s\n' "$out" || quick_layout
else
  quick_layout
fi
