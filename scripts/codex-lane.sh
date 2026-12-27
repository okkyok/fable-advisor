#!/usr/bin/env bash
# Run a codex lane inside a disposable git worktree.
#
# Why: `codex exec` runs outside Claude Code's PreToolUse hooks, so no hook can
# police what it writes. Scoping it with `--cd <repo toplevel>` makes the whole
# repository writable, which is how a lane ends up editing files its spec never
# listed. The cleanup for that — `git checkout -- <path>` on the main tree —
# is what destroys a co-resident lane's uncommitted work.
#
# This script removes that failure chain structurally: the lane gets its own
# worktree, so it cannot reach the main tree or another lane's tree, and undoing
# it is `git worktree remove`, never a checkout. Scope violations are contained
# and reported instead of silently landing.
#
# usage: codex-lane.sh --spec <file> --files <f1,f2,...>
#                      [--model gpt-6.1-terra] [--effort low] [--repo <path>] [--timeout 570]
#                      [--route-id <id from fable-route.py route>]
#                      [--verify '<acceptance command>'] [--strict-scope] [--require-verify]
#                      [--engine codex|agy|hermes] [--seed <p1,p2,...>]
#
# Ignored dependencies: a worktree holds only tracked and untracked-but-not-
# ignored files, so node_modules, .venv and vendor/bundle never arrive, and the
# sandbox has no network to install them. Every such directory the main repo has
# (node_modules at any depth) is symlinked into the worktree. The links are never
# part of the lane's diff, scope, gates or apply, and removing the worktree
# unlinks them without touching their targets. Writes go to the main repo's copy,
# so codex and agy cannot write through them (their sandboxes deny the repo); an
# acceptance command that installs packages would. A workspace package resolved
# through a link reads the main tree's source, not the lane's. --seed copies
# other ignored paths the task needs (a data file, a generated config) into the
# worktree, relative to the repo root.
#
# Antigravity failover: when codex is unavailable (the exit-3 cases below) and
# FABLE_AGY_FAILOVER is on, `agy` and `sandbox-exec` are on PATH, the lane runs
# once more with the same spec, scope and --verify on `--engine agy`
# (FABLE_AGY_MODEL at FABLE_AGY_EFFORT: Gemini Helium by default) — the
# unmodified Antigravity CLI in headless mode, which the Antigravity Additional
# Terms §6 permit as a tool/subagent of another harness. It is not Claude, so no
# Claude quota is spent. agy's own --sandbox does not keep writes inside the
# worktree, so the whole agy process runs under sandbox-exec with writes denied
# to $HOME and the repo (worktree, agy's state dirs and temp allowed).
#
# Hermes, the third and last candidate: when agy is unavailable too (or switched
# off, or not installed) and FABLE_HERMES_FAILOVER is on, the lane runs once more
# on `hermes -p $FABLE_HERMES_PROFILE` (hermes-builder, a local model). The profile
# owns model and effort, so the ledger records the profile name and `default`.
# NOT write-sandboxed: `hermes -z` is a client of a shared gateway daemon, and the
# daemon does the writing, so sandbox-exec around the client would contain
# nothing. The lane therefore never passes --yolo, and warns when the main repo
# changed while it ran. If hermes is unavailable too, the lane exits 3.
#
# The other direction: a lane started on `--engine agy` (the router's neon_medium,
# Gemini 4 Neon) whose agy is unavailable runs once more on codex with
# FABLE_CODEX_STRONG_MODEL at FABLE_CODEX_STRONG_EFFORT (sol_medium), and stops
# there. No engine runs twice in one lane.
#
# --files is the lane's expected scope. By default codex may also change a file
# outside it when the objective needs it, provided its final message names the
# file; such paths are applied, unnamed ones are not. --strict-scope (the
# router's `strict_scope: true`) refuses every path outside --files, here and in
# codex-lane-apply.sh.
#
# --verify runs the acceptance command in the worktree after codex exits and
# records pass, fail, not_run (no wall clock left, or killed by it) or
# infra_error (exit 126/127: the command could not run — not the code's fault).
# It runs on exactly what can land: an out-of-scope path that will not be
# applied is first moved aside to <worktree>.excluded/. The applicable files are
# then fingerprinted, so codex-lane-apply.sh can tell a pass that still covers
# what it lands from a stale one. This is the final acceptance run; the
# supervising agent does not repeat it.
#
# --require-verify (the router's `verify_required`, for high-risk, strict-scope
# or project-required work) blocks a lane started without --verify, and makes
# codex-lane-apply.sh refuse anything but a current pass for exactly what lands.
#
# A touched path that is a quality gate (CI, test/lint/type/coverage config, a
# deleted test, an added skip; FABLE_GATE_PATHS and the repo's .fable-gates) is
# listed under QUALITY GATES and counted on the attempt row; the review router
# then requires an independent review. Detection is advisory, not a security
# boundary: a determined lane can still weaken a gate in a file no pattern names.
#
# Every spec is sent to codex behind scripts/lane-preamble.md (no delegation,
# the handoff file, NEED_TOOL, acceptance), so no caller has to paste it.
#
# --model / --effort default to FABLE_CODEX_DEFAULT_MODEL / FABLE_CODEX_DEFAULT_EFFORT
# (scripts/fable-config.sh). Changing the default model is a config change, never
# an edit here. Pass what fable-route.py returned: terra_medium is
# `--model gpt-6.1-terra --effort medium`, from the router's lane_args.
#
# stdout: codex's last message, then a LANE REPORT block.
# exit:   0 ok · 1 empty diff · 3 codex unavailable (missing, auth, quota, model
#         access, or no network to the API) · 4 timeout · 5 bad usage/blocked
#         · 6 acceptance verification failed (worktree kept)
#         · 8 need_tool / 9 scope_blocked: an empty diff whose final message
#           ends with `NEED_TOOL:` / `SCOPE_NEED:` (that line is the ledger reason)
#         Every empty diff keeps its log and final message (<worktree>.final-message).
#         (a required --verify that is missing is exit 5, before any worktree)
#
# Every run — whichever exit it takes — appends an "attempt" row to the routing
# ledger (status, rc, duration, model, effort, touched, scope violations), so
# outcome data accumulates without anyone remembering. With --route-id the row
# joins its routing decision; without one it is recorded as "unrouted", which is
# how routing-report.py measures how often the router was skipped, and a
# decision is backfilled for it (`fable-route.py backfill`) so Jev's shadow
# answer is logged even when the router was skipped.
set -euo pipefail
SECONDS=0

