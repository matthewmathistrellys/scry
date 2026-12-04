#!/usr/bin/env bash
# health.sh — SessionStart hook: git/worktree dev-environment health report.
#
# Reports primary worktree health unconditionally, plus the session's own
# worktree health when it differs from the primary (branch staleness, base
# drift, unpushed commits, already-merged status). Fetches remote state for
# comparison without moving local branches or changing checked-out files.
#
# Sections, in order: primary worktree, deploy drift (only when
# SCRY_HEALTH_URL is configured), session worktree, someone else pushing to
# this session's branch, a worktree hygiene sweep (missing directories,
# stale/merged branches, quietly abandoned branches), and open PRs with CI
# status. Each section's own comment says when it speaks.
#
# Emits its findings via `additionalContext` so a fresh agent session sees
# the repo's actual state up front, every session, not just when something's
# wrong. Terminal-only systemMessage output is easy to miss across many
# sessions; additionalContext reaches the model directly, which is the point.
set -uo pipefail

# Quiet by default (1.55.0). Always said, when true: the session is in the
# primary worktree, local main is behind or ahead of origin/main, the fetch
# failed, someone else pushed to this branch, and deploy drift once configured.
# SCRY_HEALTH_WORKTREES=1 adds the branch, stash, orphan-file and
# linked-worktree detail and the worktree sweep; SCRY_HEALTH_PRS=1 adds open
# PRs, CI and the merge queue.
SHOW_WORKTREES="${SCRY_HEALTH_WORKTREES:-0}"
SHOW_PRS="${SCRY_HEALTH_PRS:-0}"

emit() { # $1 = systemMessage (user-visible, optional), $2 = additionalContext (model-visible)
  MSG="$1" CTX="$2" python3 - <<'PY'
import json, os
out = {}
if os.environ["MSG"]:
    out["systemMessage"] = os.environ["MSG"]
if os.environ["CTX"]:
    out["hookSpecificOutput"] = {
        "hookEventName": "SessionStart",
        "additionalContext": os.environ["CTX"],
    }
print(json.dumps(out))
PY
}

# Read session cwd from the SessionStart JSON payload (same as fleet.sh).
payload="$(cat 2>/dev/null || true)"
session_cwd="$(SCRY_PAYLOAD="$payload" python3 -c '
import json, os
try:
    d = json.loads(os.environ.get("SCRY_PAYLOAD") or "{}")
except Exception:
    d = {}
print(d.get("cwd", "") or os.getcwd())
' 2>/dev/null)"
[ -n "$session_cwd" ] || session_cwd="$PWD"

common="$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || exit 0
main_wt="${common%/.git}"
[ -d "$main_wt" ] || exit 0
g() { git -C "$main_wt" "$@"; }

# The worktree this session is actually sitting in — may differ from the primary.
session_wt="$(git -C "$session_cwd" rev-parse --show-toplevel 2>/dev/null || echo "$session_cwd")"
in_primary=0
[ "$session_wt" = "$main_wt" ] && in_primary=1

now_epoch="$(date +%s)"

offline=0
g fetch origin main --quiet 2>/dev/null || offline=1

# Is this ref's content already in origin/main?
#
# Ancestor check first (cheap); patch-id equivalence second, so a squash or
# rebase merge — which rewrites SHAs and hides from --merged and from
# --is-ancestor alike — is still recognised as merged.
#
# Both the primary-worktree check and the worktree sweep below ask this same
# question, and for a while they answered it differently: the sweep used the
# ancestor test alone. That fails safe — it can never call an unmerged branch
# merged — but a squash-merged branch failed the test, fell through to the age
# check, and was reported as "UNMERGED ... may hold real work". Finished work
# accumulating in a bucket labelled possibly-precious is how the list that
# matters becomes the list you skim. One verdict, one implementation.
content_is_in_main() {
  local ref="$1" mb tr syn
  [ "$offline" -eq 0 ] || return 1
  [ "$(g rev-list --count "origin/main..$ref" 2>/dev/null || echo 1)" = "0" ] && return 0
  mb="$(g merge-base origin/main "$ref" 2>/dev/null)"
  tr="$(g rev-parse "$ref^{tree}" 2>/dev/null)"
  [ -n "$mb" ] && [ -n "$tr" ] || return 1
  syn="$(GIT_AUTHOR_NAME=scry GIT_AUTHOR_EMAIL=scry@local \
         GIT_COMMITTER_NAME=scry GIT_COMMITTER_EMAIL=scry@local \
         GIT_AUTHOR_DATE=2000-01-01T00:00:00 GIT_COMMITTER_DATE=2000-01-01T00:00:00 \
         g commit-tree "$tr" -p "$mb" -m _ 2>/dev/null)"
  [ -n "$syn" ] || return 1
  g cherry origin/main "$syn" 2>/dev/null | head -1 | grep -q '^-'
}

