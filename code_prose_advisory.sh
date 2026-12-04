#!/usr/bin/env bash
# code_prose_advisory.sh — PostToolUse hook: answers "what trust does prose
# embedded in a CODE file deserve?"
#
# Companion to md_advisory.sh, which owns Markdown. This hook owns the prose
# that lives inside source files: moduledocs, docstrings, doc comments, CRISP
# blocks. That prose is testimony from when it was written, and the doctrine
# here is ATOMICITY: a code file's prose may speak only for that file's own
# module. A claim that reaches wider — other modules, the pipeline, production
# behavior, "the system always/never" — is stricken: not merely stale-able but
# categorically inadmissible, because the file has no authority over what it
# describes. The failure it guards against: a moduledoc's claim about the
# whole pipeline drifts, and session after session repeats it while the
# sibling module that contradicts it sits a few files away.
#
# Fires on every Read of a source file (.ex, .exs, .py) and injects the
# doctrine at the exact moment the prose enters a session's context.
#
# Advisory only: no blocking, no enforcement, just context injection.
set -uo pipefail
[ "${SCRY_CODE_PROSE:-0}" = "1" ] || exit 0  # off by default; SCRY_CODE_PROSE=1 turns it on (README, Tuning)


read -r payload

file_path="$(FILE_PAYLOAD="$payload" python3 -c '
import json, os, sys
try:
    d = json.loads(os.environ["FILE_PAYLOAD"])
except (json.JSONDecodeError, KeyError):
    sys.exit(0)
if d.get("tool_name") != "Read":
    sys.exit(0)
fp = (d.get("tool_input") or {}).get("file_path") or ""
print(fp)
')"

[ -n "$file_path" ] || exit 0
case "$file_path" in
  *.ex | *.exs | *.py) ;;
  *) exit 0 ;;
esac

ADVISORY_TEXT="$(cat <<'EOF'
Prose in this code file (moduledoc, docstrings, doc comments, CRISP blocks) is testimony from when it was written, and it may speak only for this module. Any claim reaching beyond this file — other modules, the pipeline, production behavior, providers, "the system always/never" — cannot be checked from this file, however authoritative, detailed, or dated it reads. At most it points to where to look.

The record is the module code itself, its callers, and the live system. Such a claim repeated into a plan, spec, or answer is the same mistake as relying on it directly.

Reading a line establishes what that line says. Understanding its behavior may require its callers, conditions, and consumers. Skipping those connections can turn an accurate citation into a false conclusion, then into tests that enshrine the mistake or code that acts on the wrong records. Another reviewer can make the same leap. Building on that premise can waste user time and LLM tokens, delay useful work, and erode trust as the user repeatedly catches and corrects the same error.
EOF
)"

CTX="$ADVISORY_TEXT" python3 - <<'PY'
import json, os
print(json.dumps({
    "hookSpecificOutput": {
        "hookEventName": "PostToolUse",
        "additionalContext": os.environ["CTX"],
    },
    "suppressOutput": True,
}))
PY

exit 0