here=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=fable-config.sh
. "$here/fable-config.sh"

SPEC="" FILES="" MODEL="$FABLE_CODEX_DEFAULT_MODEL" EFFORT="$FABLE_CODEX_DEFAULT_EFFORT" REPO="" TMO=570 ROUTE_ID=""
VERIFY="" STRICT="" REQ="" ENGINE=codex SEED=""
ORIG_ARGS=("$@")
while [ $# -gt 0 ]; do
  case "$1" in
    --spec)    SPEC="$2"; shift 2 ;;
    --files)   FILES="$2"; shift 2 ;;
    --model)   MODEL="$2"; shift 2 ;;
    --effort)  EFFORT="$2"; shift 2 ;;
    --repo)    REPO="$2"; shift 2 ;;
    --timeout) TMO="$2"; shift 2 ;;
    --route-id) ROUTE_ID="$2"; shift 2 ;;
    --verify)  VERIFY="$2"; shift 2 ;;
    --strict-scope) STRICT=1; shift ;;
    --require-verify) REQ=1; shift ;;
    --engine)  ENGINE="$2"; shift 2 ;;
    --seed)    SEED="$2"; shift 2 ;;
    *) echo "unknown arg: $1" >&2; exit 5 ;;
  esac
done
case "$ENGINE" in
  codex|agy|hermes) ;;
  *) echo "--engine must be codex, agy or hermes (got '$ENGINE')" >&2; exit 5 ;;
esac
case "$ROUTE_ID" in
  *[!A-Za-z0-9_-]*) echo "--route-id must be the id fable-route.py printed (got '$ROUTE_ID')" >&2; exit 5 ;;
esac

# --- attempt record: one ledger row per run, on every exit path ------------------
# LANE_STATUS is set just before each deliberate exit; anything else is derived
# from the exit code. Recording never changes the lane's own exit status, and a
# missing python3 or an unwritable ledger only costs the row.
LANE_STATUS="" N_TOUCHED="" N_VIOL="" WHY="" UNROUTED="" VERIFY_RESULT="" VERIFY_S="" N_GATES=""
if [ -z "$ROUTE_ID" ]; then
  ROUTE_ID="unrouted-$(date +%s)-$$" UNROUTED=1
fi
record_attempt() {
  local rc=$1 status=$LANE_STATUS
  if [ -z "$status" ]; then
    case "$rc" in 0) status=ok ;; 1) status=empty_diff ;; 3) status=unavailable ;;
                  4) status=timeout ;; 5) status=blocked ;; 8) status=need_tool ;;
                  9) status=scope_blocked ;; *) status=error ;; esac
  fi
  python3 "$here/fable-route.py" attempt --id "$ROUTE_ID" --lane-status "$status" \
    --rc "$rc" --duration "$SECONDS" --model "$MODEL" --effort "$EFFORT" \
    ${N_TOUCHED:+--touched "$N_TOUCHED"} ${N_VIOL:+--violations "$N_VIOL"} \
    ${WHY:+--reason "$WHY"} ${UNROUTED:+--unrouted} ${STRICT:+--strict-scope} \
    ${VERIFY_RESULT:+--verify "$VERIFY_RESULT"} ${VERIFY_S:+--verify-s "$VERIFY_S"} \
    ${N_GATES:+--gates "$N_GATES"} ${REQ:+--verify-required} >/dev/null 2>&1 || true
}
trap 'record_attempt $?' EXIT