# What would a checkout, reset, or clean in $1 (a worktree path) actually
# destroy? Only files that exist in no commit on any ref are truly
# unrecoverable, so that is what this counts — a normal untracked or modified
# file already has the plain count reported alongside it and isn't special.
# Bounded by a wall-clock budget: the per-file history walk is slowest for
# exactly the files we care about, and a session hook that hangs is worse
# than one that reports partial results — so it says how far it got.
#
# Shared by the primary-worktree check and the session-worktree check below:
# the risk is identical in either location, and an untracked file with no
# history anywhere is exactly as unrecoverable in a linked worktree as in the
# primary one — the 2026-08-10 incident's stranded brief lived in a linked
# worktree, not the primary, which the original primary-only version of this
# check would have missed entirely.
stash_exposure() {
  # A stash is the orphan file's sibling: work that exists on no branch, in no
  # commit, and in no worktree listing. `git status` is clean with a stash
  # sitting there, so every other signal in this file reports "nothing to see"
  # while real work waits in a stack nobody looks at. Worktree removal and
  # branch cleanup do not touch it, so it does not get destroyed -- it gets
  # FORGOTTEN, which is the failure mode here. Reported with its age, because
  # a stash from this morning is a pause and a stash from March is a leak.
  #
  # The stack is also REPOSITORY-WIDE, not per-worktree — one pile shared by
  # the primary checkout and every linked worktree, and `git stash pop` takes
  # the newest entry regardless of which worktree, branch, or session pushed
  # it. An earlier version of this message said "N stash entries here", which
  # implies locality the stack does not have; that false mental model applied
  # a concurrent session's WIP into an unrelated worktree with merge conflicts
  # on 2026-08-25 (trellys-app, 11 active agents). With multiple worktrees the
  # message states the sharing mechanics so the reader can project the race.
  local wt="$1" count oldest wt_count shared
  count="$(git -C "$wt" stash list 2>/dev/null | wc -l | tr -d ' ')"
  [ "${count:-0}" -gt 0 ] || return 0
  oldest="$(git -C "$wt" log -g --format=%cr stash@{$((count - 1))} -1 2>/dev/null)"
  [ -n "$oldest" ] && oldest=" (oldest: $oldest)"
  wt_count="$(git -C "$wt" worktree list 2>/dev/null | wc -l | tr -d ' ')"
  shared=""
  if [ "${wt_count:-1}" -gt 1 ]; then
    shared=" The stash stack is repository-wide: all $wt_count worktrees push to and pop from this ONE pile, and \`git stash pop\` applies the newest entry regardless of which worktree, branch, or session created it — a pop in any worktree can apply another session's stashed work into that tree with conflicts, and another session's pop can take work stashed from this one. An entry this session did not push moments ago may not be this session's work."
  fi
  echo "- $count stash entr$([ "$count" -eq 1 ] && echo y || echo ies) in this repository$oldest — work that exists on no branch and in no commit, and that a clean \`git status\` will never mention.$shared Inspect before assuming this tree is empty and before any pop: git -C $wt stash list"
}

orphan_file_exposure() {
  local wt="$1" cands total deadline checked orphans f scope
  cands="$( { git -C "$wt" diff --cached --name-only --diff-filter=A 2>/dev/null
              git -C "$wt" ls-files --others --exclude-standard 2>/dev/null; } | sort -u)"
  total="$(printf '%s' "$cands" | grep -c . )"
  [ "$total" -gt 0 ] || return 0
  deadline=$(( $(date +%s) + 3 ))
  checked=0; orphans=0
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    [ "$(date +%s)" -ge "$deadline" ] && break
    checked=$(( checked + 1 ))
    [ -z "$(git -C "$wt" log --all --max-count=1 --format=%h -- "$f" 2>/dev/null)" ] && orphans=$(( orphans + 1 ))
  done <<EOF
$cands
EOF
  [ "$orphans" -gt 0 ] || return 0
  scope="all $total"; [ "$checked" -lt "$total" ] && scope="$checked of $total (time budget)"
  echo "- EXPOSURE: $orphans file(s) here exist in NO commit on ANY branch — checked $scope. A checkout, reset or clean in this worktree destroys them permanently. Inspect before moving: git -C $wt status --porcelain"
}

branch="$(g symbolic-ref --quiet --short HEAD || echo '(detached)')"
modified="$(g status --porcelain | grep -cv '^??')"
untracked="$(g status --porcelain | grep -c '^??')"

lines=()

if [ "$in_primary" -eq 1 ]; then
  lines+=("- This session is in the primary worktree ($main_wt), the checkout every session shares: its uncommitted changes and branch switches are seen by every other session here.")
fi

if [ "$SHOW_WORKTREES" != "1" ]; then
  :
elif [ "$branch" = "main" ]; then
  lines+=("- On main. Modified: $modified, untracked: $untracked.")
  stash_line="$(stash_exposure "$main_wt")"
  [ -n "$stash_line" ] && lines+=("$stash_line")
else
  lines+=("- WARNING: on branch '$branch', not main. The primary worktree should stay on main as the stable reference for the repo. Modified: $modified, untracked: $untracked.")
  stash_line="$(stash_exposure "$main_wt")"
  [ -n "$stash_line" ] && lines+=("$stash_line")

  # ── Why this warning carries its receipts ────────────────────────────────
  # The bare warning above is not enough on its own. On one project it was
  # correct and identical at every session start for 15 days while the
  # condition got worse; being told "you're not on main" reads the same on day
  # 1 as on day 15, so nothing ever forced the issue. What actually makes it
  # undeniable is the cost — how long it has been true, whether the branch was
  # already merged (making the work pointless as well as stranded), and how
  # much of what is sitting here exists nowhere in git. Those are facts, not
  # policy, which is the only kind of pressure this hook should apply.

  # How long parked here — the most recent checkout onto this branch.
  since="$(g reflog show --date=unix HEAD 2>/dev/null \
           | grep -m1 -F "to $branch" | sed -n 's/^[^@]*@{\([0-9]\{1,\}\)}.*/\1/p')"
  if [ -n "$since" ]; then
    days=$(( ( now_epoch - since ) / 86400 ))
    [ "$days" -ge 1 ] && lines+=("- Parked on '$branch' for $days day(s). This warning has been repeating, unchanged, that whole time.")
  fi

  # Already merged? Then nothing here is pending — it is purely stranded.
  if content_is_in_main HEAD; then
    lines+=("- This branch's content is ALREADY IN origin/main. Nothing here is pending review — the worktree is simply stranded on finished work.")
  fi

  exp="$(orphan_file_exposure "$main_wt")"
  [ -n "$exp" ] && lines+=("$exp")