# The engines already found unavailable, in order ("codex agy").
# Set only by failover()'s exec; unset so the acceptance command never inherits it.
FAILED_OVER=${FABLE_LANE_FAILED_OVER:-}; unset FABLE_LANE_FAILED_OVER
# Engine unavailable: record this attempt, then hand the same arguments to the
# next engine (see the header). Returns only when no failover applies.
failover() {
  local engine="" model effort
  case "$ENGINE:$FAILED_OVER" in
    codex:)
      if [ "$FABLE_AGY_FAILOVER" = on ] && command -v agy >/dev/null 2>&1 && command -v sandbox-exec >/dev/null 2>&1; then
        engine=agy model=$FABLE_AGY_MODEL effort=$FABLE_AGY_EFFORT
      else
        engine=hermes
      fi ;;
    agy:codex) engine=hermes ;;
    agy:)
      command -v codex >/dev/null 2>&1 || return 0
      engine=codex model=$FABLE_CODEX_STRONG_MODEL effort=$FABLE_CODEX_STRONG_EFFORT ;;
    *) return 0 ;;
  esac
  if [ "$engine" = hermes ]; then
    [ "$FABLE_HERMES_FAILOVER" = on ] && command -v hermes >/dev/null 2>&1 || return 0
    model=$FABLE_HERMES_PROFILE effort=default
  fi
  echo "$ENGINE unavailable ($WHY) — failing over to $engine $model/$effort" >&2
  LANE_STATUS=unavailable; record_attempt 3; trap - EXIT
  FABLE_LANE_FAILED_OVER="${FAILED_OVER:+$FAILED_OVER }$ENGINE" exec "$0" "${ORIG_ARGS[@]}" --engine "$engine" --model "$model" --effort "$effort"
}
# The LANE REPORT's engine line: always for agy and hermes, and for a codex that stands in for it.
engine_line() {
  if [ "$ENGINE" = agy ]; then
    echo "  engine:   agy (Antigravity${FAILED_OVER:+ failover: codex was unavailable})"
  elif [ "$ENGINE" = hermes ]; then
    echo "  engine:   hermes (local profile, no write sandbox${FAILED_OVER:+; failover: ${FAILED_OVER/ / and } unavailable})"
  elif [ -n "$FAILED_OVER" ]; then
    echo "  engine:   codex (failover: Antigravity was unavailable)"
  fi
}
# A bare empty diff: warn when this model/effort had 3 or more in its last 20 lanes
# (this one included) — a codex CLI or model regression, not a bad spec. Reads only.
empty_streak() {
  python3 -I - "$FABLE_LEDGER" "$MODEL" "$EFFORT" "$(codex --version 2>/dev/null)" 2>/dev/null <<'PY' || true
import json, sys
text, rows, i, dec = open(sys.argv[1], encoding="utf-8").read(), [], 0, json.JSONDecoder()
while (i := text.find("{", i)) >= 0:   # one line may hold several objects
    try:
        row, i = dec.raw_decode(text, i)
    except ValueError:
        i += 1
        continue
    if (row.get("event") == "attempt" and row.get("lane_status") != "unavailable"
            and [row.get("model"), row.get("effort")] == sys.argv[2:4]):
        rows.append(row["lane_status"])
n = rows[-19:].count("empty_diff") + 1
if n >= 3:
    print(f"  WARN:     {n} of the last {len(rows[-19:]) + 1} {sys.argv[2]}/{sys.argv[3]} lanes were empty"
          f" — suspect a codex regression ({sys.argv[4] or 'version unknown'})")
PY
}
[ -f "$SPEC" ] || { echo "--spec must be a readable file" >&2; exit 5; }
[ -n "$FILES" ] || { echo "--files is required: the lane's expected scope" >&2; exit 5; }
if [ -n "$REQ" ] && [ -z "$VERIFY" ]; then
  WHY="verification required but no --verify given"
  echo "BLOCKED: this route requires an acceptance command (--require-verify) and none was given." >&2
  echo "Add one to the spec's Verification (a focused regression test counts) and pass it as --verify." >&2
  echo "If none can exist, that is an exception to report, not a lane to run unverified." >&2
  exit 5
fi

# Effort values are the ones codex 0.157 lists for gpt-6-luna/gpt-6-sol. `ultra`
# exists for Sol but means "automatic task delegation", which a lane must never
# do (the spec forbids re-delegation), so it is rejected here rather than trusted
# to the spec text.
[ "$ENGINE" != hermes ] || EFFORT=default   # the profile decides
case "$EFFORT" in
  default) [ "$ENGINE" = hermes ] || { echo "--effort default is only for --engine hermes" >&2; exit 5; } ;;
  low|medium|high|xhigh|max) ;;
  *) echo "--effort must be one of low|medium|high|xhigh|max (got '$EFFORT')" >&2; exit 5 ;;
esac
# agy names a model per effort (gemini-helium-high); its top tier is xhigh.
[ "$ENGINE" = codex ] || [ "$EFFORT" != max ] || { echo "--engine agy: effort max does not exist; use xhigh" >&2; exit 5; }
case "$MODEL" in
  ""|*[!A-Za-z0-9._-]*) echo "--model must be a plain model slug (got '$MODEL')" >&2; exit 5 ;;
esac