fi

if [ "$offline" -eq 1 ]; then
  lines+=("- Could not fetch origin (offline?), so how far local main is from origin/main was not checked this session.")
else
  # Compare local main vs origin/main (the live/canonical tip) unconditionally —
  # this is a ref comparison, independent of what's actually checked out, so it
  # must run even when the primary worktree is sitting on some other branch.
  behind="$(g rev-list --count main..origin/main 2>/dev/null || echo 0)"
  ahead="$(g rev-list --count origin/main..main 2>/dev/null || echo 0)"
  if [ "$ahead" -gt 0 ]; then
    lines+=("- Local main has $ahead commit(s) NOT on origin — possibly stranded work needing a PR: git -C $main_wt log --oneline origin/main..main")
  elif [ "$behind" -gt 0 ]; then
    # This line used to end at the number, and the number changed nothing. On
    # 2026-09-09 it was correct and ignored: a checkout 427 commits / 14 days
    # behind was read by subagents as if it were the repo, and they reported a
    # 5-stage pipeline that has 6 — the sixth stage's files were simply not on
    # disk, and absence read as non-existence. A count is a fact; what makes it
    # act is the consequence plus the command that reads around it.
    #
    # The second sentence is the part that was missing entirely. This warning
    # reaches THIS session and stops: SessionStart output does not propagate to
    # a spawned subagent, so a dispatch brief that does not repeat the rule
    # sends an agent into the stale tree with no idea it is stale.
    # main_drift_advisory.sh now covers that on SubagentStart, but a brief that
    # names a path still has to carry the rule itself for every other reader.
    behind_days=0
    main_ct="$(g log -1 --format=%ct main 2>/dev/null || echo 0)"
    origin_ct="$(g log -1 --format=%ct origin/main 2>/dev/null || echo 0)"
    if [ "$origin_ct" -gt "$main_ct" ] && [ "$main_ct" -gt 0 ]; then
      behind_days=$(( ( origin_ct - main_ct ) / 86400 ))
    fi
    lines+=("- Local main is $behind commit(s) / $behind_days day(s) behind origin/main, so a tree built from it lacks what landed since and a search that finds nothing there proves little; \`git -C $main_wt show origin/main:<path>\` and \`git -C $main_wt grep <pattern> origin/main\` read the tip.")
    [ "$SHOW_WORKTREES" = "1" ] && lines+=("- Subagents do NOT inherit this warning — SessionStart context reaches this session only. A dispatch brief that hands an agent a path in this repo carries the rule only if it says so: read origin/main, not the working tree.")
  fi

fi

# ── Deploy drift ────────────────────────────────────────────────────────────
# Merged is not deployed. Everything above compares git refs to other git refs
# and never asks what production is actually running, so work can sit merged and
# live-less indefinitely with nothing to notice it. On 2026-07-18 four PRs sat
# undeployed for about eight hours while work continued on top of them.
#
# Once configured, this block never stays silent: offline, unreachable, or an
# unparseable response all get said out loud. A check that quietly reports
# nothing teaches you it looked and found nothing wrong, which is worse than no
# check at all.
#
# The one thing it does NOT do is nag a repo that has no deploy at all. An
# unconfigured repo used to get "Deploy state UNKNOWN" every single session --
# but scry itself is a plugin, threadtask is a service, and only one of those
# has anything listening to ask. An unactionable warning that repeats forever
# is the wallpaper this tool exists to avoid, and it trains you to skim the
# lines next to it that DO matter (Matt, 2026-08-22). Configure the URL and the
# check speaks; leave it unset and it stays out of the way.
#
# Config is optional so Scry stays drop-in for any repo. Put this in the
# project's .claude/scry.env (parsed as plain KEY=VALUE, never sourced, so a
# config file can't execute anything):
#
#     SCRY_HEALTH_URL=https://your-app.example.com/health
#     SCRY_HEALTH_SHA_FIELD=git_sha        # optional, this is the default
#
# Only works where the running app exposes its own commit. If a project doesn't,
# the honest fix is to add that to its health endpoint rather than guess here.
scry_env="$main_wt/.claude/scry.env"
health_url="${SCRY_HEALTH_URL:-}"
sha_field="${SCRY_HEALTH_SHA_FIELD:-git_sha}"

if [ -z "$health_url" ] && [ -f "$scry_env" ]; then
  health_url="$(grep -E '^[[:space:]]*SCRY_HEALTH_URL=' "$scry_env" 2>/dev/null | tail -1 | cut -d= -f2- | tr -d '"'"'"'[:space:]')"
  cfg_field="$(grep -E '^[[:space:]]*SCRY_HEALTH_SHA_FIELD=' "$scry_env" 2>/dev/null | tail -1 | cut -d= -f2- | tr -d '"'"'"'[:space:]')"
  [ -n "$cfg_field" ] && sha_field="$cfg_field"
fi

if [ -z "$health_url" ]; then
  : # No deploy surface configured — say nothing. See the note above.
elif [ "$offline" -eq 1 ]; then
  lines+=("- Deploy state UNKNOWN: could not reach origin, so there is nothing trustworthy to compare production against.")
else
  deployed_sha="$(curl -sf --max-time 3 "$health_url" 2>/dev/null \
    | SHA_FIELD="$sha_field" python3 -c 'import json,os,sys
try:
    print(json.load(sys.stdin).get(os.environ["SHA_FIELD"], ""))
except Exception:
    print("")' 2>/dev/null)"

  if [ -z "$deployed_sha" ]; then
    lines+=("- Deploy state UNKNOWN: $health_url did not answer within 3s, or returned no '$sha_field'. Production may be behind and this session cannot tell.")
  elif ! g cat-file -e "${deployed_sha}^{commit}" 2>/dev/null; then
    lines+=("- Deploy state UNKNOWN: production reports commit $deployed_sha, which this repo does not have. Fetch, or check the URL points at the right app.")
  else
    undeployed="$(g rev-list --count "${deployed_sha}..origin/main" 2>/dev/null || echo 0)"
    if [ "$undeployed" -gt 0 ]; then
      lines+=("- PRODUCTION IS $undeployed COMMIT(S) BEHIND origin/main. Merged work is not live. Say this plainly before starting: git -C $main_wt log --oneline ${deployed_sha}..origin/main")
    else
      lines+=("- Production is up to date with origin/main ($(g rev-parse --short "$deployed_sha")).")
    fi
  fi
fi

# ── Session worktree health ────────────────────────────────────────────────
# When the session is in a linked worktree (not the primary), report the
# branch's relationship to the world: is it merged, stale, unpushed, or
# drifting behind main? These are the facts that govern the session's first
# decision and that no session can currently see without digging.
if [ "$in_primary" -eq 0 ] && [ "$SHOW_WORKTREES" = "1" ]; then
  sw_branch="$(git -C "$session_wt" symbolic-ref --quiet --short HEAD 2>/dev/null || echo '(detached)')"
  sw_modified="$(git -C "$session_wt" status --porcelain 2>/dev/null | grep -cv '^??')"
  sw_untracked="$(git -C "$session_wt" status --porcelain 2>/dev/null | grep -c '^??')"

  lines+=("This session's worktree: $session_wt")
  lines+=("- THIS SESSION IS LOCKED TO THIS WORKTREE — Claude Code confines a session to whatever worktree it started in, so it cannot directly create or enter another one, and plain cd or git -C into another worktree's path is refused too (same guard, regardless of which tool created that worktree). The one way out is ExitWorktree, which returns the session to the primary worktree and unlocks it — the conversation is preserved, nothing is lost. Run that first if asked to start unrelated new work; do not try to work around the lock.")

  # Sibling of the lock warning above: a session that starts inside a linked
  # worktree arms worktree shell isolation for itself AND for every subagent
  # it spawns. That isolation refuses cross-worktree git operations and
  # refuses compound shell commands outright as "too complex to verify" — so
  # an orchestration session sitting here cannot dispatch parallel builders
  # to sibling worktrees and have them commit. This cost a full evening on
  # 2026-08-14 (trellys-app signup-portal build) before it was diagnosed.
  # Solo work in a linked worktree is fine; orchestrating from one is not.
  lines+=("- THIS SESSION IS INSIDE A LINKED WORKTREE — fine for solo work in this tree, but do NOT orchestrate from here: subagents inherit this session's worktree isolation (cross-worktree git refused, compound commands refused, sibling-worktree builders cannot commit; 2026-08-14 incident). Orchestrate from a normal directory and give agents their own worktrees via Agent(..., isolation: worktree). If this session becomes an orchestrator, ExitWorktree first.")
  lines+=("- Branch: $sw_branch. Modified: $sw_modified, untracked: $sw_untracked.")
  sw_stash="$(stash_exposure "$session_wt")"
  [ -n "$sw_stash" ] && lines+=("$sw_stash")

  exp="$(orphan_file_exposure "$session_wt")"
  [ -n "$exp" ] && lines+=("$exp")

  if [ "$sw_branch" != "(detached)" ] && [ "$offline" -eq 0 ]; then
    # Already merged?
    if content_is_in_main "refs/heads/$sw_branch"; then
      lines+=("- This branch's content is ALREADY IN origin/main. This worktree is stranded on finished work.")
    else
      # Base drift — how far has main moved since this branch diverged?
      mb="$(g merge-base origin/main "refs/heads/$sw_branch" 2>/dev/null || true)"
      if [ -n "$mb" ]; then
        drift="$(g rev-list --count "${mb}..origin/main" 2>/dev/null || echo 0)"
        [ "$drift" -gt 0 ] && lines+=("- origin/main is $drift commit(s) ahead of this branch's fork point — base has drifted.")
      fi
    fi

    # Unpushed commits — work that exists only on this disk.
    has_remote="$(g config --get "branch.${sw_branch}.remote" 2>/dev/null || true)"
    if [ -n "$has_remote" ]; then
      unpushed="$(g rev-list --count "${has_remote}/${sw_branch}..refs/heads/${sw_branch}" 2>/dev/null || echo 0)"
      [ "$unpushed" -gt 0 ] && lines+=("- $unpushed commit(s) not pushed to any remote — only on this disk.")
    else
      local_only="$(g rev-list --count "origin/main..refs/heads/${sw_branch}" 2>/dev/null || echo 0)"
      [ "$local_only" -gt 0 ] && lines+=("- No remote tracking branch. $local_only commit(s) exist only on this disk.")
    fi

    # Branch age — how long since the last commit?
    sw_last_epoch="$(g log -1 --format=%ct "refs/heads/$sw_branch" 2>/dev/null || echo "$now_epoch")"
    sw_age_days=$(( ( now_epoch - sw_last_epoch ) / 86400 ))
    [ "$sw_age_days" -ge 3 ] && lines+=("- Last commit on this branch: $sw_age_days days ago.")
  fi