# --- backfill: a run that skipped the router still gets a routing decision ------
# Jev is only ever asked inside `fable-route.py`, so a lane called without
# --route-id used to leave shadow mode with nothing to measure. The decision
# written here takes what can be read off the spec (objective, file count,
# whether a verification command is named), records this run's model/effort as
# the actual route, and logs Jev beside it; it can never change the model or
# effort. The attempt row keeps `unrouted`, so compliance still counts the
# skipped router. Any failure here only costs the decision row.
BACKFILLED=""
ledger_off=$(printf '%s' "$FABLE_LEDGER" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')
if [ -n "$UNROUTED" ] && [ "$ledger_off" != off ]; then
  objective=$(awk '
    found && NF { sub(/^[#* \t]+/, ""); print; exit }
    !found && (tolower($0) ~ /^[#* \t]*objective[* \t]*:/ || tolower($0) ~ /^#+[ \t]*objective[ \t]*$/) {
      line = $0; sub(/^[#* \t]*[A-Za-z]+[* \t]*:?[* \t]*/, "", line)
      if (line != "") { print line; exit }
      found = 1
    }' "$SPEC" 2>/dev/null || true)
  [ -n "$objective" ] || objective=$(awk 'NF { sub(/^[#* \t]+/, ""); print; exit }' "$SPEC" 2>/dev/null || true)
  verify=""
  if grep -qiE '^[#*[:blank:]]*verification[a-z ]*[*[:blank:]]*:[*[:blank:]]*[^[:space:]]|^#+[[:blank:]]*verification' "$SPEC" 2>/dev/null; then
    verify=1
  fi
  nfiles=$(printf '%s\n' "$FILES" | tr ',' '\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//; /^$/d' | sort -u | wc -l | tr -d ' ')
  bf=$(python3 "$here/fable-route.py" backfill --model "$MODEL" --effort "$EFFORT" --file-count "$nfiles" \
         ${objective:+--objective "$objective"} ${verify:+--verification} 2>/dev/null || true)
  bid=$(printf '%s\n' "$bf" | sed -n 's/^{"event":"decision","id":"\([A-Za-z0-9_-]*\)".*/\1/p' | head -n 1)
  if [ -n "$bid" ]; then ROUTE_ID=$bid BACKFILLED=1; fi
fi

# Unavailable is a routing fact for the caller, reported before any worktree exists.
if [ "$ENGINE" = codex ]; then
  command -v codex >/dev/null 2>&1 || {
    WHY="codex not found on PATH"
    failover
    echo; echo "LANE REPORT"; echo "  status:   unavailable — codex not found on PATH"
    echo "  model:    $MODEL"; echo "  effort:   $EFFORT"
    exit 3; }
elif [ "$ENGINE" = hermes ]; then
  command -v hermes >/dev/null 2>&1 || {
    WHY="hermes not found on PATH"
    echo; echo "LANE REPORT"; echo "  status:   unavailable — $WHY"
    echo "  engine:   hermes"; echo "  profile:  $MODEL"
    exit 3; }
else
  command -v agy >/dev/null 2>&1 && command -v sandbox-exec >/dev/null 2>&1 || {
    WHY="agy or sandbox-exec not found on PATH"
    failover
    echo; echo "LANE REPORT"; echo "  status:   unavailable — $WHY"
    echo "  engine:   agy"; echo "  model:    $MODEL"; echo "  effort:   $EFFORT"
    exit 3; }
fi

# --- locate the repo from the first spec'd file, unless told -------------------
if [ -z "$REPO" ]; then
  first="${FILES%%,*}"
  d=$(dirname -- "$first"); [ -d "$d" ] || d=$(pwd)
  REPO=$(git -C "$d" rev-parse --show-toplevel 2>/dev/null || true)
fi
[ -n "$REPO" ] && [ -e "$REPO/.git" ] || {
  echo "BLOCKED: --files do not resolve inside a git repository." >&2
  echo "A codex lane needs a repo to isolate into. Narrow the spec or pass --repo." >&2
  exit 5; }
[ "$REPO" != "$HOME" ] || { echo "BLOCKED: repo root is \$HOME. Narrow the spec's Files." >&2; exit 5; }
REPO=$(cd "$REPO" && pwd)   # absolute: dependency links point at it
seeds=$(printf '%s\n' "$SEED" | tr ',' '\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//; s#^\./##; s#/*$##; /^$/d')
while IFS= read -r p; do
  [ -n "$p" ] || continue
  case "/$p/" in
    //*|*/../*|*/./*) echo "--seed paths are relative to the repo root, without '..' (got '$p')" >&2; exit 5 ;;
  esac
done <<<"$seeds"

# --- build the worktree from the CURRENT state, without touching the main tree -
# `git stash create` writes a commit object and returns its sha. It does NOT
# modify the working tree and does NOT push onto the stash list — unlike bare
# `git stash`, which the destructive-git guard rejects for good reason.
BASE=$(git -C "$REPO" stash create 2>/dev/null || true)
[ -n "$BASE" ] || BASE=$(git -C "$REPO" rev-parse HEAD)

# Reap worktrees leaked by lanes that died before printing their discard command.
# 24h is far beyond any lane's life (the wall clock caps at ~570s), so this can
# never remove a running lane's tree.
# `|| true` on the pipeline is load-bearing: grep exits 1 when nothing matches,
# and under `set -o pipefail` that would abort every lane run on a clean repo.
git -C "$REPO" worktree prune >/dev/null 2>&1 || true
stale=$(git -C "$REPO" worktree list --porcelain 2>/dev/null | awk '/^worktree /{print $2}' \
        | grep '/codex-lane-' || true)
[ -n "$stale" ] && printf '%s\n' "$stale" | while IFS= read -r old; do
  [ -d "$old" ] || continue
  if [ -z "$(find "$old" -maxdepth 0 -mtime -1 2>/dev/null)" ]; then
    git -C "$REPO" worktree remove --force "$old" >/dev/null 2>&1 || true
    rm -f "$old.codex-stderr.log" "$old.lane" "$old.prompt"; rm -rf "$old.excluded"
  fi
done
:
# Transcript logs whose worktree is already gone (removed by hand) are reaped on
# the same 24h horizon.
find "${TMPDIR:-/tmp}" -maxdepth 1 \( -name 'codex-lane-*.codex-stderr.log' -o -name 'codex-lane-*.final-message' \) \
  -mtime +0 -exec rm -f {} + 2>/dev/null || true

WT="${TMPDIR:-/tmp}/codex-lane-$$-$(date +%s)"
git -C "$REPO" worktree add --detach --quiet "$WT" "$BASE"
cleanup() { git -C "$REPO" worktree remove --force "$WT" >/dev/null 2>&1 || true; rm -f "$WT.lane" "$WT.prompt"; rm -rf "$WT.excluded"; }
ERRLOG="$WT.codex-stderr.log"   # beside the worktree, never inside it
META="$WT.lane"                 # scope and verification, read by codex-lane-apply.sh
# Deliberately NOT trapped on EXIT: the caller needs the worktree to read the
# diff. cleanup() is called explicitly on the paths that should discard it.

# Untracked-but-not-ignored files are absent from a stash-create commit; copy
# them so the lane sees the same tree the architect does.
( cd "$REPO" && git ls-files --others --exclude-standard -z ) | while IFS= read -r -d '' f; do
  mkdir -p "$WT/$(dirname -- "$f")"; cp -p "$REPO/$f" "$WT/$f" 2>/dev/null || true
done
# --seed: ignored files the task needs, copied before the baseline (they stay ignored).
while IFS= read -r p; do
  [ -n "$p" ] || continue
  if [ -e "$REPO/$p" ]; then
    mkdir -p "$WT/$(dirname -- "$p")"; rm -rf "${WT:?}/$p"; cp -pR "$REPO/$p" "$WT/$p"
  else
    echo "WARN: --seed $p does not exist in $REPO; not seeded" >&2
  fi
done <<<"$seeds"

# Freeze that seeded state as the lane's baseline. HEAD here is detached and the
# worktree is disposable, so this commit is invisible to the main repo's branches
# — and it makes "what did the lane change" an exact `git diff HEAD`, rather than
# a guess that misreads pre-existing untracked files as lane output.
git -C "$WT" add -A >/dev/null 2>&1 || true
git -C "$WT" -c user.email=lane@local -c user.name=lane \
    commit -q --allow-empty -m "codex-lane baseline" >/dev/null 2>&1 || true
# Diff against this sha, not HEAD: a codex that commits in its worktree would
# otherwise make its own work invisible and read as an empty diff.
BASELINE=$(git -C "$WT" rev-parse HEAD)

# Ignored dependency directories, linked after the baseline (see the header).
# --directory stops at an ignored directory, so this never walks into one.
LINKED=""
while IFS= read -r d; do
  d=${d%/}
  case "/$d" in
    */node_modules|*/.venv|*/vendor/bundle) ;;
    */vendor) [ -d "$REPO/$d/bundle" ] || continue; d="$d/bundle" ;;
    *) continue ;;
  esac
  [ -d "$REPO/$d" ] && [ ! -e "$WT/$d" ] && [ ! -L "$WT/$d" ] || continue
  mkdir -p "$WT/$(dirname -- "$d")"
  ln -s "$REPO/$d" "$WT/$d" && LINKED="$LINKED$d"$'\n'
done < <(git -C "$REPO" -c core.quotePath=false ls-files -o -i --exclude-standard --directory 2>/dev/null || true)
# A linked path, or anything under it, is never lane output.
drop_linked() {
  if [ -z "$LINKED" ]; then cat; return; fi
  LANE_LINKED="$LINKED" awk 'BEGIN { n = split(ENVIRON["LANE_LINKED"], a, "\n") }
    { for (i = 1; i <= n; i++) if (a[i] != "" && ($0 == a[i] || index($0, a[i] "/") == 1)) next; print }'
}
# What this lane wrote: tracked changes since the baseline plus new files, minus
# the harness's own scratch files.
lane_touched() {
  ( cd "$WT" && { git diff --name-only "$BASELINE"; git ls-files --others --exclude-standard; } \
    | grep -vxE '\.codex-final-message|\.codex-handoff\.md' | drop_linked | sed '/^$/d' | sort -u || true )
}

# printf '%s\n', not '%s': without the trailing newline `read` drops the last
# element, which silently empties $allowed and marks every path a violation.
allowed=$(printf '%s\n' "$FILES" | tr ',' '\n' | while IFS= read -r f; do
  f="${f#"${f%%[![:space:]]*}"}"; f="${f%"${f##*[![:space:]]}"}"   # trim
  [ -n "$f" ] || continue
  case "$f" in /*) printf '%s\n' "${f#"$REPO"/}" ;; ./*) printf '%s\n' "${f#./}" ;; *) printf '%s\n' "$f" ;; esac
done | sed '/^$/d' | sort -u)
csv() { sed '/^$/d' | sort -u | tr '\n' ',' | sed 's/,$//'; }
# Content fingerprint of a comma list of paths under a directory. The same
# function is in codex-lane-apply.sh; keep the two identical.
lane_fp() {
  printf '%s\n' "$2" | tr ',' '\n' | sed '/^$/d' | sort -u | while IFS= read -r p; do
    if [ -f "$1/$p" ]; then printf '%s %s\n' "$p" "$(cksum < "$1/$p")"; else printf '%s absent\n' "$p"; fi
  done | cksum | awk '{print $1 "-" $2}'
}
# What codex-lane-apply.sh reads. Written on every path that keeps the worktree.
write_meta() {
  { echo "baseline=$BASELINE"; echo "strict_scope=${STRICT:-0}"; echo "verify=${VERIFY_RESULT:-none}"
    echo "verify_required=${REQ:-0}"; echo "verified_fp=${VERIFIED_FP:-}"; echo "route_id=$ROUTE_ID"
    echo "expected=$(printf '%s\n' "$allowed" | csv)"; echo "applicable=$applicable"; } > "$META"
}
VERIFIED_FP="" applicable="" VERIFY_WHY=""

# --- quality gates: CI, test/lint/type/coverage config, deleted tests, new skips ---
# Only what can land is checked. The project's own globs come from the main
# tree's .fable-gates, so a lane cannot edit the list it is checked against.
detect_gates() {
  local declared="" p g why
  [ -f "$REPO/.fable-gates" ] && declared=$(sed 's/#.*//; s/^[[:space:]]*//; s/[[:space:]]*$//; /^$/d' "$REPO/.fable-gates")
  gates=""
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    why=""
    printf '%s\n' "$p" | grep -qE "$FABLE_GATE_PATHS" && why=config
    if [ -z "$why" ] && [ -n "$declared" ]; then
      while IFS= read -r g; do
        # shellcheck disable=SC2254  # the glob is the point
        case "$p" in $g) why=declared; break ;; esac
      done <<<"$declared"
    fi
    if printf '%s\n' "$p" | grep -qE "$FABLE_TEST_PATHS"; then
      if [ ! -e "$WT/$p" ] && git -C "$WT" cat-file -e "$BASELINE:$p" 2>/dev/null; then
        why="${why:+$why, }test deleted"
      elif git -C "$WT" diff -U0 "$BASELINE" -- "$p" 2>/dev/null | grep -v '^+++' | grep '^+' | grep -qE "$FABLE_SKIP_MARKERS"; then
        why="${why:+$why, }skip added"
      fi
    fi
    [ -z "$why" ] || gates="$gates$p ($why)"$'\n'
  done < <(printf '%s\n' "$applicable" | tr ',' '\n')
  N_GATES=$(printf '%s' "$gates" | sed '/^$/d' | wc -l | tr -d ' ')
}
gates="" N_GATES=""

# The prompt codex reads: the harness preamble, the scope rule, then the spec.
PROMPT="$WT.prompt"
{ cat "$here/lane-preamble.md"
  echo
  if [ -n "$STRICT" ]; then
    echo "- Strict scope: change only the files the spec lists. If the objective cannot"
    echo "  be met without another file, stop with the SCOPE_NEED line above."
  else
    echo "- The spec's files are the expected scope. You may change another file when"
    echo "  the objective directly requires it; name each such file, and why, in your"
    echo "  final message. An unnamed file outside the scope is not applied."
  fi
  echo; echo "--- task spec ---"; echo
  cat "$SPEC"
} > "$PROMPT"

# --- run codex, scoped to the worktree ----------------------------------------
FINAL="$WT/.codex-final-message"
T=$(command -v gtimeout || command -v timeout || true)
[ -n "$T" ] || echo "WARN: no timeout binary; codex runs uncapped (brew install coreutils)" >&2

# Codex's own ~/.codex/AGENTS.md doctrine writes gate state under this directory.
# It is outside the worktree, so workspace-write denies it unless added; grant it
# only when it exists. (`${ADD[@]+...}`: bash 3.2 treats an empty array as unset.)
ADD=()
[ -d "$HOME/.codex/sol-advisor" ] && ADD=(--add-dir "$HOME/.codex/sol-advisor")

CMD=(env -u OPENAI_API_KEY codex exec
  --model "$MODEL"
  -c model_reasoning_effort="$EFFORT"
  -c approval_policy="never"
  -c sandbox_mode="workspace-write"
  --ignore-user-config --sandbox workspace-write
  ${ADD[@]+"${ADD[@]}"}
  --skip-git-repo-check --cd "$WT"
  --output-last-message "$FINAL" -)

# codex streams its whole session transcript to stderr and echoes the final
# message to stdout. The caller needs the final message (printed once, from
# $FINAL) and the report, not the transcript — every line of it is context the
# supervising agent pays for. So both streams go to a log beside the worktree and
# only the tail is replayed.
if [ "$ENGINE" = agy ]; then
  # agy takes the prompt as an argument, prints its final message on stdout and
  # writes where it likes: sandbox-exec denies writes to $HOME and the repo
  # (later rules win, so the worktree, its git admin dir and agy's own state
  # stay writable). Paths are resolved: the kernel sees /private/var, not /var.
  rp() { (cd "$1" 2>/dev/null && pwd -P) || printf '%s' "$1"; }
  H=$(rp "$HOME") R=$(rp "$REPO") W=$(rp "$WT") G=$(git -C "$WT" rev-parse --absolute-git-dir 2>/dev/null || true)
  SB="(version 1)(allow default)(deny file-write* (subpath \"$H\") (subpath \"$R\"))"
  SB="$SB(allow file-write* (subpath \"$H/.gemini\") (subpath \"$H/Library\") (subpath \"$H/.cache\") (subpath \"$H/.config\") (subpath \"$W\")${G:+ (subpath \"$(rp "$G")\")})"
  CMD=(sandbox-exec -p "$SB" agy --model "$MODEL-$EFFORT" --dangerously-skip-permissions
       --output-format text -p "$(cat "$PROMPT")")
elif [ "$ENGINE" = hermes ]; then
  CMD=(hermes -p "$MODEL" -z "$(cat "$PROMPT")")   # no --yolo: see the header
fi
# hermes has no write sandbox, so at least notice a main repo that moved.
main_state() { { git -C "$REPO" status --porcelain; git -C "$REPO" diff HEAD; } 2>/dev/null | cksum || true; }
MAIN0=""; [ "$ENGINE" != hermes ] || MAIN0=$(main_state)

set +e
if [ "$ENGINE" != codex ]; then
  ( cd "$WT" && ${T:+"$T" -k 10 "$TMO"} "${CMD[@]}" </dev/null >"$FINAL" 2>"$ERRLOG" )
elif [ -n "$T" ]; then
  "$T" -k 10 "$TMO" "${CMD[@]}" < "$PROMPT" >"$ERRLOG" 2>&1
else
  "${CMD[@]}" < "$PROMPT" >"$ERRLOG" 2>&1
fi
rc=$?
set -e
if [ -n "$MAIN0" ] && [ "$MAIN0" != "$(main_state)" ]; then
  echo "WARN: $REPO changed while the hermes lane ran (another session, or hermes writing outside its worktree) — check git status before applying"
fi
# agy's and hermes' final message is stdout; an empty one is no final message at all.
[ "$ENGINE" = codex ] || [ -s "$FINAL" ] || rm -f "$FINAL"
tail -n 20 "$ERRLOG" >&2 2>/dev/null || true

[ -f "$FINAL" ] && cat "$FINAL"

if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
  # codex does not exit when it cannot reach the API: it logs "Reconnecting...
  # waiting for network" until the wall clock kills it. A timeout that wrote
  # nothing and ends in that state is codex being unreachable — the network,
  # not the task — so it is reported as unavailable (exit 3), not as a timeout
  # to resume (seen with real codex 0.157.1 behind a proxy that refused the API).
  wrote=$(lane_touched)
  [ -e "$WT/.codex-handoff.md" ] && wrote="${wrote}.codex-handoff.md"   # it ran: resumable, not unreachable
  recent=$(tail -n 200 "$ERRLOG" 2>/dev/null || true)
  if [ -z "$wrote" ] && grep -qiE 'waiting for network|reconnecting' <<<"$recent"; then
    cause=$(grep -m1 -iE 'proxy connection failed|could not resolve|dns error|connection refused|network is unreachable|failed to connect|timed out' <<<"$recent" \
            || grep -m1 -iE 'waiting for network|reconnecting' <<<"$recent" || true)
    cause=$(printf '%s' "$cause" | sed 's/^[0-9T:.Z-]* *//' | cut -c1-160)
    WHY="network: codex could not reach the API — $cause"
    LANE_STATUS=unavailable
    cleanup
    failover
    echo; echo "LANE REPORT"; echo "  status:   unavailable — $WHY"
    echo "  model:    $MODEL"; echo "  effort:   $EFFORT"; echo "  rc:       $rc (killed after ${TMO}s)"
    echo "  log:      $ERRLOG   (kept as evidence)"
    exit 3
  fi
  applicable=$(lane_touched | grep -Fx -f <(printf '%s\n' "$allowed") | csv || true)
  [ -z "$VERIFY" ] || VERIFY_RESULT=not_run
  detect_gates
  write_meta   # so apply still guards conflicts, scope and a required verification
  echo; echo "LANE REPORT"; echo "  status:   timeout after ${TMO}s"
  engine_line
  echo "  model:    $MODEL"; echo "  effort:   $EFFORT"
  echo "  worktree: $WT   (kept — resume this lane against it)"
  [ -z "$gates" ] || { echo "  QUALITY GATES (changed so far):"; printf '%s' "$gates" | sed '/^$/d; s/^/    /'; }
  echo "  log:      $ERRLOG"
  echo "  handoff:"
  if [ -s "$WT/.codex-handoff.md" ]; then sed 's/^/    /' "$WT/.codex-handoff.md"; else echo "    (no handoff file)"; fi
  [ -z "$BACKFILLED" ] || echo "  route id: $ROUTE_ID   (backfilled; pass --route-id $ROUTE_ID when resuming)"
  exit 4
fi

# --- what actually changed, and what broke scope ------------------------------
# Diff against the baseline commit: exact lane output, new files included.
# (lane_touched's `|| true` is load-bearing: grep -v exits 1 on an empty diff.)
touched=$(lane_touched)

if [ -n "$touched" ]; then
  violations=$(printf '%s\n' "$touched" | grep -Fxv -f <(printf '%s\n' "$allowed") || true)
else
  violations=""
fi

# A failed run that wrote nothing and names auth, quota or model access is the
# lane being unavailable — a routing fact, not a task failure. Exit 3 so the
# caller stops and reports instead of retrying or failing over.
# Only codex's own error lines near the end count: the transcript also echoes the
# prompt, and a spec about "authentication" or "rate limits" is not an outage.
# agy gets the prompt as an argument and logs only stderr, which never echoes it,
# so every line counts — and agy can exit 0 having done nothing.
# hermes reports a turn it could not start (provider, gateway, endpoint) on stdout
# with a non-zero exit, so its final message is searched as well.
errline='^[[:space:]]*(\[[^]]*\][[:space:]]*)?([a-z_-]+[[:space:]])?(error|fatal):'
[ "$ENGINE" = codex ] || errline='.'
if { [ "$rc" -ne 0 ] || [ "$ENGINE" = agy ]; } && [ -z "$touched" ]; then
  hermes_err=""
  if [ "$ENGINE" = hermes ]; then
    hermes_err=$(cat "$FINAL" "$ERRLOG" 2>/dev/null \
      | grep -i -m1 -E 'unknown provider|without credentials|gateway (could not|is not|unavailable|does not)|connection (error|refused|failed)|could not connect|install state is not writable|profile.{0,60}(not found|does not exist)|request was not processed' || true)
  fi
  why=${hermes_err:-$(tail -n 40 "$ERRLOG" 2>/dev/null \
        | grep -iE "$errline" \
        | grep -i -m1 -E 'usage limit|rate.?limit|quota|try again (at|in)|(status|http|error)[^0-9]{0,6}(401|403|429)|not logged in|log ?in required|please (log|sign) ?in|unauthori[sz]ed|authenticat|model.{0,60}(not (found|supported|available)|does not exist|unavailable|no access)|(unknown|invalid|unsupported) model' || true)}
  if [ -n "$why" ]; then
    WHY=$why
    cleanup
    failover
    echo; echo "LANE REPORT"; echo "  status:   unavailable — $why"
    echo "  model:    $MODEL"; echo "  effort:   $EFFORT"; echo "  rc:       $rc"
    echo "  log:      $ERRLOG   (kept as evidence)"
    exit 3
  fi
fi

# --- scope: expected by default, strict when asked --------------------------------
# By default a path outside --files is applied only when codex's final message
# names it — the reporting rule, checked mechanically. Under --strict-scope no
# such path is ever applied.
explained="" unexplained=""
while IFS= read -r v; do
  [ -n "$v" ] || continue
  if [ -z "$STRICT" ] && [ -f "$FINAL" ] && grep -qF -- "$v" "$FINAL"; then
    explained="$explained$v"$'\n'
  else
    unexplained="$unexplained$v"$'\n'
  fi
done <<<"$violations"
applicable=$(printf '%s\n%s' "$(printf '%s\n' "$touched" | grep -Fx -f <(printf '%s\n' "$allowed") || true)" \
             "$explained" | csv || true)

detect_gates

# --- acceptance: the spec's verification, run once, by the harness ----------------
# It must judge what lands, so an out-of-scope path that will not be applied is
# moved aside to $WT.excluded/ (kept for inspection) and its baseline restored —
# in this lane's own disposable worktree, never the main tree. Otherwise a pass
# could depend on a file that never reaches the main tree.
# Budget: the supervising Bash call is capped at 600 s; leave ~10 s to report.
# A result that cannot fit is "not_run" and the caller runs the command itself.
EXCL="$WT.excluded"
if [ -n "$VERIFY" ] && [ -n "$touched" ]; then
  while IFS= read -r v; do
    [ -n "$v" ] || continue
    if [ -e "$WT/$v" ]; then mkdir -p "$EXCL/$(dirname -- "$v")"; mv "$WT/$v" "$EXCL/$v"; fi
    if git -C "$WT" cat-file -e "$BASELINE:$v" 2>/dev/null; then
      git -C "$WT" checkout -q "$BASELINE" -- "$v" 2>/dev/null || true
    fi
  done <<<"$unexplained"
  left=$((590 - SECONDS)); v0=$SECONDS
  if [ -z "$applicable" ]; then
    VERIFY_RESULT=not_run VERIFY_WHY="nothing can land"   # a run now would only test the baseline
  elif [ "$left" -lt 20 ]; then
    VERIFY_RESULT=not_run
  else
    { echo; echo "=== acceptance: $VERIFY"; } >>"$ERRLOG"
    set +e
    if [ -n "$T" ]; then
      ( cd "$WT" && "$T" -k 5 "$left" bash -c "$VERIFY" ) >>"$ERRLOG" 2>&1 </dev/null
    else
      ( cd "$WT" && bash -c "$VERIFY" ) >>"$ERRLOG" 2>&1 </dev/null
    fi
    vrc=$?
    set -e
    case "$vrc" in
      0)       VERIFY_RESULT=pass ;;
      124|137) VERIFY_RESULT=not_run ;;      # killed by the wall clock: no verdict
      126|127) VERIFY_RESULT=infra_error ;;  # the command could not run at all
      *)       VERIFY_RESULT=fail ;;
    esac
    VERIFY_S=$((SECONDS - v0))
  fi
  # After the run: a command that formats or regenerates files is judged on its output.
  [ "$VERIFY_RESULT" != pass ] || VERIFIED_FP=$(lane_fp "$WT" "$applicable")
fi
write_meta

echo
echo "LANE REPORT"
echo "  repo:     $REPO"
engine_line
echo "  model:    $MODEL"
echo "  effort:   $EFFORT"
echo "  worktree: $WT"
echo "  rc:       $rc"
echo "  log:      $ERRLOG"
[ -z "$BACKFILLED" ] || echo "  route id: $ROUTE_ID   (backfilled; record the outcome against it)"
echo "  scope:    $([ -n "$STRICT" ] && echo strict || echo expected)"
[ -z "$LINKED" ] || { echo "  linked:   (ignored dependencies from the main repo; never applied)"; printf '%s' "$LINKED" | sed 's/^/    /'; }
echo "  touched:"; printf '%s\n' "$touched" | sed '/^$/d; s/^/    /'
N_TOUCHED=$(printf '%s\n' "$touched" | sed '/^$/d' | wc -l | tr -d ' ')
N_VIOL=$(printf '%s\n' "$violations" | sed '/^$/d' | wc -l | tr -d ' ')
if [ -n "$STRICT" ] && [ -n "$violations" ]; then
  echo "  SCOPE VIOLATIONS (strict scope — refused, never applied):"
  printf '%s\n' "$violations" | sed '/^$/d; s/^/    /'
elif [ -n "$violations" ]; then
  echo "  OUTSIDE EXPECTED SCOPE:"
  printf '%s' "$explained" | sed '/^$/d; s/^/    /; s/$/   (named by codex: applied)/'
  printf '%s' "$unexplained" | sed '/^$/d; s/^/    /; s/$/   (not named: not applied)/'
fi
if [ -n "$VERIFY" ] && [ -d "$EXCL" ]; then
  echo "  excluded: $EXCL   (unapplied paths, moved aside before acceptance)"
fi
if [ -n "$gates" ]; then
  echo "  QUALITY GATES (changed; the review router requires an independent review):"
  printf '%s' "$gates" | sed '/^$/d; s/^/    /'
fi
if [ -z "$touched" ]; then
  # The final message says why: NEED_TOOL (something unreachable here) or
  # SCOPE_NEED (strict scope needs another file). Both are kept with the log.
  need="" erc=1
  if [ -s "$FINAL" ]; then
    cp "$FINAL" "$WT.final-message"
    need=$(grep -m1 -E '^[[:space:]>*`-]*(NEED_TOOL|SCOPE_NEED):' "$FINAL" \
           | sed -E 's/^[[:space:]>*`-]*//; s/`[[:space:]]*$//' | cut -c1-300 || true)
    WHY=$(sed '/^[[:space:]]*$/d' "$FINAL" | tail -n 1 | cut -c1-300)
  fi
  case "$need" in
    NEED_TOOL:*)  WHY=$need LANE_STATUS=need_tool erc=8
                  echo "  status:   need_tool — the lane stopped without a tool it needs. Provide it, then resume."
                  echo "  reason:   $need" ;;
    SCOPE_NEED:*) WHY=$need LANE_STATUS=scope_blocked erc=9
                  echo "  status:   scope_blocked — strict scope stopped the lane. Widen Files with this path, or change the spec."
                  echo "  reason:   $need" ;;
    *)            echo "  status:   empty diff — the lane produced nothing. Treat as failure."
                  empty_streak ;;
  esac
  [ ! -f "$WT.final-message" ] || echo "  final:    $WT.final-message   (kept)"
  echo "  log:      $ERRLOG   (kept)"
  cleanup
  exit "$erc"