fi

# ── Someone else pushed to the branch this session is on ───────────────────
# Above, this hook reports commits that exist only on this disk. The reverse
# is the one that actually costs time: commits that exist only on the REMOTE,
# pushed to this very branch by another session while this checkout holds an
# older HEAD. On 2026-09-11 four commits landed on a shared branch that way.
# The session holding the stale tree did not find out until an edit failed to
# apply against text that had already changed — and it was one --force from
# overwriting work it had never read. Nothing in a session start said a word.
#
# This runs for the primary checkout as well as a linked worktree: the branch
# block above is gated on being in a worktree, so a session sitting in the
# primary on a feature branch — the 2026-09-11 case exactly — got none of it.
#
# It fetches this branch first, and reports nothing if that fetch fails. The
# fetch at the top of this script is `origin main` only, so a feature branch's
# remote-tracking ref can be arbitrarily stale, and a count taken against a
# stale ref reports "nobody else pushed" with total confidence — the one
# answer that would put a session straight back into the collision.
cur_branch="$(git -C "$session_wt" symbolic-ref --quiet --short HEAD 2>/dev/null || true)"
# On main the behind-origin line above already says this, in other words.
if [ -n "$cur_branch" ] && [ "$cur_branch" != "main" ]; then
  cur_remote="$(git -C "$session_wt" config --get "branch.${cur_branch}.remote" 2>/dev/null || true)"
  if [ -n "$cur_remote" ] && ! git -C "$session_wt" fetch "$cur_remote" "$cur_branch" --quiet 2>/dev/null; then
    cur_remote=""
  fi
  if [ -n "$cur_remote" ]; then
    incoming="$(git -C "$session_wt" rev-list --count "HEAD..${cur_remote}/${cur_branch}" 2>/dev/null || echo 0)"
    if [ "$incoming" -gt 0 ]; then
      last_who="$(git -C "$session_wt" log -1 --format='%an, %ar' "${cur_remote}/${cur_branch}" 2>/dev/null || echo 'unknown')"
      lines+=("- Someone else pushed to this branch: ${cur_remote}/${cur_branch} is $incoming commit(s) ahead of this checkout (newest by $last_who), so an edit made against the files here can fail to apply or revert what landed; \`git -C $session_wt log HEAD..${cur_remote}/${cur_branch}\` lists them.")
    fi
  fi
fi

# ── Worktree hygiene sweep (SCRY_HEALTH_WORKTREES=1) ───────────────────────
if [ "$SHOW_WORKTREES" = "1" ]; then
# Parse `git worktree list --porcelain` into parallel path/branch arrays.
wt_path=()
wt_branch=()
current_path=""
while IFS= read -r wline; do
  case "$wline" in
    "worktree "*) current_path="${wline#worktree }" ;;
    "branch refs/heads/"*)
      wt_path+=("$current_path")
      wt_branch+=("${wline#branch refs/heads/}")
      ;;
    "detached")
      wt_path+=("$current_path")
      wt_branch+=("")
      ;;
  esac
done < <(g worktree list --porcelain 2>/dev/null)

# Abandoned = not merged into main AND last commit older than this many days —
# a branch nobody merged, pushed, or touched again. The riskiest state, since
# it looks like it might still matter but nothing is actually watching it.
ABANDONED_DAYS=3
ABANDONED_SECONDS=$((ABANDONED_DAYS * 86400))

total=${#wt_path[@]}
missing=0
missing_list=()
detached=0
detached_list=()
stale=0
stale_list=()
abandoned=0
abandoned_list=()

i=0
while [ "$i" -lt "$total" ]; do
  wt="${wt_path[$i]}"
  br="${wt_branch[$i]}"
  i=$((i+1))
  [ "$wt" = "$main_wt" ] && continue
  if [ ! -d "$wt" ]; then
    missing=$((missing+1))
    missing_list+=("$wt")
    continue
  fi
  if [ -z "$br" ]; then
    detached=$((detached+1))
    detached_list+=("$wt")
    continue
  fi
  [ "$br" = "main" ] && continue
  if content_is_in_main "refs/heads/$br"; then
    stale=$((stale+1))
    stale_list+=("$br")
    continue
  fi
  # Not merged — check whether it's just quietly aging instead of active.
  last_commit_epoch="$(git -C "$main_wt" log -1 --format=%ct "refs/heads/$br" 2>/dev/null || echo "$now_epoch")"
  age_seconds=$((now_epoch - last_commit_epoch))
  if [ "$age_seconds" -gt "$ABANDONED_SECONDS" ]; then
    age_days=$((age_seconds / 86400))
    abandoned=$((abandoned+1))
    abandoned_list+=("$br ($age_days d, $wt)")
  fi
done

other=$((total - 1))
lines+=("Worktrees: $total total ($other besides primary).")
if [ "$detached" -gt 0 ]; then
  sample="$(printf '%s, ' "${detached_list[@]:0:6}")"
  lines+=("- $detached in detached HEAD (not on a named branch): ${sample%, }")
fi
if [ "$missing" -gt 0 ]; then
  sample="$(printf '%s, ' "${missing_list[@]:0:6}")"
  lines+=("- $missing worktree(s) point at a missing directory (git worktree prune would clean the list): ${sample%, }")
fi
if [ "$stale" -gt 0 ]; then
  sample=""
  si=0
  for b in "${stale_list[@]}"; do
    [ "$si" -ge 6 ] && { sample="$sample, ..."; break; }
    [ -n "$sample" ] && sample="$sample, "
    sample="$sample$b"
    si=$((si+1))
  done
  lines+=("- $stale worktree(s) already fully merged into origin/main and safe to remove (git worktree remove): $sample")
fi
if [ "$abandoned" -gt 0 ]; then
  sample=""
  si=0
  for b in "${abandoned_list[@]}"; do
    [ "$si" -ge 6 ] && { sample="$sample, ..."; break; }
    [ -n "$sample" ] && sample="$sample, "
    sample="$sample$b"
    si=$((si+1))
  done
  lines+=("- $abandoned worktree(s) UNMERGED but untouched for over $ABANDONED_DAYS days — likely abandoned, needs a human look (not auto-removable, may hold real work): $sample")
fi
fi

# ── Open PRs, merge queue, and CI status ───────────────────────────────────
# Queries open PRs (and, on GitHub, merge-queue state) with zero config.
# Fails open: if gh isn't installed or not authenticated, this block is
# silently skipped. When reviewed PRs sit unqueued, a PR was knocked out of
# the merge queue, a check failed after passing on the run before, or the
# merge queue has been idle over SCRY_MERGE_QUEUE_IDLE_MINUTES (default 60)
# while reviewed PRs wait, those alerts are placed at the very top of the
# SessionStart health report so no session can miss them.
urgent_pr_lines=()
if [ "$SHOW_PRS" = "1" ] && command -v gh >/dev/null 2>&1; then
  repo_url="$(g remote get-url origin 2>/dev/null || true)"
  pr_json="$(gh pr list --repo "$repo_url" \
    --state open \
    --json number,headRefName,statusCheckRollup,reviewDecision,title,isDraft,autoMergeRequest,mergeStateStatus,updatedAt \
    2>/dev/null || true)"
  if [ -n "$pr_json" ] && [ "$pr_json" != "[]" ]; then
    mq_json=""
    slug="$(printf '%s' "$repo_url" | sed -n 's#.*github\.com[:/]\([^/[:space:]]\{1,\}/[^/.[:space:]]\{1,\}\)\(\.git\)\{0,1\}$#\1#p')"
    if [ -n "$slug" ]; then
      owner="${slug%/*}"
      rname="${slug#*/}"
      mq_json="$(gh api graphql -F owner="$owner" -F name="$rname" -f query='
        query($owner: String!, $name: String!) {
          repository(owner: $owner, name: $name) {
            mergeQueue { entries(first: 20) { totalCount } }
            merged: pullRequests(states: MERGED, last: 1, orderBy: {field: UPDATED_AT, direction: DESC}) {
              nodes { mergedAt }
            }
            open: pullRequests(states: OPEN, first: 50) {
              nodes {
                number
                mergeQueueEntry { state position enqueuedAt }
                timelineItems(last: 5, itemTypes: [REMOVED_FROM_MERGE_QUEUE_EVENT]) {
                  nodes { ... on RemovedFromMergeQueueEvent { createdAt reason } }
                }
              }
            }
          }
        }' 2>/dev/null || true)"
    fi
    # Determine the session's branch for marking
    if [ "$in_primary" -eq 0 ]; then
      mark_branch="$(git -C "$session_wt" symbolic-ref --quiet --short HEAD 2>/dev/null || true)"
    else
      mark_branch="$branch"
    fi
    pr_out="$(MARK_BRANCH="$mark_branch" NOW_EPOCH="$now_epoch" IDLE_MIN="${SCRY_MERGE_QUEUE_IDLE_MINUTES:-60}" PR_DATA="$pr_json" MQ_DATA="$mq_json" python3 - <<'PRPY' 2>/dev/null
import datetime, json, os, sys

try:
    prs = json.loads(os.environ.get("PR_DATA", "[]"))
except Exception:
    sys.exit(0)
if not isinstance(prs, list) or not prs:
    sys.exit(0)

now_epoch = int(os.environ.get("NOW_EPOCH") or 0)
try:
    idle_min = int(os.environ.get("IDLE_MIN") or 60)
except ValueError:
    idle_min = 60

def parse_iso(ts):
    if not ts or not isinstance(ts, str):
        return 0
    try:
        return int(datetime.datetime.fromisoformat(ts.replace("Z", "+00:00")).timestamp())
    except Exception:
        return 0

def fmt_age(seconds):
    if seconds <= 0:
        return ""
    mins = seconds // 60
    if mins < 60:
        return f"{mins}m"
    hrs = mins // 60
    if hrs < 48:
        return f"{hrs}h"
    return f"{hrs // 24}d"

mq_by_num = {}
queue_total = 0
last_merged_ts = 0
try:
    mq_raw = json.loads(os.environ.get("MQ_DATA") or "{}")
    if isinstance(mq_raw, dict):
        repo_node = (mq_raw.get("data") or {}).get("repository") or {}
        if isinstance(repo_node.get("mergeQueue"), dict):
            queue_total = ((repo_node["mergeQueue"].get("entries") or {}).get("totalCount")) or 0
        merged_nodes = ((repo_node.get("merged") or {}).get("nodes")) or []
        if merged_nodes and isinstance(merged_nodes[0], dict):
            last_merged_ts = parse_iso(merged_nodes[0].get("mergedAt"))
        for node in ((repo_node.get("open") or {}).get("nodes")) or []:
            if isinstance(node, dict) and "number" in node:
                mq_by_num[node["number"]] = node
except Exception:
    pass

mark = os.environ.get("MARK_BRANCH", "")
out = []
urgent = []
waiting_reviewed = []

pass_conclusions = {"SUCCESS", "NEUTRAL", "SKIPPED"}
failure_conclusions = {"FAILURE", "TIMED_OUT", "ACTION_REQUIRED", "STARTUP_FAILURE"}
interrupted_conclusions = {"CANCELLED", "STALE"}
pending_statuses = {"QUEUED", "IN_PROGRESS", "PENDING", "WAITING", "REQUESTED"}

def verdict(check):
    if "state" in check:  # GraphQL StatusContext, not CheckRun
        state = check.get("state")
        if state == "SUCCESS":
            return "pass"
        if state in {"FAILURE", "ERROR"}:
            return "fail"
        if state in {"PENDING", "EXPECTED"}:
            return "pending"
        return "unknown"

    status = check.get("status")
    if status in pending_statuses:
        return "pending"
    if status != "COMPLETED":
        return "unknown"
    conclusion = check.get("conclusion")
    if conclusion in pass_conclusions:
        return "pass"
    if conclusion in failure_conclusions:
        return "fail"
    if conclusion in interrupted_conclusions:
        return "interrupted"
    return "unknown"

for pr in sorted(prs, key=lambda p: p.get("number", 0)):
    n = pr.get("number", "?")
    branch = pr.get("headRefName", "")
    draft = pr.get("isDraft", False)
    raw_checks = pr.get("statusCheckRollup") or []
    review = pr.get("reviewDecision", "")
    flaky_names = []
    review_check_passed = False

    if not raw_checks:
        ci = "no CI"
    else:
        # The gh statusCheckRollup payload can retain an older cancelled
        # or failed Actions run beside its successful rerun, or a failed
        # merge-queue run beside the earlier passing run. Group by logical
        # check identity to find both the latest attempt and any check that
        # failed on its latest run after passing on the run before.
        by_identity = {}
        latest_checks = {}
        undeduplicated_checks = []
        for index, check in enumerate(raw_checks):
            if "state" in check:
                context = check.get("context")
                identity = ("status", context) if context else None
            else:
                workflow = check.get("workflowName")
                name = check.get("name")
                identity = ("check", workflow, name) if workflow and name else None
            started = check.get("startedAt") or check.get("completedAt")
            if not identity or not started:
                undeduplicated_checks.append(check)
                continue
            candidate = (started, index, check)
            by_identity.setdefault(identity, []).append(candidate)
            if candidate[:2] > latest_checks.get(identity, ("", -1))[:2]:
                latest_checks[identity] = candidate

        for identity, runs in by_identity.items():
            ordered = sorted(runs, key=lambda r: r[:2])
            completed = [r for r in ordered if verdict(r[2]) in ("pass", "fail")]
            if len(completed) >= 2 and verdict(completed[-2][2]) == "pass" and verdict(completed[-1][2]) == "fail":
                label = identity[-1]
                if label not in flaky_names:
                    flaky_names.append(label)

        checks = undeduplicated_checks + [item[2] for item in latest_checks.values()]
        for c in checks:
            cname = f"{c.get('workflowName', '')} {c.get('name', '')} {c.get('context', '')}".lower()
            if "review" in cname and verdict(c) == "pass":
                review_check_passed = True

        total = len(checks)
        verdicts = [verdict(check) for check in checks]
        passed = verdicts.count("pass")
        failed = verdicts.count("fail")
        interrupted = verdicts.count("interrupted")
        unknown = verdicts.count("unknown")
        pending = verdicts.count("pending")
        if failed:
            ci = f"CI failing ({failed}/{total})"
        elif interrupted:
            ci = f"CI interrupted ({interrupted}/{total})"
        elif unknown:
            ci = "CI unknown"
        elif pending:
            ci = f"CI pending ({pending}/{total})"
        elif passed == total:
            ci = "CI green"
        else:
            ci = "CI unknown"

    mq_node = mq_by_num.get(n, {})
    mq_entry = pr.get("mergeQueueEntry") if "mergeQueueEntry" in pr else mq_node.get("mergeQueueEntry")
    if mq_entry:
        queue_total = max(queue_total, 1)
    removed = pr.get("removedFromQueue")
    if removed is None:
        tl = ((mq_node.get("timelineItems") or {}).get("nodes")) or []
        removed = tl[-1] if tl else None

    auto_merge = pr.get("autoMergeRequest")
    updated_ts = parse_iso(pr.get("updatedAt"))
    wait_secs = (now_epoch - updated_ts) if (now_epoch and updated_ts and now_epoch > updated_ts) else 0
    wait_age = fmt_age(wait_secs)

    passed_review = (not draft) and (
        review == "APPROVED"
        or (review not in ("CHANGES_REQUESTED", "REVIEW_REQUIRED") and review_check_passed)
    )

    queue_tag = ""
    if mq_entry:
        pos = mq_entry.get("position")
        queue_tag = f", in merge queue{f' (#{pos})' if pos is not None else ''}"
    elif not draft:
        if removed:
            reason = removed.get("reason") or "removed"
            ev_ts = parse_iso(removed.get("createdAt"))
            ev_age = fmt_age(now_epoch - ev_ts) if (now_epoch and ev_ts and now_epoch > ev_ts) else wait_age
            age_note = f" {ev_age} ago" if ev_age else ""
            if ci == "CI green" or flaky_names:
                flaky_detail = f" (flaky check: {', '.join(flaky_names)})" if flaky_names else " while branch CI is green (flaky queue test or conflict with recent main)"
                urgent.append(
                    f"- PR #{n} ({branch}) was KNOCKED OUT OF THE MERGE QUEUE{age_note} ({reason}){flaky_detail} "
                    f"— needs re-queue (`gh pr merge {n} --auto`) or inspection if already retried on this commit."
                )
            else:
                urgent.append(
                    f"- PR #{n} ({branch}) was KNOCKED OUT OF THE MERGE QUEUE{age_note} ({reason}, {ci}) "
                    f"— needs failing check fixed or re-queued (`gh pr merge {n} --auto`)."
                )
            queue_tag = f", KNOCKED OUT OF QUEUE ({reason})"
            if passed_review and ci == "CI green":
                waiting_reviewed.append((n, wait_secs or (now_epoch - ev_ts if now_epoch and ev_ts else 0)))
        elif flaky_names:
            urgent.append(
                f"- PR #{n} ({branch}): check {', '.join(flaky_names)} FAILED on the latest run after PASSING on the run before (flaky test) "
                f"— needs rerun or re-queue (`gh pr merge {n} --auto`)."
            )
            queue_tag = f", flaky fail ({', '.join(flaky_names)})"
        elif passed_review and ci == "CI green" and not auto_merge:
            w_str = f" (waiting {wait_age})" if wait_age else ""
            urgent.append(
                f"- PR #{n} ({branch}) passed review and CI{w_str} but is NOT in the merge queue and not auto-merging "
                f"— needs queueing (`gh pr merge {n} --auto`)."
            )
            queue_tag = ", UNQUEUED"
            waiting_reviewed.append((n, wait_secs))

    rv = {"APPROVED": "approved", "CHANGES_REQUESTED": "changes requested",
          "REVIEW_REQUIRED": "needs review"}.get(review, "review passed" if review_check_passed else "no reviews")
    tag = "draft, " if draft else ""
    me = " <- this session" if branch == mark else ""
    out.append(f"  #{n} {branch} -- {tag}{ci}, {rv}{queue_tag}{me}")

if waiting_reviewed and queue_total == 0:
    max_wait = max(w for _, w in waiting_reviewed)
    idle_secs = max_wait
    if last_merged_ts and now_epoch > last_merged_ts:
        idle_secs = min(max_wait, now_epoch - last_merged_ts) if max_wait else (now_epoch - last_merged_ts)
    if idle_secs >= idle_min * 60:
        nums = ", ".join(f"#{num}" for num, _ in waiting_reviewed)
        urgent.insert(
            0,
            f"- MERGE QUEUE IDLE FOR {fmt_age(idle_secs)} while {len(waiting_reviewed)} reviewed PR(s) wait ({nums}) "
            f"— nothing has entered or merged through the queue."
        )

for u in urgent:
    print("URGENT:" + u)
print(f"Open PRs: {len(prs)}")
for line in out:
    print(line)
PRPY
)"
    if [ -n "$pr_out" ]; then
      while IFS= read -r pl; do
        case "$pl" in
          URGENT:*) urgent_pr_lines+=("${pl#URGENT:}") ;;
          *) lines+=("$pl") ;;
        esac
      done <<< "$pr_out"
    fi
  fi