fi
case "${VERIFY_RESULT:-}" in
  pass)    echo "  verify:   pass ($VERIFY)" ;;
  fail)    echo "  verify:   FAIL ($VERIFY) — apply refuses this lane without --force"
           sed -n '/^=== acceptance: /,$p' "$ERRLOG" | tail -n 15 | sed 's/^/    /' ;;
  not_run) echo "  verify:   not run (${VERIFY_WHY:-wall clock spent}) — not a pass; run it yourself: $VERIFY" ;;
  infra_error) echo "  verify:   INFRA ERROR ($VERIFY) — the command could not run (exit $vrc); not a pass"
           sed -n '/^=== acceptance: /,$p' "$ERRLOG" | tail -n 5 | sed 's/^/    /' ;;
  *)       echo "  verify:   none given" ;;
esac
[ -z "$REQ" ] || echo "  required: a current pass — apply refuses anything else"
echo
echo "  Apply:    $here/codex-lane-apply.sh --worktree '$WT' --repo '$REPO' --remove"
echo "  Discard:  git -C '$REPO' worktree remove --force '$WT'; rm -f '$ERRLOG' '$META' '$PROMPT'; rm -rf '$EXCL'"
[ "$rc" -eq 0 ] && LANE_STATUS=ok || LANE_STATUS=error   # wrote files, but codex failed
[ "$rc" -eq 0 ] && [ "${VERIFY_RESULT:-}" = fail ] && exit 6
exit "$rc"