fi

if [ "$SHOW_WORKTREES" = "1" ] || [ "$SHOW_PRS" = "1" ]; then
  lines=("Primary worktree: $main_wt" "${lines[@]}")
fi

if [ "${#urgent_pr_lines[@]}" -gt 0 ]; then
  top_block=("REVIEWED PRs / MERGE QUEUE ATTENTION NEEDED:" "${urgent_pr_lines[@]}" "")
  lines=("${top_block[@]}" "${lines[@]}")
fi

[ "${#lines[@]}" -gt 0 ] || exit 0

if [ "$SHOW_WORKTREES" != "1" ] && [ "$SHOW_PRS" != "1" ]; then
  emit "" "Repo health (SessionStart):
$(printf '%s\n' "${lines[@]}")"
  exit 0
fi

ctx="Dev environment health (SessionStart):
$(printf '%s\n' "${lines[@]}")

The user does not see these lines. What is flagged above reaches them only if the session says it, and work begun without it is built on top of it. Flags of this kind: reviewed PRs sitting unqueued or knocked out of the merge queue, merge queue idle while reviewed PRs wait, flaky queue test failures, session in the primary worktree, session inside a linked worktree (do not orchestrate from it), primary not on main, deploy drift, session worktree stranded/drifted/unpushed, stale or abandoned worktrees, and failing CI on open PRs."

emit "" "$ctx"
exit 0
