#!/usr/bin/env bash
# shellcheck disable=SC2034,SC2209  # variables are read inside check's eval strings
# Offline test suite: routing policy 5.12.0 (acceptance states, verify_required, quality gates; terra_medium eligibility, claude_opus_high
# escalation, Fable consult triggers, strict scope), Jev modes and fallbacks,
# review gate (self/opus/fable), ledger and the policy-versioned report,
# backfill, the codex lane's model/effort, expected/strict scope, harness
# acceptance and apply guards, isolation, prompt-surface budgets, and the
# Imajev shadow comparison (same decision as Jev, log-only, every failure).
# Uses stub `codex`, `semdecide` and `jev` binaries and a loopback Imajev stub
# server; needs no external network, no credentials, and no real Codex, Jev or
# Imajev install. Run: tests/run.sh
set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
S="$ROOT/scripts"
T=$(mktemp -d "${TMPDIR:-/tmp}/fable-tests.XXXXXX")
IMAJEV_PID=""
trap '[ -z "$IMAJEV_PID" ] || kill "$IMAJEV_PID" 2>/dev/null; [ -n "${KEEP:-}" ] || rm -rf "$T"' EXIT   # KEEP=1 keeps the scratch ledger for inspection
export TMPDIR="$T/tmp"; mkdir -p "$TMPDIR"   # lane worktrees land inside $T and go with it
pass=0 fail=0
ok() { pass=$((pass + 1)); printf '  \033[32m✓\033[0m %s\n' "$1"; }
ng() { fail=$((fail + 1)); printf '  \033[31m✗\033[0m %s\n' "$1"; [ -n "${2:-}" ] && printf '      %s\n' "$2"; }
check() { if eval "$2"; then ok "$1"; else ng "$1" "${3:-}"; fi; }
field() { python3 -c 'import json,sys; d=json.loads(sys.argv[1]); v=d.get(sys.argv[2]); print("" if v is None else v)' "$1" "$2"; }

# --- a PATH with exactly the tools we name: no real codex, jev or semdecide ------
BASE="$T/bin-base"; mkdir -p "$BASE"
for c in bash sh env python3 git dirname basename date mkdir cp find awk grep sed sort tr \
         tail head cmp diff rm cat mktemp ls wc sleep timeout gtimeout touch chmod cut \
         uname readlink tee xargs mv id expr cksum ln; do
  p=$(command -v "$c" 2>/dev/null) && ln -sf "$p" "$BASE/$c"
done
JEVBIN="$T/bin-jev"; mkdir -p "$JEVBIN"
ln -s "$ROOT/tests/stubs/jevstub" "$JEVBIN/semdecide"
ln -s "$ROOT/tests/stubs/jevstub" "$JEVBIN/jev"
CODEXBIN="$T/bin-codex"; mkdir -p "$CODEXBIN"; ln -s "$ROOT/tests/stubs/codex" "$CODEXBIN/codex"
AGYBIN="$T/bin-agy"; mkdir -p "$AGYBIN"
ln -s "$ROOT/tests/stubs/agy" "$AGYBIN/agy"; ln -s "$ROOT/tests/stubs/sandbox-exec" "$AGYBIN/sandbox-exec"

HERMESBIN="$T/bin-hermes"; mkdir -p "$HERMESBIN"; ln -s "$ROOT/tests/stubs/hermes" "$HERMESBIN/hermes"

for v in $(env | sed -n 's/^\(ORCA_[A-Z_]*\)=.*/\1/p'); do unset "$v"; done   # a run inside Orca must not leak into the tests
unset TYPESAFE_API_KEY AI_GATEWAY_API_KEY OPENROUTER_API_KEY JEV_API_KEY JEV_PROVIDER
for v in $(env | sed -n 's/^\(FABLE_[A-Z_]*\)=.*/\1/p'); do unset "$v"; done
export HOME="$T/home" XDG_CONFIG_HOME="$T/home/.config"; mkdir -p "$HOME"
export FABLE_LEDGER="$T/ledger.jsonl" STUB_JEV_MARK="$T/jev-called" STUB_JEV_LOG="$T/jev-call.json"

MIDDLE='{"objective":"Add retry handling to payment API","file_count":4,"verification_available":true}'
route() {  # route <mode> <state> [extra args...]; PATH decides whether Jev exists
  local mode=$1 state=$2; shift 2
  printf '%s' "$state" | FABLE_JEV_MODE=$mode python3 "$S/fable-route.py" route "$@" 2>"$T/stderr"
}
reset_jev() { rm -f "$STUB_JEV_MARK" "$STUB_JEV_LOG"; unset STUB_JEV STUB_CHOICE STUB_CONF; }
last_line() { tail -n 1 "$FABLE_LEDGER"; }

echo "Jev off"
PATH="$BASE"
r=$(route off "$MIDDLE")
check "routes with no Jev binary and no credentials" '[ "$(field "$r" actual_route)" = terra_low ]' "$r"
check "default route is Terra low with default_worker role" '[ "$(field "$r" model)/$(field "$r" effort)/$(field "$r" role)" = gpt-6.1-terra/low/default_worker ]' "$r"
check "default lane_args carry Terra low" '[[ "$(field "$r" lane_args)" == *"--model gpt-6.1-terra --effort low"* ]]' "$r"
check "ledger row carries no jev_* fields" '! last_line | grep -qE "\"jev_(status|route|confidence|reason|backend|latency_ms|would_accept|input)\""' "$(last_line)"
PATH="$JEVBIN:$BASE"; reset_jev
r=$(route off "$MIDDLE")
printf '%s' '{"file_count":3,"verification_passed":true}' | FABLE_JEV_MODE=off python3 "$S/fable-route.py" review >/dev/null
check "Jev on PATH is never invoked in off mode (route and review)" '[ ! -e "$STUB_JEV_MARK" ]'
mkdir -p "$T/noadapter"; cp "$S/fable-route.py" "$S/fable-config.sh" "$T/noadapter/"
r=$(printf '%s' "$MIDDLE" | FABLE_JEV_MODE=off python3 "$T/noadapter/fable-route.py" route)
check "off mode works with jev_route.py deleted" '[ "$(field "$r" actual_route)" = terra_low ]' "$r"
r=$(printf '%s' "$MIDDLE" | FABLE_JEV_MODE=shadow python3 "$T/noadapter/fable-route.py" route 2>/dev/null)
check "adapter missing in shadow -> fallback adapter_missing" '[ "$(field "$r" jev_reason)" = adapter_missing ] && [ "$(field "$r" actual_route)" = terra_low ]' "$r"
r=$(route bogus "$MIDDLE")
check "unknown FABLE_JEV_MODE is treated as off" '[ "$(field "$r" jev_mode)" = off ] && [ ! -e "$STUB_JEV_MARK" ]' "$r"
PATH="$BASE"
r=$(printf '%s' "$MIDDLE" | python3 "$S/fable-route.py" route 2>/dev/null)
check "unset FABLE_JEV_MODE defaults to shadow" '[ "$(field "$r" jev_mode)" = shadow ]' "$r"
check "default shadow without a Jev backend falls back and keeps the route" '[ "$(field "$r" jev_status)" = fallback ] && [ "$(field "$r" jev_reason)" = executable_missing ] && [ "$(field "$r" actual_route)" = terra_low ] && [ "$(field "$r" decided_by)" = legacy ]' "$r"
check "no backend: Jev read nothing, so no jev_input is logged" '! last_line | grep -q "\"jev_input\""' "$(last_line)"
PATH="$JEVBIN:$BASE"

echo "Jev shadow"
reset_jev; export STUB_CHOICE=luna_low STUB_CONF=0.91
r=$(route shadow "$MIDDLE")
check "Jev's choice does not change the actual route" '[ "$(field "$r" actual_route)" = terra_low ] && [ "$(field "$r" decided_by)" = legacy ]' "$r"
row=$(last_line)
check "ledger keeps legacy, jev route, confidence and actual" '[ "$(field "$row" legacy_route)|$(field "$row" jev_route)|$(field "$row" jev_confidence)|$(field "$row" actual_route)|$(field "$row" jev_status)" = "terra_low|luna_low|0.91|terra_low|shadow" ]' "$row"
check "shadow records whether active would have accepted it" '[ "$(field "$row" jev_would_accept)" = True ]' "$row"
r=$(STUB_CONF=0.4 route shadow "$MIDDLE")
check "shadow low confidence: would_accept false, reason low_confidence" '[ "$(field "$r" jev_would_accept)" = False ] && [ "$(field "$r" jev_reason)" = low_confidence ]' "$r"

echo "Jev active"
reset_jev; export STUB_CHOICE=luna_low STUB_CONF=0.91
r=$(route active "$MIDDLE")
check "confident Jev route is adopted" '[ "$(field "$r" actual_route)" = luna_low ] && [ "$(field "$r" decided_by)" = jev ] && [ "$(field "$r" effort)" = low ]' "$r"
r=$(STUB_CONF=0.79 route active "$MIDDLE")
check "low confidence -> deterministic route" '[ "$(field "$r" actual_route)" = terra_low ] && [ "$(field "$r" jev_status)/$(field "$r" jev_reason)" = fallback/low_confidence ]' "$r"
r=$(STUB_CONF=0.99 FABLE_JEV_MIN_CONFIDENCE=abc route active "$MIDDLE")
check "invalid min confidence rejects even 0.99" '[ "$(field "$r" actual_route)" = terra_low ] && [ "$(field "$r" jev_reason)" = low_confidence ]' "$r"
r=$(PATH="$BASE" route active "$MIDDLE")
check "Jev unavailable -> fallback executable_missing" '[ "$(field "$r" actual_route)" = terra_low ] && [ "$(field "$r" jev_reason)" = executable_missing ]' "$r"
r=$(STUB_JEV=malformed route active "$MIDDLE")
check "malformed response -> fallback malformed" '[ "$(field "$r" actual_route)" = terra_low ] && [ "$(field "$r" jev_reason)" = malformed ]' "$r"
r=$(STUB_JEV=noconf route active "$MIDDLE")
check "missing confidence -> fallback no_confidence" '[ "$(field "$r" actual_route)" = terra_low ] && [ "$(field "$r" jev_reason)" = no_confidence ]' "$r"
r=$(STUB_CHOICE=gpt_ultra route active "$MIDDLE")
check "unexpected choice -> fallback unknown_choice" '[ "$(field "$r" actual_route)" = terra_low ] && [ "$(field "$r" jev_reason)" = unknown_choice ]' "$r"
t0=$(date +%s); r=$(STUB_JEV=sleep FABLE_JEV_TIMEOUT=1 route active "$MIDDLE"); t1=$(date +%s)
check "timeout -> fallback timeout, bounded wait" '[ "$(field "$r" jev_reason)" = timeout ] && [ $((t1 - t0)) -lt 5 ] && [ "$(field "$r" actual_route)" = terra_low ]' "$r"
r=$(STUB_JEV=exit:4 route active "$MIDDLE")
check "semdecide provider/network failure -> fallback provider_error" '[ "$(field "$r" jev_reason)" = provider_error ] && [ "$(field "$r" actual_route)" = terra_low ]' "$r"
r=$(STUB_JEV=exit:3 FABLE_JEV_BACKEND=jev-cli route active "$MIDDLE")
check "jev-cli auth failure -> fallback auth" '[ "$(field "$r" jev_reason)" = auth ]' "$r"
r=$(STUB_JEV=exit:4 FABLE_JEV_BACKEND=jev-cli route active "$MIDDLE")
check "jev-cli network failure -> fallback network" '[ "$(field "$r" jev_reason)" = network ]' "$r"
r=$(FABLE_JEV_BACKEND=jev-cli route active "$MIDDLE")
check "jev-cli backend accepted when confident" '[ "$(field "$r" actual_route)" = luna_low ] && [ "$(field "$r" jev_backend)" = jev-cli ]' "$r"
reset_jev; export STUB_CHOICE=sol_medium STUB_CONF=0.9
r=$(route active '{"objective":"Rework cache invalidation across three services","file_count":6,"multi_component":true,"verification_available":true,"prior_failures":1}')
check "after one failure a confident Jev cannot pick sol_medium" '[ "$(field "$r" actual_route)|$(field "$r" jev_reason)" = "terra_low|unknown_choice" ]' "$r"
for alias in sol_medium sol_high; do for fails in 0 1 2; do
  : >"$T/refused-ledger"
  r=$(FABLE_LEDGER="$T/refused-ledger" route off "{\"file_count\":4,\"multi_component\":true,\"verification_available\":true,\"prior_failures\":$fails}" --route $alias); rc=$?
  check "--route $alias after $fails failure(s) stops: exit 2, no lane_args, no ledger line" '[ $rc -eq 2 ] && [ "$(field "$r" event)" = refused ] && [ "$(field "$r" override_rejected)" = sol_medium_failover_only ] && ! grep -q lane_args <<<"$r" && [ ! -s "$T/refused-ledger" ]' "$r"
done; done
if route off '{}' --route luna_high >"$T/invalid-route.out" 2>&1; then
  check "retired luna_high route is refused" false "unexpected success"
else
  check "retired luna_high route is refused" 'grep -q "invalid choice" "$T/stderr"' "$(cat "$T/invalid-route.out")"
fi
r=$(route off '{"file_count":4,"multi_component":true,"verification_available":true,"prior_failures":1}' --route neon_medium); rc=$?
check "one failure: neon_medium is still refused" '[ "$rc|$(field "$r" router_route)|$(field "$r" override_rejected)" = "2|terra_low|neon_medium_needs_two_failures" ]' "$r"
r=$(route off '{"file_count":1,"verification_available":true,"prior_failures":1}' --route terra_medium)
check "eligible terra_medium retry uses Terra medium deep_worker" '[ "$(field "$r" actual_route)|$(field "$r" model)|$(field "$r" effort)|$(field "$r" role)" = "terra_medium|gpt-6.1-terra|medium|deep_worker" ]' "$r"
r=$(route off '{"file_count":1,"verification_available":true}' --route terra_medium); rc=$?
check "ineligible terra_medium is refused" '[ "$rc|$(field "$r" router_route)|$(field "$r" override_rejected)" = "2|terra_low|terra_medium_ineligible" ] && ! grep -q lane_args <<<"$r"' "$r"
printf '%s' '{"file_count":1,"verification_available":true,"prior_failures":1}' | python3 "$S/fable-route.py" route --route luna_max >/dev/null 2>&1; rc=$?
check "--route luna_max is refused as an unknown route" '[ $rc -ne 0 ]'


echo "Hard rules outrank Jev"
reset_jev; export STUB_CHOICE=luna_low STUB_CONF=0.99
RISKY='{"objective":"Rotate session tokens","file_count":3,"security_sensitive":true,"verification_available":true}'
r=$(route active "$RISKY")
check "security-sensitive floor skips Jev as a single option" '[ "$(field "$r" jev_status)|$(field "$r" skip_reason)|$(field "$r" actual_route)" = "skipped|single_option|terra_low" ] && [ ! -e "$STUB_JEV_MARK" ]' "$r"
r=$(route active '{"objective":"x","file_count":2,"verification_available":true,"prior_failures":1}')
check "one prior failure raises the floor above luna_low" '[ "$(field "$r" actual_route)" = terra_low ] && [ "$(field "$r" floor)" = terra_low ]' "$r"
reset_jev
r=$(route active '{"file_count":1,"mechanical":true,"verification_available":true}')
check "mechanical one-file uses Luna low default_worker" '[ "$(field "$r" actual_route)|$(field "$r" model)|$(field "$r" effort)|$(field "$r" role)|$(field "$r" rule)" = "luna_low|gpt-6-luna|low|default_worker|mechanical_one_file" ]' "$r"
check "obvious one-file mechanical case skips Jev without single_option reason" '[ "$(field "$r" actual_route)/$(field "$r" jev_status)" = luna_low/skipped ] && [ -z "$(field "$r" skip_reason)" ] && [ ! -e "$STUB_JEV_MARK" ]' "$r"
r=$(route active '{"file_count":3,"prior_failures":2,"verification_available":true}')
check "two failures -> neon_medium (codex-implementer, gemini-4-neon, medium, agy), Jev skipped" '[ "$(field "$r" actual_route)/$(field "$r" lane)/$(field "$r" model)/$(field "$r" effort)" = neon_medium/codex-implementer/gemini-4-neon/medium ] && grep -q -- "--engine agy" <<<"$(field "$r" lane_args)" && [ "$(field "$r" jev_status)" = skipped ] && [ ! -e "$STUB_JEV_MARK" ]' "$r"
r=$(route active '{"file_count":3,"context_bound":true}')
check "context-bound -> self" '[ "$(field "$r" actual_route)" = self ]' "$r"
r=$(route off "$RISKY" --route luna_low); rc=$?
check "caller override below the risk floor is refused" '[ "$rc|$(field "$r" router_route)|$(field "$r" override_rejected)" = "2|terra_low|below_risk_floor" ] && ! grep -q lane_args <<<"$r"' "$r"
r=$(route off '{"file_count":2,"schema_change":true,"verification_available":true}')
check "schema change asks for a fable-advisor consult first" '[ "$(field "$r" consult_first)" = fable-advisor ]' "$r"
reset_jev; export STUB_CHOICE=luna_low STUB_CONF=0.91
r=$(route active '{"file_count":9,"interface_change":true,"multi_component":true,"verification_available":true}')
check "interface/multi-component work cannot be sent to luna_low by Jev" '[ "$(field "$r" actual_route)/$(field "$r" floor)" = terra_low/terra_low ]' "$r"
r=$(route active '{"objective":"unknown size","verification_available":true}')
check "unknown file_count keeps the floor at terra_low" '[ "$(field "$r" actual_route)" = terra_low ]' "$r"
r=$(route off '{"file_count":3,"prior_failures":2,"verification_available":true}' --route terra_low); rc=$?
check "after two failures an override below the escalation tier is refused" '[ "$rc|$(field "$r" router_route)|$(field "$r" override_rejected)" = "2|neon_medium|below_risk_floor" ] && ! grep -q lane_args <<<"$r"' "$r"
r=$(route off '{"file_count":3,"prior_failures":2,"verification_available":true}' --route self); rc=$?
check "after two failures --route self is refused too" '[ "$rc|$(field "$r" router_route)|$(field "$r" override_rejected)" = "2|neon_medium|below_risk_floor" ] && ! grep -q lane_args <<<"$r"' "$r"
r=$(route off "$MIDDLE" --route self)
check "--route self is honoured otherwise" '[ "$(field "$r" actual_route)" = self ]' "$r"
reset_jev; export STUB_CHOICE=gpt_ultra STUB_CONF=0.9
r=$(route shadow "$MIDDLE")
check "shadow keeps an off-list Jev answer visible in the ledger" '[ "$(field "$r" jev_route)/$(field "$r" jev_reason)" = gpt_ultra/unknown_choice ] && [ "$(field "$r" actual_route)" = terra_low ]' "$r"
r=$(FABLE_JEV_TIMEOUT=inf route active "$MIDDLE")
check "unbounded FABLE_JEV_TIMEOUT is clamped, routing continues" '[ -n "$(field "$r" actual_route)" ] && grep -q "FABLE_JEV_TIMEOUT" "$T/stderr"' "$r"

echo "Jev input is minimal"
reset_jev; export STUB_CHOICE=terra_low STUB_CONF=0.9
long=$(python3 -c 'print("x"*2000)')
route active "{\"objective\":\"$long\",\"file_count\":4,\"verification_available\":true,\"diff\":\"SECRET_DIFF\",\"context_bound\":false}" >/dev/null
sent=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["stdin"])' "$STUB_JEV_LOG")
check "unknown keys (a pasted diff) never reach Jev" '! grep -q SECRET_DIFF <<<"$sent"' "$sent"
check "Claude-side flags are not sent" '! grep -q context_bound <<<"$sent"' "$sent"
check "objective truncated, state well under 2 KB" '[ ${#sent} -lt 600 ]' "${#sent} bytes"
same_input() {  # the row's jev_input is exactly the state the stub read on stdin — no key more, none less
  python3 -c 'import json,sys; row=json.loads(sys.argv[1]); sent=json.loads(json.load(open(sys.argv[2]))["stdin"])
sys.exit(0 if isinstance(row.get("jev_input"), dict) and row["jev_input"] == sent else 1)' "$1" "$STUB_JEV_LOG"
}
check "active: the decision row logs the state Jev received as jev_input" 'same_input "$(last_line)"' "$(last_line)"
check "the pasted diff and rule-only flags are not logged either" '! last_line | grep -qE "SECRET_DIFF|\"diff\"|context_bound"' "$(last_line)"
reset_jev; export STUB_CHOICE=terra_low STUB_CONF=0.9
r=$(route shadow '{"objective":"Split the parser","file_count":5,"verification_available":true,"below_spawn_floor":false,"notes":"PASTED"}')
check "shadow: jev_input matches what Jev received, and the route is unchanged" 'same_input "$(last_line)" && [ "$(field "$r" actual_route)|$(field "$r" jev_status)" = "terra_low|shadow" ]' "$(last_line)"
check "shadow: unknown and rule-only keys never reach jev_input" '! last_line | grep -qE "PASTED|\"notes\"|below_spawn_floor"' "$(last_line)"
reset_jev
route shadow '{"file_count":1,"mechanical":true,"verification_available":true}' >/dev/null
check "a rule-decided row (Jev skipped) has no jev_input" '[ "$(field "$(last_line)" jev_status)" = skipped ] && ! last_line | grep -q "\"jev_input\"" && [ ! -e "$STUB_JEV_MARK" ]' "$(last_line)"
route off '{"objective":"Split the parser","file_count":5,"multi_component":true,"verification_available":true}' >/dev/null
check "off mode: the same ambiguous task logs no jev_input" '! last_line | grep -q "\"jev_input\"" && [ ! -e "$STUB_JEV_MARK" ]' "$(last_line)"
reset_jev; export STUB_CHOICE=claude_opus_high STUB_CONF=0.9
route shadow '{"file_count":6,"multi_component":true,"verification_available":true,"prior_failures":1}' >/dev/null
rep=$(python3 "$S/routing-report.py" --json)
check "report breaks Jev's recommendations down by the input it saw" 'python3 -c "
import json,sys; b=json.loads(sys.argv[1])[\"current_policy\"][\"jev\"][\"recommendation_by_input\"]
assert b[\"multi_component\"][\"true\"].get(\"claude_opus_high\",0)>=1, b
assert b[\"file_count\"][\"4+\"] and \"absent\" in b[\"prior_failures\"], b
assert set(b)=={\"prior_failures\",\"file_count\",\"multi_component\",\"interface_change\"}, b
" "$rep"' "$rep"

echo "5.8 routing policy: Terra medium, Opus, Fable"
NARROW='{"objective":"Fix rounding in the price formatter","file_count":2,"verification_available":true,"prior_failures":1}'
offered() { python3 -c 'import json,sys; a=json.load(open(sys.argv[1]))["argv"]; print(" ".join(x.split("=")[0] for x in a if "=" in x and not x.startswith("-")))' "$STUB_JEV_LOG"; }
reset_jev
r=$(route off "$NARROW")
check "first failure + narrow + verification: terra_medium eligible, deterministic stays terra_low" '[ "$(field "$r" terra_medium_eligible)|$(field "$r" legacy_route)|$(field "$r" actual_route)|$(field "$r" rule)" = "True|terra_low|terra_low|retry" ]' "$r"
check "off mode on a terra_medium-eligible task: Jev never called, no jev fields" '[ ! -e "$STUB_JEV_MARK" ] && ! last_line | grep -qE "\"jev_(status|route|confidence|reason|backend|latency_ms|would_accept|input)\""' "$(last_line)"
reset_jev; export STUB_CHOICE=terra_medium STUB_CONF=0.9
r=$(route shadow "$NARROW")
check "shadow: Jev's terra_medium is logged, the route does not change" '[ "$(field "$r" jev_route)|$(field "$r" jev_status)|$(field "$r" jev_would_accept)|$(field "$r" actual_route)|$(field "$r" effort)" = "terra_medium|shadow|True|terra_low|low" ]' "$r"
check "after one failure Jev is offered terra_low, terra_medium, claude_opus_high — never Fable" '[ "$(offered)" = "terra_low terra_medium claude_opus_high" ]' "$(offered)"
r=$(route active "$NARROW")
check "active + confident + eligible: terra_medium adopted (gpt-6.1-terra at medium)" '[ "$(field "$r" actual_route)|$(field "$r" decided_by)|$(field "$r" model)|$(field "$r" effort)" = "terra_medium|jev|gpt-6.1-terra|medium" ]' "$r"
r=$(STUB_CONF=0.6 route active "$NARROW")
check "active + low confidence: terra_medium not adopted" '[ "$(field "$r" actual_route)|$(field "$r" jev_reason)" = "terra_low|low_confidence" ]' "$r"
for broad in '"multi_component":true' '"interface_change":true' '"security_sensitive":true' '"file_count":6'; do
  st=$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); d.update(json.loads("{"+sys.argv[2]+"}")); print(json.dumps(d))' "$NARROW" "$broad")
  r=$(STUB_CONF=0.99 route active "$st")
  check "first failure + $broad: terra_medium not eligible, not offered, not adopted at 0.99" '[ -z "$(field "$r" terra_medium_eligible)" ] && [ "$(field "$r" actual_route)" = terra_low ] && [ "$(field "$r" jev_reason)" = unknown_choice ] && ! grep -qw terra_medium <<<"$(offered)"' "$r"
done
r=$(route active '{"file_count":1,"verification_available":true,"prior_failures":1}' --route terra_medium)
check "caller may pick terra_medium for an eligible retry" '[ "$(field "$r" actual_route)|$(field "$r" decided_by)|$(field "$r" effort)" = "terra_medium|caller|medium" ]' "$r"
r=$(route off "$MIDDLE" --route terra_medium); rc=$?
check "first attempt: caller --route terra_medium is refused (terra_medium_ineligible)" '[ "$rc|$(field "$r" router_route)|$(field "$r" override_rejected)" = "2|terra_low|terra_medium_ineligible" ] && ! grep -q lane_args <<<"$r"' "$r"
r=$(route off '{"file_count":2,"verification_available":true,"prior_failures":1,"multi_component":true}' --route terra_medium); rc=$?
check "broad retry: caller --route terra_medium is refused" '[ "$rc|$(field "$r" router_route)|$(field "$r" override_rejected)" = "2|terra_low|terra_medium_ineligible" ] && ! grep -q lane_args <<<"$r" && grep -q "REFUSED: --route terra_medium" <<<"$r"' "$r"
reset_jev; export STUB_CHOICE=terra_medium STUB_CONF=0.99
r=$(route active "$MIDDLE")
check "first attempt: Jev is offered luna_low/terra_low only; sol_medium and terra_medium refused" '[ "$(offered)" = "luna_low terra_low" ] && [ "$(field "$r" actual_route)|$(field "$r" jev_reason)" = "terra_low|unknown_choice" ]' "$r $(offered)"
reset_jev; export STUB_CHOICE=luna_low STUB_CONF=0.9
r=$(route shadow '{"file_count":4,"verification_available":true}')
check "first attempt with luna_low floor offers exactly luna_low/terra_low" '[ "$(offered)" = "luna_low terra_low" ]' "$(offered)"
reset_jev
r=$(route shadow '{"file_count":4,"multi_component":true,"verification_available":true}')
check "first attempt with terra_low floor skips Jev as single_option" '[ "$(field "$r" jev_status)|$(field "$r" skip_reason)|$(field "$r" actual_route)|$(field "$r" decided_by)" = "skipped|single_option|terra_low|legacy" ] && [ ! -e "$STUB_JEV_MARK" ]' "$r"
r=$(STUB_CHOICE=claude_opus_high route active "$MIDDLE")
check "first attempt: Jev cannot send work to Opus" '[ "$(field "$r" actual_route)|$(field "$r" jev_reason)" = "terra_low|unknown_choice" ]' "$r"
r=$(STUB_CHOICE=claude_opus_high route active '{"file_count":6,"multi_component":true,"verification_available":true,"prior_failures":1}')
check "after one failure a confident Jev may escalate to claude_opus_high" '[ "$(field "$r" actual_route)|$(field "$r" model)|$(field "$r" effort)" = "claude_opus_high|opus|high" ]' "$r"
r=$(STUB_CHOICE=terra_low route active '{"file_count":3,"prior_failures":2,"verification_available":true}')
check "two failures: a confident Jev cannot pull the hard-rule route down" '[ "$(field "$r" actual_route)|$(field "$r" jev_status)" = "neon_medium|skipped" ]' "$r"
reset_jev
r=$(route active '{"file_count":3,"prior_failures":3,"verification_available":true}')
check "three failures -> consult_first fable-advisor, implementation stays claude_opus_high" '[ "$(field "$r" consult_first)|$(field "$r" consult_reason)|$(field "$r" actual_route)" = "fable-advisor|failed_three_times|claude_opus_high" ] && [ ! -e "$STUB_JEV_MARK" ]' "$r"
r=$(route active '{"file_count":3,"verification_available":true,"architectural_deadlock":true}')
check "architectural_deadlock -> consult_first fable-advisor, Jev skipped" '[ "$(field "$r" consult_first)|$(field "$r" consult_reason)|$(field "$r" jev_status)|$(field "$r" actual_route)" = "fable-advisor|architectural_deadlock|skipped|claude_opus_high" ]' "$r"
r=$(route active '{"file_count":3,"verification_available":true,"prior_failures":1,"opus_failed":true}')
check "opus_failed -> consult_first fable-advisor" '[ "$(field "$r" consult_first)|$(field "$r" consult_reason)" = "fable-advisor|opus_failed" ] && [ -z "$(field "$r" terra_medium_eligible)" ]' "$r"
r=$(route active '{"file_count":3,"verification_available":true,"judgment_dominated":true}')
check "judgment_dominated -> claude_opus_high by rule, no Fable consult" '[ "$(field "$r" actual_route)|$(field "$r" rule)|$(field "$r" jev_status)" = "claude_opus_high|judgment_dominated|skipped" ] && [ -z "$(field "$r" consult_first)" ]' "$r"
r=$(route off '{"file_count":3,"prior_failures":2,"verification_available":true}')
check "two failures alone do not force a Fable consult" '[ -z "$(field "$r" consult_first)" ]' "$r"
check "Fable is not an implementation route: not in ROUTE_OPTIONS, not a --route choice" 'python3 -c "
import importlib.util,sys; sp=importlib.util.spec_from_file_location(\"fr\",\"$S/fable-route.py\"); m=importlib.util.module_from_spec(sp); sp.loader.exec_module(m)
assert not [k for k in list(m.ROUTE_OPTIONS)+list(m.ROUTES)+list(m.REVIEW_JEV_OPTIONS) if \"fable\" in k], m.ROUTE_OPTIONS
assert set(m.REVIEW_JEV_OPTIONS)=={\"self_review\",\"opus_review\"}
"'
printf '%s' "$MIDDLE" | python3 "$S/fable-route.py" route --route claude_fable >/dev/null 2>"$T/stderr"; rc=$?
check "--route claude_fable is refused with a pointer to its replacement" '[ $rc -eq 2 ] && grep -q claude_opus_high "$T/stderr"' "$(cat "$T/stderr")"
r=$(route off "$MIDDLE")
check "every new decision carries policy_version 5.12.0" '[ "$(field "$r" policy_version)" = 5.12.0 ] && [ "$(field "$(last_line)" policy_version)" = 5.12.0 ]' "$r"
reset_jev; export STUB_CHOICE=terra_low STUB_CONF=0.9
route active '{"file_count":2,"verification_available":true,"prior_failures":1,"opus_failed":false,"architectural_deadlock":false,"judgment_dominated":false}' >/dev/null
sent=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["stdin"])' "$STUB_JEV_LOG")
check "rule-only consult flags are never sent to Jev" '! grep -qE "opus_failed|architectural_deadlock|judgment_dominated" <<<"$sent"' "$sent"

echo "Review gate"
reset_jev; export STUB_CHOICE=none STUB_CONF=0.99
review() { printf '%s' "$2" | FABLE_JEV_MODE=$1 python3 "$S/fable-route.py" review --id "${3:-}" 2>/dev/null; }
v=$(review active '{"file_count":3,"security_sensitive":true,"verification_passed":true}')
check "high-risk -> opus_review (opus-reviewer, opus, high); Jev never asked" '[ "$(field "$v" review)/$(field "$v" reviewer)/$(field "$v" reviewer_model)/$(field "$v" reviewer_effort)" = opus_review/opus-reviewer/opus/high ] && [ ! -e "$STUB_JEV_MARK" ]' "$v"
v=$(review active '{"file_count":1,"mechanical":true,"verification_passed":true}')
check "one-file mechanical + passing verification -> none" '[ "$(field "$v" review)" = none ]' "$v"
v=$(review off '{"file_count":3,"verification_passed":true}')
check "ordinary change -> self_review (off)" '[ "$(field "$v" review)" = self_review ]' "$v"
v=$(STUB_CHOICE=opus_review STUB_CONF=0.95 review active '{"file_count":3,"lines_changed":240,"verification_passed":true}')
check "ambiguous middle: confident Jev escalates to opus_review" '[ "$(field "$v" review)/$(field "$v" review_decided_by)/$(field "$v" reviewer)" = opus_review/jev/opus-reviewer ]' "$v"
v=$(STUB_CHOICE=opus_review STUB_CONF=0.5 review active '{"file_count":3,"verification_passed":true}')
check "ambiguous middle: unsure Jev -> self_review" '[ "$(field "$v" review)" = self_review ] && [ "$(field "$v" jev_reason)" = low_confidence ]' "$v"
v=$(review active '{"file_count":1,"mechanical":true,"verification_passed":false}')
check "failing verification never gets review none" '[ "$(field "$v" review)" = self_review ]' "$v"
STUB_CHOICE=none STUB_CONF=0.99 v=$(review active '{"file_count":60,"lines_changed":4000,"verification_passed":true}')
check "Jev can never skip review (none is not offered in the middle)" '[ "$(field "$v" review)" = self_review ] && [ "$(field "$v" jev_reason)" = unknown_choice ]' "$v"
v=$(review active '{"file_count":2,"verification_passed":true,"attempts":3}')
check "resisted two attempts -> opus_review by rule" '[ "$(field "$v" review)/$(field "$v" review_decided_by)" = opus_review/rule ]' "$v"
v=$(review off '{"file_count":1,"mechanical":true,"verification_passed":true,"silence_gap":2}')
check "a silence gap rules out review none" '[ "$(field "$v" review)" = self_review ]' "$v"
reset_jev
v=$(review active '{"file_count":3,"verification_passed":true,"lane_disagreement":true}')
check "lane/model disagreement -> fable_review (exceptional) by rule" '[ "$(field "$v" review)|$(field "$v" review_decided_by)|$(field "$v" reviewer)|$(field "$v" reviewer_model)" = "fable_review|rule|fable-advisor|claude-fable-5-2" ] && [ ! -e "$STUB_JEV_MARK" ]' "$v"
v=$(review off '{"file_count":3,"schema_change":true,"verification_passed":true,"architectural_deadlock":true}')
check "architectural deadlock outranks high risk: fable_review" '[ "$(field "$v" review)" = fable_review ] && grep -q "exceptional:architectural_deadlock" <<<"$(field "$v" rule)"' "$v"
v=$(review off '{"file_count":3,"irreversible":true,"verification_passed":true,"opus_review_inconclusive":true}')
check "an inconclusive Opus review escalates to fable_review" '[ "$(field "$v" review)" = fable_review ]' "$v"
v=$(review off '{"file_count":3,"irreversible":true,"verification_passed":true}')
check "high risk alone is opus_review, not Fable" '[ "$(field "$v" review)" = opus_review ]' "$v"
reset_jev; export STUB_CHOICE=fable_review STUB_CONF=0.99
v=$(review active '{"file_count":5,"lines_changed":900,"verification_passed":true}')
check "Jev review options are self_review/opus_review only" '[ "$(offered)" = "self_review opus_review" ]' "$(offered)"
check "Jev cannot choose fable_review, even at 0.99" '[ "$(field "$v" review)|$(field "$v" jev_reason)" = "self_review|unknown_choice" ]' "$v"
v=$(STUB_CHOICE=opus_review review shadow '{"file_count":5,"lines_changed":900,"verification_passed":true}')
check "shadow review: Jev's opus_review is logged, review stays self_review" '[ "$(field "$v" review)|$(field "$v" jev_route)|$(field "$v" jev_status)|$(field "$v" policy_version)" = "self_review|opus_review|shadow|5.12.0" ]' "$v"

echo "Ledger and report"
reset_jev; export STUB_CHOICE=luna_low STUB_CONF=0.91
r=$(route shadow "$MIDDLE" --task "retry handling"); id=$(field "$r" id)
review off '{"file_count":4,"verification_passed":true}' "$id" >/dev/null
o=$(python3 "$S/fable-route.py" outcome --id "$id" --outcome success --attempts 1 --duration 180)
check "outcome row joins decision and review" '[ "$(field "$o" legacy_route)|$(field "$o" jev_route)|$(field "$o" review)|$(field "$o" duration_s)|$(field "$o" model)" = "terra_low|luna_low|self_review|180.0|gpt-6.1-terra" ]' "$o"
echo '{"ts":"2026-08-01T00:00:00Z","task":"old","class":"implement","lane":"codex-implementer","reason":"none","outcome":"success","attempts":1,"duration_s":60}' >> "$FABLE_LEDGER"
rep=$(python3 "$S/routing-report.py" 2>&1)
check "report runs and shows agreement, buckets, route stats" 'grep -q agreement_with_legacy <<<"$rep" && grep -q confidence_buckets <<<"$rep" && grep -q by_route <<<"$rep"' "$rep"
check "report reads pre-5.1 ledger lines" 'grep -q pre_5_1_records <<<"$rep"' "$rep"
j=$(python3 "$S/routing-report.py" --json)
check "report --json is valid JSON" 'python3 -c "import json,sys; json.loads(sys.argv[1])" "$j"'
{ echo '{"event":"decision","id":"x1","jev_route":"luna_low","jev_confidence":null,"legacy_route":"terra_low"}'
  echo '{"event":"decision","id":"x2","jev_route":"luna_low","jev_confidence":"high"}'
  echo '{"event":"outcome","id":["a"],"attempts":"2","outcome":"success"}'
  echo '{"event":"outcome","id":"x3","attempts":true,"jev_mode":["weird"]}'
  echo '[1,2,3]'; echo '"a string"'; printf '\xff\xfe broken utf8\n'; } >> "$FABLE_LEDGER"
python3 "$S/routing-report.py" >/dev/null 2>"$T/rep-err"; rc=$?
check "report survives malformed ledger rows" '[ $rc -eq 0 ]' "$(cat "$T/rep-err")"
o=$(python3 "$S/fable-route.py" outcome --id "$id" --outcome retry --attempts 2 2>&1); rc=$?
check "outcome still records against a malformed ledger" '[ $rc -eq 0 ] && [ "$(field "$o" legacy_route)" = terra_low ]' "$o"
check "an outcome inherits its decision's policy_version" '[ "$(field "$o" policy_version)" = 5.12.0 ]' "$o"
echo '{"event":"decision","id":"pre54","legacy_route":"claude_fable","actual_route":"claude_fable","lane":"implementer","model":"fable"}' >> "$FABLE_LEDGER"
o=$(python3 "$S/fable-route.py" outcome --id pre54 --outcome success 2>&1)
check "an outcome on a pre-5.4 decision stays unversioned (historical), route kept" '[ -z "$(field "$o" policy_version)" ] && [ "$(field "$o" actual_route)" = claude_fable ]' "$o"
rep=$(python3 "$S/routing-report.py" --json)
check "the live ledger report keeps the pre-5.4 claude_fable row out of current_policy" 'python3 -c "
import json,sys; d=json.loads(sys.argv[1])
assert \"claude_fable\" not in d[\"current_policy\"][\"route_distribution\"] and d[\"by_policy_version\"][\"pre-5.4\"][\"route_distribution\"][\"claude_fable\"]>=1
" "$rep"' "$rep"

echo "Report: policy versions are never mixed"
MIX="$T/mixed.jsonl"
{ # v5.3-era rows: no policy_version, the retired claude_fable route and Fable reviews
  echo '{"event":"decision","id":"old1","legacy_route":"terra_low","actual_route":"terra_low","jev_mode":"shadow","jev_status":"shadow","jev_route":"sol_medium","jev_confidence":0.9,"jev_would_accept":true,"lane":"codex-implementer","model":"gpt-6-luna","effort":"high"}'
  echo '{"event":"attempt","id":"old1","lane_status":"ok","duration_s":100,"model":"gpt-6-luna","effort":"high"}'
  echo '{"event":"attempt","id":"old1","policy_version":"5.4.0","lane_status":"ok","duration_s":50,"model":"gpt-6-luna","effort":"high"}'
  echo '{"event":"outcome","id":"old1","actual_route":"terra_low","jev_status":"shadow","jev_route":"sol_medium","outcome":"success","attempts":1}'
  echo '{"event":"decision","id":"old2","legacy_route":"claude_fable","actual_route":"claude_fable","jev_mode":"shadow","jev_status":"skipped","lane":"implementer","model":"fable"}'
  echo '{"event":"outcome","id":"old2","actual_route":"claude_fable","outcome":"success","attempts":1,"duration_s":900}'
  echo '{"event":"decision","id":"old3","legacy_route":"terra_low","actual_route":"terra_low","jev_mode":"shadow","jev_status":"shadow","jev_route":"terra_low","jev_confidence":0.95}'
  echo '{"event":"review","id":"old2","legacy_review":"fable_review","review":"fable_review","rule":"high_risk:schema_change"}'
  # v5.4 rows
  echo '{"event":"decision","id":"new1","policy_version":"5.4.0","legacy_route":"terra_low","actual_route":"terra_low","jev_mode":"shadow","jev_status":"shadow","jev_route":"terra_medium","jev_confidence":0.85,"jev_would_accept":true,"terra_medium_eligible":true,"lane":"codex-implementer","model":"gpt-6-luna","effort":"high"}'
  echo '{"event":"attempt","id":"new1","policy_version":"5.4.0","lane_status":"error","duration_s":200,"model":"gpt-6-luna","effort":"high"}'
  echo '{"event":"attempt","id":"new1","policy_version":"5.4.0","lane_status":"ok","duration_s":300,"model":"gpt-6-luna","effort":"high"}'
  echo '{"event":"decision","id":"new2","policy_version":"5.4.0","legacy_route":"terra_low","actual_route":"terra_medium","decided_by":"caller","jev_mode":"shadow","jev_status":"shadow","jev_route":"claude_opus_high","jev_confidence":0.7,"jev_would_accept":false,"lane":"codex-implementer","model":"gpt-6-luna","effort":"max"}'
  echo '{"event":"attempt","id":"new2","policy_version":"5.4.0","lane_status":"timeout","duration_s":570,"model":"gpt-6-luna","effort":"max"}'
  echo '{"event":"attempt","id":"new2","policy_version":"5.4.0","lane_status":"ok","duration_s":400,"model":"gpt-6-luna","effort":"max"}'
  echo '{"event":"outcome","id":"new2","policy_version":"5.4.0","actual_route":"terra_medium","jev_status":"shadow","jev_route":"claude_opus_high","outcome":"success","attempts":2,"duration_s":970}'
  echo '{"event":"decision","id":"new3","policy_version":"5.4.0","legacy_route":"terra_low","actual_route":"sol_medium","backfilled":true,"jev_mode":"shadow","jev_status":"shadow","jev_route":"sol_medium","jev_confidence":0.9,"lane":"codex-implementer","model":"gpt-6-sol","effort":"high"}'
  echo '{"event":"attempt","id":"new3","policy_version":"5.4.0","unrouted":true,"lane_status":"ok","duration_s":120,"model":"gpt-6-sol","effort":"high"}'
  echo '{"event":"decision","id":"new4","policy_version":"5.4.0","legacy_route":"claude_opus_high","actual_route":"claude_opus_high","rule":"failed_twice","jev_mode":"shadow","jev_status":"skipped","lane":"implementer","model":"opus","effort":"high"}'
  echo '{"event":"outcome","id":"new4","policy_version":"5.4.0","actual_route":"claude_opus_high","outcome":"success","attempts":1,"duration_s":600}'
  echo '{"event":"review","id":"new4","policy_version":"5.4.0","legacy_review":"opus_review","review":"opus_review","rule":"resisted_two_attempts"}'
  echo '{"event":"attempt","id":"unrouted-1-2","policy_version":"5.4.0","unrouted":true,"lane_status":"ok","duration_s":30,"model":"gpt-6-luna","effort":"xhigh"}'
  # v5.5 rows: the current policy, which must not absorb any 5.4 evidence
  echo '{"event":"decision","id":"n55","policy_version":"5.5.0","legacy_route":"claude_opus_high","actual_route":"claude_opus_high","jev_mode":"shadow","jev_status":"skipped","lane":"implementer","model":"opus","effort":"medium"}'
  echo '{"event":"outcome","id":"n55","policy_version":"5.5.0","actual_route":"claude_opus_high","model":"opus","effort":"medium","outcome":"success","attempts":1,"duration_s":300,"reviewer":"opus-reviewer","reviewer_model":"opus","reviewer_effort":"medium","review_verdict":"fix_first","review_findings":2}'
  echo '{"event":"decision","id":"n56","policy_version":"5.5.0","legacy_route":"terra_low","actual_route":"terra_low","jev_mode":"shadow","jev_status":"shadow","jev_route":"terra_low","jev_confidence":0.9,"lane":"codex-implementer","model":"gpt-6-luna","effort":"high"}'
  echo '{"event":"attempt","id":"n56","policy_version":"5.5.0","lane_status":"ok","verify":"fail","duration_s":90,"model":"gpt-6-luna","effort":"high"}'
  echo '{"event":"attempt","id":"n56","policy_version":"5.5.0","lane_status":"ok","verify":"pass","duration_s":60,"model":"gpt-6-luna","effort":"high"}'
  # v5.6 rows: current policy evidence, kept distinct from the 5.5 history
  echo '{"event":"decision","id":"n65","policy_version":"5.12.0","legacy_route":"claude_opus_high","actual_route":"claude_opus_high","jev_mode":"shadow","jev_status":"skipped","lane":"implementer","model":"opus","effort":"medium"}'
  echo '{"event":"outcome","id":"n65","policy_version":"5.12.0","actual_route":"claude_opus_high","model":"opus","effort":"medium","outcome":"success","attempts":1,"duration_s":300,"reviewer":"opus-reviewer","reviewer_model":"opus","reviewer_effort":"medium","review_verdict":"fix_first","review_findings":2}'
  echo '{"event":"decision","id":"n66","policy_version":"5.12.0","legacy_route":"terra_low","actual_route":"terra_low","jev_mode":"shadow","jev_status":"shadow","jev_route":"terra_low","jev_confidence":0.9,"lane":"codex-implementer","model":"gpt-6-luna","effort":"high"}'
  echo '{"event":"attempt","id":"n66","policy_version":"5.12.0","lane_status":"ok","verify":"fail","duration_s":90,"model":"gpt-6-luna","effort":"high"}'
  echo '{"event":"attempt","id":"n66","policy_version":"5.12.0","lane_status":"ok","verify":"pass","duration_s":60,"model":"gpt-6-luna","effort":"high"}'
} > "$MIX"
rep=$(python3 "$S/routing-report.py" --ledger "$MIX" --json 2>&1); rc=$?
check "report reads a mixed v5.3/v5.4/v5.5/v5.6 ledger (historical claude_fable rows included)" '[ $rc -eq 0 ]' "$rep"
check "policy_version_distribution separates pre-5.4, 5.4.0, 5.5.0 and 5.12.0" 'python3 -c "
import json,sys; d=json.loads(sys.argv[1]); p=d[\"policy_version_distribution\"]
assert p[\"decision\"]=={\"pre-5.4\":3,\"5.4.0\":4,\"5.5.0\":2,\"5.12.0\":2}, p
assert p[\"attempt\"]=={\"pre-5.4\":2,\"5.4.0\":6,\"5.5.0\":2,\"5.12.0\":2}, p   # a 5.3 decision keeps its late 5.4-stamped attempt
assert set(d[\"by_policy_version\"])=={\"pre-5.4\",\"5.4.0\",\"5.5.0\",\"5.12.0\"} and d[\"current_policy_version\"]==\"5.12.0\"
" "$rep"' "$rep"
check "headline Jev stats are current-policy only; every policy keeps its own section" 'python3 -c "
import json,sys; d=json.loads(sys.argv[1]); cur=d[\"current_policy\"]; c=d[\"by_policy_version\"][\"5.4.0\"]; old=d[\"by_policy_version\"][\"pre-5.4\"]
assert cur==d[\"by_policy_version\"][\"5.12.0\"] and cur[\"total_decisions\"]==2 and cur[\"jev\"][\"consulted\"]==1, cur[\"jev\"]
assert cur[\"jev\"][\"agreement_with_legacy\"]==1.0, cur[\"jev\"]
assert c[\"jev\"][\"consulted\"]==3 and old[\"jev\"][\"consulted\"]==2, (c[\"jev\"], old[\"jev\"])
assert c[\"jev\"][\"agreement_with_legacy\"]==0.0 and old[\"jev\"][\"agreement_with_legacy\"]==0.5, (c[\"jev\"], old[\"jev\"])
assert c[\"jev\"][\"jev_recommendation_distribution\"]=={\"terra_medium\":1,\"claude_opus_high\":1,\"sol_medium\":1}, c[\"jev\"]
assert \"claude_fable\" not in c[\"route_distribution\"] and old[\"route_distribution\"][\"claude_fable\"]==1
assert \"note\" in d[\"historical_all\"] and d[\"historical_all\"][\"total_decisions\"]==11
assert c[\"review\"][\"distribution\"]=={\"opus_review\":1} and old[\"review\"][\"distribution\"]=={\"fable_review\":1}
" "$rep"' "$rep"
check "5.5 report: acceptance pass rates, outcomes and review results per model/effort" 'python3 -c "
import json,sys; c=json.loads(sys.argv[1])[\"current_policy\"]
l=c[\"lane_attempts\"][\"by_route\"][\"terra_low\"]
assert l[\"verify_first_pass\"]==0.0 and l[\"verify_eventually_pass\"]==1.0, l
assert c[\"by_model_effort\"][\"gpt-6-luna/high\"][\"verify_pass_rate\"]==0.5, c[\"by_model_effort\"]
o=c[\"outcomes_by_model_effort\"][\"claude_opus_high opus/medium\"]
assert o[\"n\"]==1 and o[\"success_rate\"]==1.0, c[\"outcomes_by_model_effort\"]
r=c[\"review\"][\"results_by_reviewer\"][\"opus-reviewer opus/medium\"]
assert r[\"avg_findings\"]==2 and r[\"verdicts\"]=={\"fix_first\":1}, r
" "$rep"' "$rep"
check "shadow counterfactuals distinguish the new routes" 'python3 -c "
import json,sys; c=json.loads(sys.argv[1])[\"by_policy_version\"][\"5.4.0\"]; l=c[\"shadow_disagreement_lanes\"]
assert l[\"jev=terra_medium ran=terra_low\"][\"first_try_ok\"]==0.0 and l[\"jev=terra_medium ran=terra_low\"][\"retry_rate\"]==1.0, l
assert l[\"jev=terra_medium ran=terra_low\"][\"would_accept_in_active\"]==1, l
assert l[\"jev=claude_opus_high ran=terra_medium\"][\"timeout_rate\"]==1.0, l
assert \"jev=sol_medium ran=sol_medium\" not in l
assert c[\"shadow_disagreement_outcomes\"][\"jev=claude_opus_high ran=terra_medium\"][\"success_rate\"]==1.0
" "$rep"' "$rep"
check "route stats carry p50/p90/timeout; by_model_effort keeps real pairs" 'python3 -c "
import json,sys; c=json.loads(sys.argv[1])[\"by_policy_version\"][\"5.4.0\"]; r=c[\"lane_attempts\"][\"by_route\"]
assert r[\"terra_medium\"][\"p90_lane_s\"]==970 and r[\"terra_medium\"][\"timeout_rate\"]==1.0 and r[\"terra_low\"][\"p50_lane_s\"]==500, r
m=c[\"by_model_effort\"]
assert set(m)=={\"gpt-6-luna/high\",\"gpt-6-luna/max\",\"gpt-6-sol/high\",\"gpt-6-luna/xhigh\"}, m
assert m[\"gpt-6-luna/max\"][\"attempts\"]==2 and m[\"gpt-6-luna/max\"][\"p90_s\"]==570 and m[\"gpt-6-luna/max\"][\"timeout_rate\"]==0.5, m
assert c[\"by_route\"][\"claude_opus_high\"][\"p50_duration_s\"]==600
" "$rep"' "$rep"
txt=$(python3 "$S/routing-report.py" --ledger "$MIX" 2>&1); rc=$?
check "text report renders nested sections" '[ $rc -eq 0 ] && grep -q "^current_policy:" <<<"$txt" && grep -q "^by_policy_version:" <<<"$txt" && grep -q "^  pre-5.4:" <<<"$txt"' "$txt"

echo "Imajev shadow: configuration"
PATH="$JEVBIN:$BASE"; reset_jev
export STUB_IMAJEV_CTL="$T/imajev-ctl.json" STUB_IMAJEV_LOG="$T/imajev-call.json" STUB_IMAJEV_MARK="$T/imajev-called"
python3 "$ROOT/tests/stubs/imajevstub" "$T/imajev-port" & IMAJEV_PID=$!
i=0; while [ ! -s "$T/imajev-port" ] && [ $i -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
IMAJEV_URL="http://127.0.0.1:$(cat "$T/imajev-port")/v1/systemone"
DEAD_URL="http://127.0.0.1:$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')/v1/systemone"
export FABLE_IMAJEV_URL="$IMAJEV_URL"
reset_imajev() { rm -f "$STUB_IMAJEV_MARK" "$STUB_IMAJEV_LOG"; printf '{}' > "$STUB_IMAJEV_CTL"; }
imajev_says() { printf '%s' "$1" > "$STUB_IMAJEV_CTL"; }
dual() {  # dual <jev mode> <imajev mode> <state> [route args...]
  local jm=$1 im=$2 state=$3; shift 3
  printf '%s' "$state" | FABLE_JEV_MODE=$jm FABLE_IMAJEV_MODE=$im python3 "$S/fable-route.py" route "$@" 2>"$T/stderr"
}
no_imajev_fields() { ! grep -q '"imajev_' <<<"$1"; }
reset_imajev
c=$(FABLE_IMAJEV_URL= python3 "$S/fable-route.py" config)
check "default FABLE_IMAJEV_MODE is off, URL is the local System One endpoint" '[ "$(field "$c" FABLE_IMAJEV_MODE)|$(field "$c" imajev_mode_effective)|$(field "$c" FABLE_IMAJEV_URL)" = "off|off|http://127.0.0.1:8765/v1/systemone" ]' "$c"
check "config never contacts Imajev" '[ ! -e "$STUB_IMAJEV_MARK" ]'
export STUB_CHOICE=luna_low STUB_CONF=0.91
r=$(route shadow "$MIDDLE")
check "unset FABLE_IMAJEV_MODE: Imajev never contacted, no imajev_* on the row, Jev shadow as before" '[ ! -e "$STUB_IMAJEV_MARK" ] && no_imajev_fields "$(last_line)" && [ "$(field "$r" jev_status)|$(field "$r" actual_route)" = "shadow|terra_low" ]' "$(last_line)"
for m in bogus active ACTIVE; do
  r=$(dual shadow "$m" "$MIDDLE")
  check "FABLE_IMAJEV_MODE=$m is treated as off (no active mode), with a warning" '[ ! -e "$STUB_IMAJEV_MARK" ] && no_imajev_fields "$(last_line)" && grep -q FABLE_IMAJEV_MODE "$T/stderr" && [ "$(field "$r" actual_route)" = terra_low ]' "$r"
done
reset_jev; reset_imajev
r=$(dual off off "$MIDDLE")
check "both off: deterministic route, neither model contacted" '[ "$(field "$r" actual_route)|$(field "$r" decided_by)" = "terra_low|legacy" ] && [ ! -e "$STUB_IMAJEV_MARK" ] && [ ! -e "$STUB_JEV_MARK" ]' "$r"
r=$(printf '%s' "$MIDDLE" | FABLE_JEV_MODE=off FABLE_IMAJEV_MODE=off python3 "$T/noadapter/fable-route.py" route)
check "off works with imajev_route.py absent" '[ "$(field "$r" actual_route)" = terra_low ]' "$r"
r=$(printf '%s' "$MIDDLE" | FABLE_JEV_MODE=off FABLE_IMAJEV_MODE=shadow python3 "$T/noadapter/fable-route.py" route 2>/dev/null)
check "adapter missing in shadow -> imajev fallback adapter_missing, route kept, no imajev_input" '[ "$(field "$r" imajev_status)|$(field "$r" imajev_reason)|$(field "$r" actual_route)" = "fallback|adapter_missing|terra_low" ] && [ -z "$(field "$r" imajev_input)" ]' "$r"

echo "Imajev shadow: answers are logged, never used"
reset_jev; reset_imajev
r=$(dual off shadow "$MIDDLE")
row=$(last_line)
check "Imajev's choice is logged; the actual route does not change" '[ "$(field "$row" imajev_route)|$(field "$row" imajev_status)|$(field "$row" actual_route)|$(field "$row" decided_by)" = "luna_low|shadow|terra_low|legacy" ]' "$row"
check "row keeps confidence, model, backend, latency, server time, unknown, abstained, would_accept" 'python3 -c "
import json,sys; r=json.loads(sys.argv[1])
assert r[\"imajev_confidence\"]==0.91 and r[\"imajev_model\"]==\"imajev-4b\" and r[\"imajev_backend\"]==\"imajev-local\", r
assert isinstance(r[\"imajev_latency_ms\"], int) and r[\"imajev_server_ms\"]==12.3, r
assert r[\"imajev_unknown_probability\"]==0.01 and r[\"imajev_abstained\"] is False and r[\"imajev_would_accept\"] is True, r
assert r[\"imajev_mode\"]==\"shadow\" and r[\"imajev_calibration_version\"]==\"stub-cal\" and \"imajev_reason\" not in r, r
" "$row"' "$row"
check "probabilities: one per offered option, off-list keys dropped" 'python3 -c "
import json,sys; r=json.loads(sys.argv[1]); p=r[\"imajev_probabilities\"]
assert set(p)=={\"luna_low\",\"terra_low\"} and p[\"luna_low\"]==0.9, p
" "$row"' "$row"
check "jev off: no jev_* fields are written beside imajev_*" '! grep -qE "\"jev_(status|route|input|reason)\"" <<<"$row"' "$row"
check "no experiment tag set: the field is omitted" '! grep -q imajev_experiment_tag <<<"$row"' "$row"
r=$(FABLE_IMAJEV_EXPERIMENT_TAG=mlx-4b-rot4-cal dual off shadow "$MIDDLE")
check "FABLE_IMAJEV_EXPERIMENT_TAG is logged and changes nothing else" '[ "$(field "$r" imajev_experiment_tag)|$(field "$r" actual_route)" = "mlx-4b-rot4-cal|terra_low" ]' "$r"
imajev_says '{"conf":0.5}'
r=$(dual off shadow "$MIDDLE")
check "low confidence: shadow, reason low_confidence, would_accept false" '[ "$(field "$r" imajev_status)|$(field "$r" imajev_reason)|$(field "$r" imajev_would_accept)|$(field "$r" actual_route)" = "shadow|low_confidence|False|terra_low" ]' "$r"
r=$(FABLE_IMAJEV_MIN_CONFIDENCE=0.4 dual off shadow "$MIDDLE")
check "FABLE_IMAJEV_MIN_CONFIDENCE only moves would_accept" '[ "$(field "$r" imajev_would_accept)|$(field "$r" actual_route)" = "True|terra_low" ]' "$r"
imajev_says '{"choice":"terra_low","conf":0.97,"abstained":true,"unknown":0.6}'
r=$(dual off shadow "$MIDDLE")
check "abstained: shadow, reason abstained, would_accept false, choice and unknown kept, route unchanged" '[ "$(field "$r" imajev_status)|$(field "$r" imajev_reason)|$(field "$r" imajev_would_accept)|$(field "$r" imajev_abstained)|$(field "$r" imajev_unknown_probability)|$(field "$r" imajev_route)|$(field "$r" actual_route)" = "shadow|abstained|False|True|0.6|terra_low|terra_low" ]' "$r"
reset_imajev
r=$(dual off shadow '{"file_count":1,"mechanical":true,"verification_available":true}')
check "obvious case: Imajev skipped too, never contacted" '[ "$(field "$r" imajev_status)|$(field "$r" actual_route)" = "skipped|luna_low" ] && [ ! -e "$STUB_IMAJEV_MARK" ] && ! grep -q imajev_input <<<"$r"' "$r"
r=$(dual shadow shadow '{"file_count":3,"prior_failures":2,"verification_available":true}')
check "hard rule (two failures): both skipped, neither contacted" '[ "$(field "$r" jev_status)|$(field "$r" imajev_status)|$(field "$r" actual_route)" = "skipped|skipped|neon_medium" ] && [ ! -e "$STUB_IMAJEV_MARK" ] && [ ! -e "$STUB_JEV_MARK" ]' "$r"
r=$(dual shadow shadow '{"file_count":4,"multi_component":true,"verification_available":true,"prior_failures":2}' --route neon_medium)
check "caller override: neither model is asked, as before" '[ "$(field "$r" actual_route)|$(field "$r" decided_by)" = "neon_medium|caller" ] && [ -z "$(field "$r" imajev_status)" ] && [ ! -e "$STUB_IMAJEV_MARK" ]' "$r"

echo "Imajev shadow: Jev and Imajev get the same decision"
reset_jev; reset_imajev; export STUB_CHOICE=terra_low STUB_CONF=0.9
long=$(python3 -c 'print("x"*2000)')
r=$(dual shadow shadow "{\"objective\":\"$long\",\"file_count\":4,\"verification_available\":true,\"diff\":\"SECRET_DIFF\",\"context_bound\":false,\"strict_scope\":true,\"opus_failed\":false}")
row=$(last_line)
check "both models called for the same ambiguous decision" '[ -e "$STUB_JEV_MARK" ] && [ -e "$STUB_IMAJEV_MARK" ]'
same_decision() {  # Jev's stdin/argv and Imajev's request body: identical state, question, options and descriptions
  python3 -c '
import json,sys
jev=json.load(open(sys.argv[1])); body=json.load(open(sys.argv[2]))
argv=jev["argv"]; jstate=json.loads(jev["stdin"])
jopts=dict(argv[i+1].split("=",1) for i,a in enumerate(argv) if a=="--option")
jq=argv[argv.index("--question")+1] if "--question" in argv else argv[1]
q=body["questions"]["answer"]
assert body["state"]==jstate, (body["state"], jstate)
assert q["criteria"]==jopts and list(q["criteria"])==list(jopts), (q["criteria"], jopts)
assert q["instructions"]==jq and q["type"]=="choice", (q, jq)
row=json.loads(sys.argv[3])
if "jev_input" in row or "imajev_input" in row:
    assert row["jev_input"]==row["imajev_input"]==jstate, row
' "$STUB_JEV_LOG" "$STUB_IMAJEV_LOG" "$1"
}
check "same state, question, options (keys, order, descriptions); jev_input == imajev_input" 'same_decision "$row"' "$row"
sent=$(cat "$STUB_IMAJEV_LOG")
check "unknown keys and rule-only flags never reach Imajev" '! grep -qE "SECRET_DIFF|context_bound|strict_scope|opus_failed|\"diff\"" <<<"$sent"' "$sent"
check "objective truncated to 280 for Imajev as for Jev" 'python3 -c "import json,sys; assert len(json.loads(sys.argv[1])[\"state\"][\"objective\"])==280" "$sent"' "$sent"
reset_jev; reset_imajev
r=$(dual shadow shadow '{"file_count":4,"interface_change":true,"verification_available":true}')
check "interface_change floor skips Jev and Imajev as a single option" '[ "$(field "$r" jev_status)|$(field "$r" imajev_status)|$(field "$r" skip_reason)|$(field "$r" actual_route)|$(field "$r" decided_by)" = "skipped|skipped|single_option|terra_low|legacy" ] && [ ! -e "$STUB_JEV_MARK" ] && [ ! -e "$STUB_IMAJEV_MARK" ]' "$r"
check "the 2 KB state cap is the same for both adapters, and an oversized state never leaves the process" 'python3 -c "
import sys,os; sys.path.insert(0,\"$S\"); sys.dont_write_bytecode=True
import jev_route, imajev_route
assert imajev_route.STATE_MAX_BYTES==jev_route.STATE_MAX_BYTES==2048
r=imajev_route.classify(\"q\", {\"objective\": \"x\"*3000}, {\"a\":\"A\",\"b\":\"B\"}, 2)
assert r[\"ok\"] is False and r[\"reason\"]==\"state_too_large\", r
" && [ ! -e "$STUB_IMAJEV_MARK" ]' "$(cat "$STUB_IMAJEV_MARK" 2>/dev/null)"
reset_jev; reset_imajev; export STUB_CHOICE=terra_medium STUB_CONF=0.9; imajev_says '{"choice":"claude_opus_high","conf":0.88}'
r=$(dual shadow shadow "$NARROW")
check "after one failure both are offered the same three routes (terra_medium eligible)" 'same_decision "$(last_line)" && [ "$(offered)" = "terra_low terra_medium claude_opus_high" ]' "$(offered)"
check "dual shadow: one decision id carries both answers; the route stays deterministic" '[ "$(field "$r" jev_route)|$(field "$r" imajev_route)|$(field "$r" actual_route)|$(field "$r" decided_by)|$(field "$r" policy_version)" = "terra_medium|claude_opus_high|terra_low|legacy|5.12.0" ] && [ "$(grep -c "\"id\":\"$(field "$r" id)\"" "$FABLE_LEDGER")" -eq 1 ]' "$r"

echo "Imajev shadow: failures cost only Imajev's answer"
reset_jev; export STUB_CHOICE=terra_low STUB_CONF=0.9
fails() {  # fails <label> <expected reason> [env assignments...]: Imajev fails, Jev is recorded, route unchanged
  local label=$1 want=$2; shift 2
  local out; out=$(env "$@" FABLE_JEV_MODE=shadow FABLE_IMAJEV_MODE=shadow python3 "$S/fable-route.py" route <<<"$MIDDLE" 2>"$T/stderr")
  check "Imajev $label -> fallback $want; Jev recorded; route unchanged" '[ "$(field "$out" imajev_status)|$(field "$out" imajev_reason)|$(field "$out" jev_status)|$(field "$out" jev_route)|$(field "$out" actual_route)|$(field "$out" decided_by)" = "fallback|$want|shadow|terra_low|terra_low|legacy" ]' "$out"
  last_fail=$out
}
reset_imajev; fails "server unavailable" unavailable FABLE_IMAJEV_URL="$DEAD_URL"
check "unavailable: Imajev read nothing, so no imajev_input; Jev's input kept" '! grep -q imajev_input <<<"$(last_line)" && grep -q "\"jev_input\"" <<<"$(last_line)"' "$(last_line)"
imajev_says '{"delay":4}'
t0=$(python3 -c 'import time; print(time.time())')
fails "timeout" timeout FABLE_IMAJEV_TIMEOUT=1
t1=$(python3 -c 'import time; print(time.time())')
check "timeout: the wait is bounded by FABLE_IMAJEV_TIMEOUT" 'python3 -c "import sys; sys.exit(0 if float(sys.argv[2])-float(sys.argv[1]) < 3.5 else 1)" "$t0" "$t1"' "$t0 $t1"
imajev_says '{"mode":"malformed"}';        fails "malformed JSON" malformed
imajev_says '{"mode":"notjson_object"}';   fails "a non-object body" malformed
imajev_says '{"mode":"noanswer"}';         fails "missing answer" missing_answer
imajev_says '{"mode":"noconf"}';           fails "missing confidence" no_confidence
imajev_says '{"mode":"http500"}';          fails "HTTP 500" http_500
imajev_says '{"mode":"http422"}';          fails "HTTP 422 (request refused)" http_422
imajev_says '{"choice":"gpt_ultra","conf":0.99}'; fails "unknown choice" unknown_choice
check "unknown choice: the off-list answer stays visible" '[ "$(field "$last_fail" imajev_route)" = gpt_ultra ]' "$last_fail"
reset_imajev; fails "wrong path" http_404 FABLE_IMAJEV_URL="${IMAJEV_URL%/v1/systemone}/v1/other"
fails "invalid URL" invalid_url FABLE_IMAJEV_URL="ftp://127.0.0.1/x"
fails "adapter exception (unparsable URL)" adapter_error FABLE_IMAJEV_URL="http://[::1"
reset_jev; reset_imajev; imajev_says '{"choice":"terra_low","conf":0.9}'
r=$(STUB_JEV=malformed dual shadow shadow "$MIDDLE")
check "Jev fails, Imajev answers: Jev fallback, Imajev recorded, route unchanged" '[ "$(field "$r" jev_status)|$(field "$r" jev_reason)|$(field "$r" imajev_status)|$(field "$r" imajev_route)|$(field "$r" actual_route)" = "fallback|malformed|shadow|terra_low|terra_low" ]' "$r"
r=$(PATH="$BASE" FABLE_IMAJEV_URL="$DEAD_URL" dual shadow shadow "$MIDDLE")
check "both fail: deterministic route, as before" '[ "$(field "$r" jev_reason)|$(field "$r" imajev_reason)|$(field "$r" actual_route)|$(field "$r" decided_by)" = "executable_missing|unavailable|terra_low|legacy" ]' "$r"

echo "Imajev shadow: concurrent with Jev"
reset_jev; reset_imajev; export STUB_CHOICE=terra_low STUB_CONF=0.9; imajev_says '{"delay":1.5,"choice":"luna_low"}'
t0=$(python3 -c 'import time; print(time.time())')
r=$(STUB_JEV_DELAY=1.5 dual shadow shadow "$MIDDLE")
t1=$(python3 -c 'import time; print(time.time())')
check "Jev 1.5 s + Imajev 1.5 s cost about 1.5 s, not 3 s; both answers logged" 'python3 -c "import sys; sys.exit(0 if float(sys.argv[2])-float(sys.argv[1]) < 2.7 else 1)" "$t0" "$t1" && [ "$(field "$r" jev_route)|$(field "$r" imajev_route)" = "terra_low|luna_low" ]' "$t0 $t1 $r"

echo "Imajev shadow: Jev active behaves exactly as before"
reset_jev; reset_imajev; export STUB_CHOICE=luna_low STUB_CONF=0.91; imajev_says '{"choice":"terra_low","conf":0.99}'
a=$(route active "$MIDDLE"); b=$(dual active shadow "$MIDDLE")
jev_view() {  # everything Jev decides or logs, minus its latency
  python3 -c 'import json,sys; r=json.loads(sys.argv[1]); keep=("actual_route","decided_by","model","effort","legacy_route","floor","rule")
print(json.dumps({k: v for k, v in r.items() if (k.startswith("jev_") and k != "jev_latency_ms") or k in keep}, sort_keys=True))' "$1"
}
check "active Jev + Imajev shadow: same Jev fields, same adopted route as without Imajev" '[ "$(jev_view "$a")" = "$(jev_view "$b")" ] && [ "$(field "$b" actual_route)|$(field "$b" decided_by)|$(field "$b" imajev_route)" = "luna_low|jev|terra_low" ]' "$a // $b"
r=$(STUB_CONF=0.5 dual active shadow "$MIDDLE")
check "active Jev unsure + Imajev confident (0.99): deterministic route, Imajev never adopted" '[ "$(field "$r" actual_route)|$(field "$r" decided_by)|$(field "$r" jev_reason)|$(field "$r" imajev_would_accept)" = "terra_low|legacy|low_confidence|True" ]' "$r"
r=$(FABLE_IMAJEV_URL="$DEAD_URL" dual active shadow "$MIDDLE")
check "active Jev with Imajev down: Jev still adopted" '[ "$(field "$r" actual_route)|$(field "$r" decided_by)|$(field "$r" imajev_reason)" = "luna_low|jev|unavailable" ]' "$r"

echo "Imajev shadow: review gate"
reset_jev; reset_imajev; export STUB_CHOICE=self_review STUB_CONF=0.9; imajev_says '{"choice":"opus_review","conf":0.93}'
review2() { printf '%s' "$3" | FABLE_JEV_MODE=$1 FABLE_IMAJEV_MODE=$2 python3 "$S/fable-route.py" review --id "${4:-}" 2>/dev/null; }
v=$(review2 shadow shadow '{"file_count":5,"lines_changed":900,"verification_passed":true,"architectural_deadlock":false}')
check "ambiguous review: both asked the same question/state/options; Imajev's opus_review logged, review unchanged" 'same_decision "$(last_line)" && [ "$(field "$v" review)|$(field "$v" review_decided_by)|$(field "$v" jev_route)|$(field "$v" imajev_route)|$(field "$v" imajev_status)" = "self_review|legacy|self_review|opus_review|shadow" ] && ! grep -q architectural_deadlock "$STUB_IMAJEV_LOG"' "$v"
check "review options for Imajev are self_review/opus_review only" 'python3 -c "import json,sys; assert list(json.load(open(sys.argv[1]))[\"questions\"][\"answer\"][\"criteria\"])==[\"self_review\",\"opus_review\"]" "$STUB_IMAJEV_LOG"'
check "review rows log no state for either model (unchanged)" '! grep -qE "\"(jev|imajev)_input\"" <<<"$(last_line)"' "$(last_line)"
STUB_CHOICE=opus_review STUB_CONF=0.4 v=$(review2 active shadow '{"file_count":5,"lines_changed":900,"verification_passed":true}')
check "active Jev unsure on review, Imajev sure of opus_review: still self_review" '[ "$(field "$v" review)|$(field "$v" review_decided_by)|$(field "$v" imajev_route)" = "self_review|legacy|opus_review" ]' "$v"
imajev_says '{"choice":"fable_review","conf":0.99}'
v=$(review2 off shadow '{"file_count":5,"lines_changed":900,"verification_passed":true}')
check "Imajev cannot even propose fable_review: unknown_choice" '[ "$(field "$v" imajev_reason)|$(field "$v" review)" = "unknown_choice|self_review" ]' "$v"
reset_jev; reset_imajev
v=$(review2 shadow shadow '{"file_count":3,"security_sensitive":true,"verification_passed":true}')
check "obvious review: both skipped, neither contacted" '[ "$(field "$v" jev_status)|$(field "$v" imajev_status)|$(field "$v" review)" = "skipped|skipped|opus_review" ] && [ ! -e "$STUB_IMAJEV_MARK" ] && [ ! -e "$STUB_JEV_MARK" ]' "$v"
export STUB_CHOICE=luna_low STUB_CONF=0.91; imajev_says '{"choice":"terra_low"}'
r=$(dual shadow shadow "$MIDDLE"); id=$(field "$r" id)
imajev_says '{"choice":"opus_review"}'
review2 shadow shadow '{"file_count":4,"lines_changed":300,"verification_passed":true}' "$id" >/dev/null
o=$(python3 "$S/fable-route.py" outcome --id "$id" --outcome success)
check "outcome carries the decision's imajev_* and the review's as review_imajev_*" '[ "$(field "$o" imajev_route)|$(field "$o" jev_route)|$(field "$o" review_imajev_route)|$(field "$o" review_jev_route)" = "terra_low|luna_low|opus_review|luna_low" ]' "$o"

echo "Imajev shadow: backfill"
reset_jev; reset_imajev; export STUB_CHOICE=terra_low STUB_CONF=0.9; imajev_says '{"choice":"terra_low","conf":0.95}'
b=$(FABLE_JEV_MODE=shadow FABLE_IMAJEV_MODE=shadow python3 "$S/fable-route.py" backfill --model gpt-6.1-terra --effort medium --file-count 4 --objective "Tidy helpers" --verification)
check "backfill: both answers logged beside the observed route; backfilled/decided_by unchanged" '[ "$(field "$b" backfilled)|$(field "$b" decided_by)|$(field "$b" actual_route)|$(field "$b" jev_route)|$(field "$b" imajev_route)" = "True|lane|terra_medium|terra_low|terra_low" ] && same_decision "$b"' "$b"
b=$(FABLE_JEV_MODE=active FABLE_IMAJEV_MODE=shadow python3 "$S/fable-route.py" backfill --model gpt-6.1-terra --effort low --file-count 4)
check "backfill with a single eligible route skips both models" '[ "$(field "$b" jev_status)|$(field "$b" imajev_status)|$(field "$b" skip_reason)|$(field "$b" actual_route)" = "skipped|skipped|single_option|terra_low" ]' "$b"
b=$(FABLE_JEV_MODE=off FABLE_IMAJEV_MODE=shadow python3 "$S/fable-route.py" backfill --model gpt-6-luna --effort low --file-count 1 --verification)
check "backfill with Jev off: Imajev alone is logged, no jev_* answer" '[ "$(field "$b" imajev_status)|$(field "$b" actual_route)|$(field "$b" jev_mode)" = "shadow|luna_low|off" ] && ! grep -qE "\"jev_(status|route|input)\"" <<<"$b"' "$b"
reset_jev; reset_imajev
b=$(FABLE_JEV_MODE=shadow FABLE_IMAJEV_MODE=shadow python3 "$S/fable-route.py" backfill --model gpt-6.1-terra --effort low --file-count 4)
check "backfill with Terra low floor skips both models as single_option" '[ "$(field "$b" jev_status)|$(field "$b" imajev_status)|$(field "$b" skip_reason)|$(field "$b" actual_route)|$(field "$b" decided_by)" = "skipped|skipped|single_option|terra_low|lane" ] && [ ! -e "$STUB_JEV_MARK" ] && [ ! -e "$STUB_IMAJEV_MARK" ]' "$b"

echo "Imajev shadow: report"
H2H="$T/h2h.jsonl"
{ D='"event":"decision","policy_version":"5.12.0","jev_mode":"shadow","imajev_mode":"shadow","legacy_route":"terra_low","actual_route":"terra_low"'
  echo "{$D,\"id\":\"h1\",\"jev_status\":\"shadow\",\"jev_route\":\"terra_low\",\"jev_confidence\":0.9,\"jev_latency_ms\":400,\"jev_would_accept\":true,\"jev_input\":{\"file_count\":4,\"multi_component\":true},\"imajev_status\":\"shadow\",\"imajev_route\":\"sol_medium\",\"imajev_confidence\":0.85,\"imajev_latency_ms\":100,\"imajev_would_accept\":true,\"imajev_abstained\":false,\"imajev_unknown_probability\":0.02,\"imajev_probabilities\":{\"terra_low\":0.1,\"sol_medium\":0.88,\"luna_low\":0.02},\"imajev_input\":{\"file_count\":4,\"multi_component\":true},\"imajev_experiment_tag\":\"mlx-4b-rot4-cal\",\"imajev_model\":\"imajev-4b\"}"
  echo '{"event":"attempt","id":"h1","policy_version":"5.12.0","lane_status":"ok","duration_s":100,"model":"gpt-6-luna","effort":"high"}'
  echo '{"event":"outcome","id":"h1","policy_version":"5.12.0","actual_route":"terra_low","jev_status":"shadow","jev_route":"terra_low","imajev_status":"shadow","imajev_route":"sol_medium","outcome":"success","attempts":1}'
  echo "{$D,\"id\":\"h2\",\"jev_status\":\"shadow\",\"jev_route\":\"terra_low\",\"jev_confidence\":0.95,\"jev_latency_ms\":300,\"jev_input\":{\"file_count\":2},\"imajev_status\":\"shadow\",\"imajev_route\":\"terra_low\",\"imajev_confidence\":0.95,\"imajev_latency_ms\":200,\"imajev_would_accept\":true,\"imajev_abstained\":false,\"imajev_unknown_probability\":0.01,\"imajev_input\":{\"file_count\":2},\"imajev_experiment_tag\":\"mlx-4b-rot4-cal\"}"
  echo "{$D,\"id\":\"h3\",\"jev_status\":\"shadow\",\"jev_route\":\"sol_medium\",\"jev_confidence\":0.8,\"jev_latency_ms\":600,\"jev_input\":{\"file_count\":2},\"imajev_status\":\"shadow\",\"imajev_reason\":\"abstained\",\"imajev_route\":\"terra_low\",\"imajev_confidence\":0.3,\"imajev_latency_ms\":150,\"imajev_would_accept\":false,\"imajev_abstained\":true,\"imajev_unknown_probability\":0.7,\"imajev_input\":{\"file_count\":2},\"imajev_experiment_tag\":\"mlx-4b-rot1-cal\"}"
  echo "{$D,\"id\":\"h4\",\"backfilled\":true,\"jev_status\":\"fallback\",\"jev_reason\":\"timeout\",\"imajev_status\":\"shadow\",\"imajev_route\":\"luna_low\",\"imajev_confidence\":0.9,\"imajev_latency_ms\":90,\"imajev_would_accept\":true,\"imajev_abstained\":false}"
  echo "{$D,\"id\":\"h5\",\"jev_status\":\"shadow\",\"jev_route\":\"terra_low\",\"jev_confidence\":0.9,\"jev_latency_ms\":350,\"imajev_status\":\"fallback\",\"imajev_reason\":\"unavailable\",\"imajev_latency_ms\":2}"
  echo "{$D,\"id\":\"h6\",\"jev_status\":\"skipped\",\"imajev_status\":\"skipped\"}"
  echo '{"event":"review","id":"h1","policy_version":"5.12.0","legacy_review":"self_review","review":"self_review","jev_status":"shadow","jev_route":"self_review","imajev_status":"shadow","imajev_route":"opus_review","imajev_confidence":0.9}'
  echo '{"event":"decision","id":"o1","policy_version":"5.4.0","legacy_route":"terra_low","actual_route":"terra_low","jev_status":"shadow","jev_route":"terra_low","imajev_status":"shadow","imajev_route":"sol_medium","imajev_confidence":0.9}'
} > "$H2H"
rep=$(python3 "$S/routing-report.py" --ledger "$H2H" --json 2>&1); rc=$?
check "report reads Imajev rows" '[ $rc -eq 0 ]' "$rep"
check "the jev block keeps exactly its pre-Imajev keys and numbers" 'python3 -c "
import json,sys; j=json.loads(sys.argv[1])[\"current_policy\"][\"jev\"]
assert set(j)=={\"consulted\",\"consulted_on_backfill\",\"skipped_obvious\",\"status\",\"fallback_reasons\",\"jev_recommendation_distribution\",\"agreement_with_legacy\",\"disagreements\",\"would_accept_in_active\",\"avg_latency_ms\",\"recommendation_by_input\"}, set(j)
assert j[\"consulted\"]==5 and j[\"skipped_obvious\"]==1 and j[\"fallback_reasons\"]=={\"timeout\":1}, j
" "$rep"' "$rep"
check "imajev block: consulted, responses, fallbacks, distribution, agreement, confidence, latency, abstain, unknown, buckets" 'python3 -c "
import json,sys; i=json.loads(sys.argv[1])[\"current_policy\"][\"imajev\"]
assert i[\"consulted\"]==5 and i[\"successful_responses\"]==4 and i[\"skipped_obvious\"]==1 and i[\"consulted_on_backfill\"]==1, i
assert i[\"fallback_reasons\"]=={\"unavailable\":1} and i[\"shadow_reasons\"]=={\"abstained\":1}, i
assert i[\"imajev_recommendation_distribution\"]=={\"sol_medium\":1,\"terra_low\":2,\"luna_low\":1}, i
assert i[\"agreement_with_legacy\"]==0.5 and i[\"would_accept_in_active\"]==0.75 and i[\"abstain_rate\"]==0.25, i
assert i[\"avg_latency_ms\"]==135.0 and i[\"avg_confidence\"]==0.75 and i[\"avg_unknown_probability\"]==0.24, i
assert i[\"avg_top2_margin\"]==0.78 and sum(b[\"n\"] for b in i[\"confidence_buckets\"])==4, i
assert i[\"recommendation_by_input\"][\"multi_component\"][\"true\"]=={\"sol_medium\":1}, i
assert set(i[\"by_experiment_tag\"])=={\"mlx-4b-rot4-cal\",\"mlx-4b-rot1-cal\",\"(untagged)\"} and i[\"by_experiment_tag\"][\"mlx-4b-rot4-cal\"][\"agreement_with_jev\"]==0.5, i
assert i[\"shadow_disagreement_lanes\"][\"imajev=sol_medium ran=terra_low\"][\"first_try_ok\"]==1.0, i
assert i[\"shadow_disagreement_outcomes\"][\"imajev=sol_medium ran=terra_low\"][\"success_rate\"]==1.0, i
" "$rep"' "$rep"
check "head-to-head: both consulted/answered, agreement, pairs, latency, confidence, abstain, one-sided answers" 'python3 -c "
import json,sys; c=json.loads(sys.argv[1])[\"current_policy\"][\"decision_model_comparison\"]
assert c[\"both_consulted\"]==5 and c[\"both_answered\"]==3 and c[\"same_recommendation\"]==1 and c[\"different_recommendation\"]==2, c
assert c[\"agreement_rate\"]==0.333 and c[\"route_pairs\"]=={\"jev=terra_low imajev=sol_medium\":1,\"jev=terra_low imajev=terra_low\":1,\"jev=sol_medium imajev=terra_low\":1}, c
assert c[\"avg_latency_ms\"]=={\"jev\":433.33,\"imajev\":150.0} and c[\"avg_confidence\"]=={\"jev\":0.88,\"imajev\":0.7}, c
assert c[\"imajev_abstain_rate\"]==0.333 and c[\"only_jev_answered\"]==1 and c[\"only_imajev_answered\"]==1, c
assert c[\"agreement_by_input\"][\"file_count\"][\"2-3\"]=={\"n\":2,\"agreement_rate\":0.5}, c
assert c[\"disagreement_evidence\"][\"jev=terra_low imajev=sol_medium ran=terra_low\"]=={\"n\":1,\"lane_first_try_ok\":1.0,\"outcome_success_rate\":1.0}, c
assert \"ran=\" in c[\"note\"]
" "$rep"' "$rep"
check "no accuracy is claimed for either model anywhere in the report" '! grep -qi accuracy <<<"$rep"'
check "Imajev data is segmented by policy version like everything else" 'python3 -c "
import json,sys; d=json.loads(sys.argv[1])
assert d[\"by_policy_version\"][\"5.4.0\"][\"imajev\"][\"consulted\"]==1 and d[\"current_policy\"][\"imajev\"][\"consulted\"]==5
assert d[\"by_policy_version\"][\"5.4.0\"][\"decision_model_comparison\"][\"both_answered\"]==1
" "$rep"' "$rep"
check "review: Imajev recommendations and Jev-vs-Imajev on review decisions" 'python3 -c "
import json,sys; v=json.loads(sys.argv[1])[\"current_policy\"][\"review\"]
assert v[\"imajev_recommendation_distribution\"]=={\"opus_review\":1} and v[\"imajev_disagreements\"]=={\"self_review->opus_review\":1}, v
assert v[\"model_comparison\"][\"both_answered\"]==1 and v[\"model_comparison\"][\"agreement_rate\"]==0.0, v
assert v[\"jev_recommendation_distribution\"]=={\"self_review\":1}, v
" "$rep"' "$rep"
rep=$(python3 "$S/routing-report.py" --ledger "$MIX" --json)
check "a ledger with no Imajev rows reports an empty imajev block" 'python3 -c "
import json,sys; c=json.loads(sys.argv[1])[\"current_policy\"]
assert c[\"imajev\"][\"consulted\"]==0 and c[\"decision_model_comparison\"][\"both_consulted\"]==0, c[\"imajev\"]
" "$rep"' "$rep"
txt=$(python3 "$S/routing-report.py" --ledger "$H2H"); rc=$?
check "text report renders imajev and decision_model_comparison" '[ $rc -eq 0 ] && grep -q "^  imajev:" <<<"$txt" && grep -q "^  decision_model_comparison:" <<<"$txt"' "$txt"
rep=$(python3 "$S/routing-report.py" --json)
check "the live ledger's report (this suite's rows) joins Imajev answers" 'python3 -c "
import json,sys; c=json.loads(sys.argv[1])[\"current_policy\"]
assert c[\"imajev\"][\"successful_responses\"]>=5 and c[\"decision_model_comparison\"][\"both_answered\"]>=3, c[\"imajev\"]
" "$rep"' "$rep"
unset FABLE_IMAJEV_URL; reset_jev; reset_imajev

echo "Codex lane"
PATH="$CODEXBIN:$BASE"
export STUB_ARGV_DIR="$T/argv"; mkdir -p "$STUB_ARGV_DIR"
mkrepo() {
  local d=$1; mkdir -p "$d/src" "$d/docs"
  ( cd "$d" && git init -q . && git config user.email t@t && git config user.name t
    echo "def add(a,b): return 0" > src/calc.py; echo "def mul(a,b): return 0" > src/mul.py
    echo "docs" > docs/README.md; git add -A && git commit -q -m init
    echo "OTHER LANE UNCOMMITTED WORK" >> docs/README.md )
}
spec() { printf 'Objective: fix it.\nFiles: %s\n' "$1" > "$2"; }
argv_has() { grep -rqxF -- "$1" "$STUB_ARGV_DIR"; }
# A lane whose output equals the tree is an empty diff and removes itself.
discard() { local w; w=$(awk '/worktree:/{print $2; exit}' <<<"$1"); [ -n "$w" ] && [ -d "$w" ] && git -C "$REPO" worktree remove --force "$w"; rm -f "$w.codex-stderr.log"; }
REPO="$T/repo"; mkrepo "$REPO"; spec src/calc.py "$T/spec1"; spec src/net.py "$T/spec-net"
snap() { ( cd "$REPO" && find . -path ./.git -prune -o -type f -print0 | sort -z | xargs -0 cat | cksum ); }
before=$(snap)
out=$("$S/codex-lane.sh" --spec "$T/spec1" --files src/calc.py --repo "$REPO" 2>/dev/null); rc=$?
wt=$(awk '/worktree:/{print $2; exit}' <<<"$out")
check "lane succeeds (rc 0)" '[ $rc -eq 0 ]' "$out"
check "default: --model gpt-6.1-terra, effort low" 'argv_has gpt-6.1-terra && argv_has model_reasoning_effort=low'
check "LANE REPORT names model and effort" 'grep -q "model:    gpt-6.1-terra" <<<"$out" && grep -q "effort:   low" <<<"$out"'
check "codex ran in the worktree, not the repo" 'argv_has "$wt" && ! argv_has "$REPO"'
check "main tree untouched until apply (incl. uncommitted work)" '[ "$(snap)" = "$before" ]'
check "transcript goes to a log; only a tail is replayed" 'grep -q "log: " <<<"$out" && [ -f "$wt.codex-stderr.log" ]'
"$S/codex-lane-apply.sh" --worktree "$wt" --repo "$REPO" --files src/calc.py --remove >/dev/null
check "apply lands the lane's file" 'grep -q "return a + b" "$REPO/src/calc.py"'
check "apply --remove also removes the transcript log" '[ ! -e "$wt" ] && [ ! -e "$wt.codex-stderr.log" ]'
check "co-resident uncommitted work survives" 'grep -q "OTHER LANE UNCOMMITTED WORK" "$REPO/docs/README.md"'

rm -f "${STUB_ARGV_DIR:?}"/*
rmx=$(route off '{"file_count":1,"verification_available":true,"prior_failures":1}' --route terra_medium)
spec src/maxed.py "$T/spec-max"
out=$("$S/codex-lane.sh" --spec "$T/spec-max" --files src/maxed.py --repo "$REPO" --model "$(field "$rmx" model)" --effort "$(field "$rmx" effort)" --route-id "$(field "$rmx" id)" 2>/dev/null); rc=$?
a=$(grep "\"id\":\"$(field "$rmx" id)\"" "$FABLE_LEDGER" | grep '"event":"attempt"' | tail -n 1)
check "terra_medium lane: codex gets --model gpt-6.1-terra and effort medium, attempt row says so" '[ $rc -eq 0 ] && argv_has gpt-6.1-terra && argv_has model_reasoning_effort=medium && [ "$(field "$a" model)/$(field "$a" effort)" = gpt-6.1-terra/medium ]' "$out $a"
discard "$out"
rm -f "$STUB_ARGV_DIR"/*
out=$("$S/codex-lane.sh" --spec "$T/spec1" --files src/calc.py --repo "$REPO" --model gpt-6-sol --effort xhigh 2>/dev/null)
check "caller --model/--effort override reaches codex" 'argv_has gpt-6-sol && argv_has model_reasoning_effort=xhigh && ! argv_has gpt-6-luna'
discard "$out"
rm -f "$STUB_ARGV_DIR"/*
out=$(FABLE_CODEX_DEFAULT_MODEL=gpt-7-luna FABLE_CODEX_DEFAULT_EFFORT=medium "$S/codex-lane.sh" --spec "$T/spec1" --files src/calc.py --repo "$REPO" 2>/dev/null)
check "config env changes the default without editing the script" 'argv_has gpt-7-luna && argv_has model_reasoning_effort=medium'
discard "$out"

n0=$(git -C "$REPO" worktree list | wc -l)
"$S/codex-lane.sh" --spec "$T/spec1" --files src/calc.py --repo "$REPO" --effort ultra >/dev/null 2>&1; rc=$?
check "effort 'ultra' (auto-delegation) is refused before any worktree" '[ $rc -eq 5 ] && [ "$(git -C "$REPO" worktree list | wc -l)" -eq "$n0" ]'
"$S/codex-lane.sh" --spec "$T/spec1" --files src/calc.py --repo "$REPO" --model 'gpt 6; rm' >/dev/null 2>&1; rc=$?
check "malformed model slug is refused" '[ $rc -eq 5 ]'
out=$(PATH="$BASE" "$S/codex-lane.sh" --spec "$T/spec1" --files src/calc.py --repo "$REPO" 2>/dev/null); rc=$?
check "codex missing -> exit 3 (unavailable)" '[ $rc -eq 3 ] && grep -q unavailable <<<"$out"' "$out"
out=$(STUB_CODEX=quota "$S/codex-lane.sh" --spec "$T/spec1" --files src/calc.py --repo "$REPO" 2>/dev/null); rc=$?
check "quota exhaustion -> exit 3 with the reset message, worktree removed" '[ $rc -eq 3 ] && grep -q "Try again at" <<<"$out" && [ "$(git -C "$REPO" worktree list | wc -l)" -eq "$n0" ]' "$out"
out=$(STUB_CODEX=badmodel "$S/codex-lane.sh" --spec "$T/spec1" --files src/calc.py --repo "$REPO" --model gpt-9 2>/dev/null); rc=$?
check "model not available to the account -> exit 3" '[ $rc -eq 3 ]' "$out"
printf 'Objective: add authentication retry and rate limit handling; respect quota.\nFiles: src/calc.py\n' > "$T/spec-auth"
out=$(STUB_CODEX=crash "$S/codex-lane.sh" --spec "$T/spec-auth" --files src/calc.py --repo "$REPO" 2>/dev/null); rc=$?
check "a spec about auth/rate limits is not misread as codex unavailable" '[ $rc -eq 1 ]' "$out"
out=$(STUB_CODEX=quota "$S/codex-lane.sh" --spec "$T/spec1" --files src/calc.py --repo "$REPO" 2>/dev/null)
check "exit 3 keeps the log as evidence" '[ -f "$(awk "/log:/{print \$2; exit}" <<<"$out")" ]' "$out"
out=$(STUB_CODEX=nothing "$S/codex-lane.sh" --spec "$T/spec1" --files src/calc.py --repo "$REPO" 2>/dev/null); rc=$?
check "empty diff -> exit 1, worktree removed" '[ $rc -eq 1 ] && [ "$(git -C "$REPO" worktree list | wc -l)" -eq "$n0" ]' "$out"
out=$(STUB_CODEX=sleep "$S/codex-lane.sh" --spec "$T/spec1" --files src/calc.py --repo "$REPO" --timeout 1 2>/dev/null); rc=$?
check "timeout -> exit 4, worktree kept for resume" '[ $rc -eq 4 ] && [ -d "$(awk "/worktree:/{print \$2; exit}" <<<"$out")" ]' "$out"
discard "$out"
rid2=$(field "$(route off "$MIDDLE" --task "net down")" id)
out=$(STUB_CODEX=netdown "$S/codex-lane.sh" --spec "$T/spec1" --files src/calc.py --repo "$REPO" --timeout 2 --route-id "$rid2" 2>/dev/null); rc=$?
check "no network to the API -> exit 3 (unavailable), not a timeout to resume" '[ $rc -eq 3 ] && grep -q "unavailable — network" <<<"$out" && grep -q "Proxy connection failed" <<<"$out"' "$out"
check "network failure keeps the log, removes the empty worktree" '[ -f "$(awk "/log:/{print \$2; exit}" <<<"$out")" ] && [ "$(git -C "$REPO" worktree list | wc -l)" -eq "$n0" ]' "$out"
a=$(grep "\"id\":\"$rid2\"" "$FABLE_LEDGER" | grep '"event":"attempt"' | tail -n 1)
check "network failure is recorded as unavailable with its cause" '[ "$(field "$a" lane_status)" = unavailable ] && grep -q "network" <<<"$(field "$a" reason)"' "$a"
out=$(STUB_CODEX=netdown_after_write "$S/codex-lane.sh" --spec "$T/spec-net" --files src/net.py --repo "$REPO" --timeout 2 2>/dev/null); rc=$?
check "network lost after work landed -> still a timeout, worktree kept to resume" '[ $rc -eq 4 ] && [ -d "$(awk "/worktree:/{print \$2; exit}" <<<"$out")" ]' "$out"
discard "$out"

echo "Antigravity failover (codex unavailable)"
spec src/agy.py "$T/spec-agy"; spec src/agy2.py "$T/spec-agy2"
agy_ran() { ls "$STUB_ARGV_DIR"/agy-argv.* >/dev/null 2>&1; }
rm -f "$STUB_ARGV_DIR"/*
rfo=$(field "$(route off "$MIDDLE" --task "agy failover")" id)
out=$(STUB_CODEX=quota PATH="$AGYBIN:$CODEXBIN:$BASE" "$S/codex-lane.sh" --spec "$T/spec-agy" --files src/agy.py --repo "$REPO" --route-id "$rfo" 2>/dev/null); rc=$?
wt=$(awk '/worktree:/{print $2; exit}' <<<"$out")
check "codex quota + agy on PATH -> the same lane succeeds on agy (rc 0)" '[ $rc -eq 0 ] && grep -q "engine:   agy" <<<"$out" && grep -q "stub agy: implemented src/agy.py" <<<"$out"' "$out"
check "agy gets gemini-helium-high, headless, and runs in the worktree" 'grep -qxF gemini-helium-high "$STUB_ARGV_DIR"/agy-argv.* && grep -qxF -- -p "$STUB_ARGV_DIR"/agy-argv.* && [ "$(cat "$STUB_ARGV_DIR"/agy-cwd.*)" = "$(cd "$wt" && pwd -P)" ]'
check "agy runs under sandbox-exec: writes to HOME and the repo denied, the worktree allowed" 'p=$(cat "$STUB_ARGV_DIR"/sandbox-profile.*); grep -qF "(deny file-write* (subpath \"$(cd "$HOME" && pwd -P)\") (subpath \"$(cd "$REPO" && pwd -P)\"))" <<<"$p" && grep -qF "(subpath \"$(cd "$wt" && pwd -P)\")" <<<"$p"'
check "agy receives the harness prompt and spec via -p" 'grep -q "Files: src/agy.py" "$STUB_ARGV_DIR"/agy-argv.*'
rows=$(grep "\"id\":\"$rfo\"" "$FABLE_LEDGER" | grep '"event":"attempt"')
check "both attempts are recorded: codex unavailable, then agy ok" '[ "$(sed -n 1p <<<"$rows" | python3 -c "import json,sys; d=json.load(sys.stdin); print(d[\"lane_status\"], d[\"model\"])")" = "unavailable gpt-6.1-terra" ] && [ "$(sed -n 2p <<<"$rows" | python3 -c "import json,sys; d=json.load(sys.stdin); print(d[\"lane_status\"], d[\"model\"], d[\"effort\"])")" = "ok gemini-helium high" ]' "$rows"
"$S/codex-lane-apply.sh" --worktree "$wt" --repo "$REPO" --files src/agy.py --remove >/dev/null
check "an agy lane lands through the same apply" '[ ! -e "$wt" ] && grep -q "return a + b" "$REPO/src/agy.py"'
rm -f "$STUB_ARGV_DIR"/*
out=$(STUB_CODEX=quota STUB_AGY=quota PATH="$AGYBIN:$CODEXBIN:$BASE" "$S/codex-lane.sh" --spec "$T/spec-agy2" --files src/agy2.py --repo "$REPO" 2>/dev/null); rc=$?
check "agy unavailable too -> exit 3 naming agy, one failover only, no worktree left" '[ $rc -eq 3 ] && grep -q "Helium quota" <<<"$out" && [ "$(ls "$STUB_ARGV_DIR"/agy-argv.* | wc -l | tr -d " ")" = 1 ] && [ "$(git -C "$REPO" worktree list | wc -l)" -eq "$n0" ]' "$out"
out=$(STUB_CODEX=quota STUB_AGY=silent PATH="$AGYBIN:$CODEXBIN:$BASE" "$S/codex-lane.sh" --spec "$T/spec-agy2" --files src/agy2.py --repo "$REPO" 2>/dev/null); rc=$?
check "agy that exits 0 with a quota line and no work -> exit 3, not an empty diff" '[ $rc -eq 3 ]' "$out"
rm -f "$STUB_ARGV_DIR"/*
out=$(PATH="$AGYBIN:$BASE" "$S/codex-lane.sh" --spec "$T/spec-agy2" --files src/agy2.py --repo "$REPO" 2>/dev/null); rc=$?
check "codex missing -> agy failover as well" '[ $rc -eq 0 ] && agy_ran' "$out"
discard "$out"
rm -f "$STUB_ARGV_DIR"/*
# neon_medium: agy first, Sol on codex when agy is unavailable, one failover only.
spec src/neon.py "$T/spec-neon"; rm -f "$STUB_ARGV_DIR"/*
rne=$(route off '{"file_count":2,"verification_available":true,"prior_failures":2}'); read -ra neon_args <<<"$(field "$rne" lane_args)"
neon() { "$S/codex-lane.sh" --spec "$T/spec-neon" --files src/neon.py --repo "$REPO" "${neon_args[@]}" 2>/dev/null; }
drop() { git -C "$REPO" worktree remove --force "$(awk '/worktree:/{print $2; exit}' <<<"$1")"; }
out=$(PATH="$AGYBIN:$CODEXBIN:$BASE" neon); rc=$?
check "neon_medium lane_args run gemini-4-neon-medium on agy" '[ $rc -eq 0 ] && grep -qxF gemini-4-neon-medium "$STUB_ARGV_DIR"/agy-argv.* && grep -q "engine:   agy (Antigravity)" <<<"$out"' "$out"
drop "$out"
out=$(STUB_AGY=quota PATH="$AGYBIN:$CODEXBIN:$BASE" neon); rc=$?
check "neon unavailable -> the same lane runs on Sol medium" '[ $rc -eq 0 ] && grep -q "model:    gpt-6.2-sol" <<<"$out" && grep -q "effort:   medium" <<<"$out" && grep -q "engine:   codex (failover" <<<"$out"' "$out"
check "neon and Sol attempts share the route id" '[ "$(grep "\"event\":\"attempt\"" "$FABLE_LEDGER" | grep "$(field "$rne" id)" | tail -n 2 | python3 -c "import json,sys; print(*[d[\"lane_status\"]+\":\"+d[\"model\"] for d in map(json.loads,sys.stdin)])")" = "unavailable:gemini-4-neon ok:gpt-6.2-sol" ]'
drop "$out"
out=$(PATH="$CODEXBIN:$BASE" neon); rc=$?
check "agy missing -> Sol as well" '[ $rc -eq 0 ] && grep -q "model:    gpt-6.2-sol" <<<"$out"' "$out"
drop "$out"; rm -f "$STUB_ARGV_DIR"/*
out=$(STUB_AGY=quota STUB_CODEX=quota PATH="$AGYBIN:$CODEXBIN:$BASE" neon); rc=$?
check "neon and codex both unavailable -> exit 3, no bounce back to agy" '[ $rc -eq 3 ] && [ "$(ls "$STUB_ARGV_DIR"/agy-argv.* | wc -l | tr -d " ")" = 1 ]' "$out"
rm -f "$STUB_ARGV_DIR"/*
out=$(FABLE_AGY_FAILOVER=off STUB_CODEX=quota PATH="$AGYBIN:$CODEXBIN:$BASE" "$S/codex-lane.sh" --spec "$T/spec-agy2" --files src/agy2.py --repo "$REPO" 2>/dev/null); rc=$?
check "FABLE_AGY_FAILOVER=off -> exit 3 as before, agy never runs" '[ $rc -eq 3 ] && ! agy_ran' "$out"
out=$(STUB_CODEX=crash PATH="$AGYBIN:$CODEXBIN:$BASE" "$S/codex-lane.sh" --spec "$T/spec-auth" --files src/calc.py --repo "$REPO" 2>/dev/null); rc=$?
check "a codex task failure is not a failover (exit 1, agy never runs)" '[ $rc -eq 1 ] && ! agy_ran' "$out"

echo "Hermes failover (codex and Antigravity unavailable)"
spec src/her.py "$T/spec-her"; rm -f "$STUB_ARGV_DIR"/*
ALL3="$HERMESBIN:$AGYBIN:$CODEXBIN:$BASE"
her() { "$S/codex-lane.sh" --spec "$T/spec-her" --files src/her.py --repo "$REPO" "$@" 2>/dev/null; }
hermes_ran() { ls "$STUB_ARGV_DIR"/hermes-argv.* >/dev/null 2>&1; }
rhe=$(field "$(route off "$MIDDLE" --task "hermes failover")" id)
nw=$(git -C "$REPO" worktree list | wc -l)
out=$(STUB_CODEX=quota STUB_AGY=quota PATH="$ALL3" her --route-id "$rhe" --verify 'test -f src/her.py'); rc=$?
wt=$(awk '/worktree:/{print $2; exit}' <<<"$out")
check "codex and agy unavailable -> the lane succeeds on hermes, acceptance included" '[ $rc -eq 0 ] && grep -q "engine:   hermes (.*codex and agy unavailable" <<<"$out" && grep -q "verify:   pass" <<<"$out"' "$out"
check "hermes gets -p hermes-builder and the spec via -z, no --yolo, in the worktree" 'f=$(ls "$STUB_ARGV_DIR"/hermes-argv.*); [ "$(sed -n 1,3p "$f" | tr "\n" " ")" = "-p hermes-builder -z " ] && grep -q "Files: src/her.py" "$f" && ! grep -qx -- --yolo "$f" && [ "$(cat "$STUB_ARGV_DIR"/hermes-cwd.*)" = "$(cd "$wt" && pwd -P)" ]'
check "attempts are recorded in order: codex, Helium, hermes" '[ "$(grep "\"event\":\"attempt\"" "$FABLE_LEDGER" | grep "$rhe" | python3 -c "import json,sys; print(*[d[\"lane_status\"]+\":\"+d[\"model\"] for d in map(json.loads,sys.stdin)])")" = "unavailable:gpt-6.1-terra unavailable:gemini-helium ok:hermes-builder" ]'
check "a clean hermes run does not warn about the main repo" '! grep -q "^WARN" <<<"$out"' "$out"
drop "$out"; rm -f "$STUB_ARGV_DIR"/*
out=$(STUB_CODEX=quota PATH="$ALL3" her); rc=$?
check "agy available -> hermes never runs" '[ $rc -eq 0 ] && agy_ran && ! hermes_ran' "$out"
drop "$out"; rm -f "$STUB_ARGV_DIR"/*
for m in provider refused; do
  out=$(STUB_CODEX=quota STUB_AGY=quota STUB_HERMES=$m PATH="$ALL3" her); rc=$?
  check "hermes unavailable too ($m) -> exit 3 with its reason, each engine once, no worktree left" '[ $rc -eq 3 ] && grep -qiE "unavailable — .*(unknown provider|connection error)" <<<"$out" && [ "$(ls "$STUB_ARGV_DIR"/hermes-argv.* | wc -l | tr -d " ")" = 1 ] && [ "$(ls "$STUB_ARGV_DIR"/agy-argv.* | wc -l | tr -d " ")" = 1 ] && [ "$(git -C "$REPO" worktree list | wc -l)" -eq "$nw" ]' "$out"
  rm -f "$STUB_ARGV_DIR"/*
done
out=$(FABLE_HERMES_FAILOVER=off STUB_CODEX=quota STUB_AGY=quota PATH="$ALL3" her); rc=$?
check "FABLE_HERMES_FAILOVER=off -> exit 3 after agy" '[ $rc -eq 3 ] && agy_ran && ! hermes_ran' "$out"
rm -f "$STUB_ARGV_DIR"/*
out=$(FABLE_AGY_FAILOVER=off STUB_CODEX=quota PATH="$ALL3" her); rc=$?
check "FABLE_AGY_FAILOVER=off -> straight to hermes" '[ $rc -eq 0 ] && hermes_ran && ! agy_ran' "$out"
drop "$out"; rm -f "$STUB_ARGV_DIR"/*
out=$(STUB_AGY=quota STUB_CODEX=quota PATH="$ALL3" neon); rc=$?
check "neon_medium: Sol stays its only failover" '[ $rc -eq 3 ] && ! hermes_ran' "$out"
out=$(STUB_HERMES=escape STUB_ESCAPE="$REPO/escaped.txt" STUB_CODEX=quota STUB_AGY=quota PATH="$ALL3" her); rc=$?
check "hermes writing into the main repo is reported" 'grep -q "^WARN: .*changed while the hermes lane ran" <<<"$out"' "$out"
drop "$out"; rm -f "$REPO/escaped.txt" "$STUB_ARGV_DIR"/*

echo "Empty-diff reasons (NEED_TOOL / SCOPE_NEED) and log retention"
att() { grep "\"id\":\"$1\"" "$FABLE_LEDGER" | grep '"event":"attempt"' | tail -n 1; }
rnt=$(field "$(route off "$MIDDLE" --task "need tool")" id)
out=$(STUB_CODEX=needtool "$S/codex-lane.sh" --spec "$T/spec1" --files src/calc.py --repo "$REPO" --route-id "$rnt" 2>/dev/null); rc=$?
a=$(att "$rnt")
check "NEED_TOOL in the final message -> exit 8, status need_tool, worktree removed" '[ $rc -eq 8 ] && grep -q "status:   need_tool" <<<"$out" && [ "$(git -C "$REPO" worktree list | wc -l)" -eq "$n0" ]' "$out"
check "need_tool is recorded with the NEED_TOOL line as the reason" '[ "$(field "$a" lane_status)" = need_tool ] && [ "$(field "$a" rc)" = 8 ] && grep -q "^NEED_TOOL: tsc" <<<"$(field "$a" reason)"' "$a"
check "an empty diff keeps its log and final message" 'f=$(awk "/final:/{print \$2; exit}" <<<"$out"); l=$(awk "/log:/{print \$2; exit}" <<<"$out"); [ -f "$l" ] && grep -q "NEED_TOOL:" "$f"' "$out"
rsn=$(field "$(route off "$MIDDLE" --task "scope need")" id)
out=$(STUB_CODEX=scopeneed "$S/codex-lane.sh" --spec "$T/spec1" --files src/calc.py --repo "$REPO" --strict-scope --route-id "$rsn" 2>/dev/null); rc=$?
a=$(att "$rsn")
check "SCOPE_NEED under strict scope -> exit 9, status scope_blocked with the file named" '[ $rc -eq 9 ] && grep -q "reason:   SCOPE_NEED: tests/test_calc.py" <<<"$out" && [ "$(field "$a" lane_status)" = scope_blocked ] && grep -q "^SCOPE_NEED: tests/test_calc.py" <<<"$(field "$a" reason)"' "$out $a"
grep -q "SCOPE_NEED: <file>" "$(ls "$STUB_ARGV_DIR"/prompt.* | tail -n 1)" && ok "the preamble asks for a SCOPE_NEED line" || ng "the preamble asks for a SCOPE_NEED line"
rem=$(field "$(route off "$MIDDLE" --task "empty")" id)
out=$(STUB_CODEX=nothing "$S/codex-lane.sh" --spec "$T/spec1" --files src/calc.py --repo "$REPO" --route-id "$rem" 2>/dev/null); rc=$?
a=$(att "$rem")
check "a bare empty diff stays exit 1 / empty_diff, keeps its log, and records the final line" '[ $rc -eq 1 ] && [ -f "$(awk "/log:/{print \$2; exit}" <<<"$out")" ] && [ "$(field "$a" lane_status)" = empty_diff ] && [ "$(field "$a" reason)" = done ]' "$out $a"
# Three empty diffs in the last 20 lanes of one model/effort: a regression warning, never a retry.
el="$T/empty-ledger.jsonl"
row() { printf '{"event":"attempt","id":"%s","lane_status":"%s","model":"%s","effort":"low"}' "$1" "$2" "$3"; }
elane() { FABLE_LEDGER="$el" STUB_CODEX=nothing "$S/codex-lane.sh" --spec "$T/spec1" --files src/calc.py --repo "$REPO" --route-id "$1" --model gpt-6.1-terra --effort low 2>/dev/null; }
{ row a empty_diff gpt-6.1-terra; row b empty_diff other-model; echo; row c unavailable gpt-6.1-terra; echo; } > "$el"
out=$(elane e1); rc=$?
check "two empty diffs in the window: no regression warning" '[ $rc -eq 1 ] && ! grep -q "WARN:.*lanes were empty" <<<"$out"' "$out"
out=$(elane e2); rc=$?
check "the third empty diff warns, counts objects sharing a line, and still exits 1" '[ $rc -eq 1 ] && grep -q "WARN:.*3 of the last 3 gpt-6.1-terra/low lanes were empty" <<<"$out"' "$out"
check "an empty diff is never re-run by the lane" '[ "$(grep -c "\"id\": *\"e2\"" "$el")" -eq 1 ]' "$(cat "$el")"
{ row a empty_diff gpt-6.1-terra; echo; row b empty_diff gpt-6.1-terra; echo; for k in {1..19}; do row "k$k" ok gpt-6.1-terra; echo; done; } > "$el"
out=$(elane e3)
check "empty diffs older than the last 20 lanes do not warn" '! grep -q "WARN:.*lanes were empty" <<<"$out"' "$out"
rag=$(field "$(route off "$MIDDLE" --task "agy scope need")" id)
out=$(STUB_CODEX=quota STUB_AGY=scopeneed PATH="$AGYBIN:$CODEXBIN:$BASE" "$S/codex-lane.sh" --spec "$T/spec-agy2" --files src/agy2.py --repo "$REPO" --strict-scope --route-id "$rag" 2>/dev/null); rc=$?
a=$(att "$rag")
check "agy failover: SCOPE_NEED -> exit 9, scope_blocked, final message kept" '[ $rc -eq 9 ] && grep -q "engine:   agy" <<<"$out" && [ "$(field "$a" lane_status)" = scope_blocked ] && grep -q "SCOPE_NEED:" "$(awk "/final:/{print \$2; exit}" <<<"$out")"' "$out $a"

echo "Ignored dependencies linked into the lane; --seed"
R3="$T/repo-deps"; mkrepo "$R3"
( cd "$R3" && printf 'node_modules/\n.venv/\n/data/\n' > .gitignore && git add .gitignore && git commit -qm ignore
  mkdir -p node_modules/.bin packages/a/node_modules/x .venv/bin data
  printf '#!/bin/sh\necho tsc\n' > node_modules/.bin/tsc; chmod +x node_modules/.bin/tsc
  echo "module.exports = 1" > packages/a/node_modules/x/index.js; echo py > .venv/bin/python; echo "a,b" > data/rows.csv )
deps_snap() { ( cd "$R3" && find node_modules packages .venv data -print | sort; cat node_modules/.bin/tsc ) | cksum; }
d0=$(deps_snap)
dverify='test -x node_modules/.bin/tsc && test -f packages/a/node_modules/x/index.js && test -f .venv/bin/python && test -f data/rows.csv'
out=$("$S/codex-lane.sh" --spec "$T/spec1" --files src/calc.py --repo "$R3" --seed data/rows.csv --verify "$dverify" 2>/dev/null); rc=$?
wt=$(awk '/worktree:/{print $2; exit}' <<<"$out")
check "node_modules (any depth) and .venv from the main repo are visible in the lane; --seed copies an ignored file" '[ $rc -eq 0 ] && grep -q "verify:   pass" <<<"$out"' "$out"
check "dependencies are symlinks to the main repo; the seed is a copy" '[ "$(readlink "$wt/node_modules")" = "$(cd "$R3" && pwd)/node_modules" ] && [ -L "$wt/packages/a/node_modules" ] && [ -L "$wt/.venv" ] && [ -f "$wt/data/rows.csv" ] && [ ! -L "$wt/data/rows.csv" ]'
check "links are reported but are not lane output" 'grep -A1 "linked:" <<<"$out" >/dev/null && [ "$(sed -n "/touched:/,/^  [a-z]/p" <<<"$out" | grep -c "^    ")" -eq 1 ] && grep -q "^applicable=src/calc.py$" "$wt.lane"' "$out"
"$S/codex-lane-apply.sh" --worktree "$wt" --repo "$R3" --remove >/dev/null
check "apply --remove lands only the lane file and leaves the link targets intact" '[ ! -e "$wt" ] && grep -q "return a + b" "$R3/src/calc.py" && [ ! -L "$R3/node_modules" ] && [ "$(deps_snap)" = "$d0" ]'
out=$(STUB_CODEX=commit "$S/codex-lane.sh" --spec "$T/spec-net" --files src/net.py --repo "$R3" 2>/dev/null); rc=$?
check "a codex that commits the links still touches only its file" '[ $rc -eq 0 ] && [ "$(sed -n "/touched:/,/^  [a-z]/p" <<<"$out" | grep -c "^    ")" -eq 1 ] && ! grep -q "SCOPE\|OUTSIDE" <<<"$out"' "$out"
wt=$(awk '/worktree:/{print $2; exit}' <<<"$out"); git -C "$R3" worktree remove --force "$wt"
check "removing a lane worktree never removes the link targets" '[ ! -e "$wt" ] && [ "$(deps_snap)" = "$d0" ]'
out=$("$S/codex-lane.sh" --spec "$T/spec1" --files src/calc.py --repo "$R3" --seed ../etc 2>&1); rc=$?
check "--seed outside the repo -> exit 5" '[ $rc -eq 5 ]' "$out"
rm -f "$STUB_ARGV_DIR"/*
out=$(FABLE_AGY_MODEL=gemini-4-carbon FABLE_AGY_EFFORT=medium STUB_CODEX=quota PATH="$AGYBIN:$CODEXBIN:$BASE" "$S/codex-lane.sh" --spec "$T/spec-agy2" --files src/agy2.py --repo "$REPO" 2>/dev/null)
check "config env picks the agy model and effort" 'grep -qxF gemini-4-carbon-medium "$STUB_ARGV_DIR"/agy-argv.*' "$out"
discard "$out"
"$S/codex-lane.sh" --spec "$T/spec-agy2" --files src/agy2.py --repo "$REPO" --engine agy --effort max >/dev/null 2>&1; rc=$?
check "--engine agy refuses effort max; an unknown engine is refused" '[ $rc -eq 5 ] && { "$S/codex-lane.sh" --spec "$T/spec-agy2" --files src/agy2.py --repo "$REPO" --engine gpt >/dev/null 2>&1; [ $? -eq 5 ]; }'

echo "Lane attempts are recorded automatically"
rid=$(field "$(STUB_CHOICE=luna_low STUB_CONF=0.91 PATH="$JEVBIN:$PATH" route shadow "$MIDDLE" --task "attempt test")" id)
att() { grep "\"event\":\"attempt\"" "$FABLE_LEDGER" | grep "\"id\":\"$rid\"" | sed -n "${1}p"; }
spec src/mul.py "$T/spec-mul"
out=$(STUB_CODEX=quota "$S/codex-lane.sh" --spec "$T/spec-mul" --files src/mul.py --repo "$REPO" --route-id "$rid" 2>/dev/null)
a=$(att 1)
check "an unavailable run is recorded with its reason" '[ "$(field "$a" lane_status)/$(field "$a" attempt)" = unavailable/1 ] && grep -q "usage limit" <<<"$(field "$a" reason)"' "$a"
out=$("$S/codex-lane.sh" --spec "$T/spec-mul" --files src/mul.py --repo "$REPO" --route-id "$rid" 2>/dev/null)
a=$(att 2)
check "a successful run is recorded: status, attempt no., model, effort, touched" '[ "$(field "$a" lane_status)|$(field "$a" attempt)|$(field "$a" model)|$(field "$a" effort)|$(field "$a" touched)|$(field "$a" scope_violations)" = "ok|2|gpt-6.1-terra|low|1|0" ] && [ -n "$(field "$a" duration_s)" ]' "$a"
check "recording does not change the lane report or exit" 'grep -q "LANE REPORT" <<<"$out" && ! grep -q "\"event\"" <<<"$out"' "$out"
discard "$out"
"$S/codex-lane.sh" --spec "$T/spec-mul" --files src/mul.py --repo "$REPO" --route-id "$rid" --effort ultra >/dev/null 2>&1
a=$(att 3)
check "a refused run (bad effort) is recorded as blocked" '[ "$(field "$a" lane_status)/$(field "$a" rc)" = blocked/5 ]' "$a"
out=$(STUB_CODEX=violation "$S/codex-lane.sh" --spec "$T/spec-mul" --files src/mul.py --repo "$REPO" --route-id "$rid" 2>/dev/null)
a=$(att 4)
check "scope violations are counted in the attempt row" '[ "$(field "$a" scope_violations)" = 1 ]' "$a"
discard "$out"
n=$(wc -l < "$FABLE_LEDGER")
"$S/codex-lane.sh" --spec "$T/spec-mul" --files src/mul.py --repo "$REPO" --route-id 'bad id;rm' >/dev/null 2>&1; rc=$?
check "a malformed --route-id is refused and writes nothing" '[ $rc -eq 5 ] && [ "$(wc -l < "$FABLE_LEDGER")" -eq "$n" ]'
out=$(FABLE_LEDGER=off "$S/codex-lane.sh" --spec "$T/spec-mul" --files src/mul.py --repo "$REPO" --route-id "$rid" 2>/dev/null); rc=$?
check "ledger off: the lane still runs and writes no row" '[ $rc -eq 0 ] && [ "$(wc -l < "$FABLE_LEDGER")" -eq "$n" ]' "$out"
discard "$out"
reset_jev
out=$(PATH="$BASE" "$S/codex-lane.sh" --spec "$T/spec-mul" --files src/mul.py --repo "$REPO" 2>/dev/null); rc=$?
u=$(tail -n 1 "$FABLE_LEDGER")
check "without --route-id the run is still recorded, as unrouted" '[ $rc -eq 3 ] && [ "$(field "$u" unrouted)" = True ] && [ "$(field "$u" event)" = attempt ]' "$u"
d=$(grep "\"id\":\"$(field "$u" id)\"" "$FABLE_LEDGER" | grep '"event":"decision"' | tail -n 1)
check "an unrouted high-floor run is backfilled and skipped as a single option" '[ "$(field "$d" backfilled)" = True ] && [ "$(field "$d" jev_status)|$(field "$d" skip_reason)" = "skipped|single_option" ]' "$d"
o=$(python3 "$S/fable-route.py" outcome --id "$rid" --outcome success)
check "outcome fills attempts and duration from lane rows" '[ "$(field "$o" attempts)" = 4 ] && [ -n "$(field "$o" duration_s)" ]' "$o"
rep=$(python3 "$S/routing-report.py" --json)
check "report shows lane attempts per route and shadow disagreements from lanes" 'python3 -c "
import json,sys; d=json.loads(sys.argv[1])[\"current_policy\"]; l=d[\"lane_attempts\"][\"by_route\"][\"terra_low\"]
assert l[\"n\"]>=1 and l[\"avg_attempts\"]>=1, l
assert any(k.startswith(\"jev=luna_low ran=terra_low\") for k in d[\"shadow_disagreement_lanes\"]), d[\"shadow_disagreement_lanes\"]
" "$rep"' "$rep"
check "report shows compliance: routed rate, unrouted runs, outcome rates, open decisions" 'python3 -c "
import json,sys; c=json.loads(sys.argv[1])[\"current_policy\"][\"compliance\"]
assert c[\"unrouted_lane_runs\"]>=1 and 0<c[\"routed_lane_run_rate\"]<1, c
assert c[\"outcome_rate\"] is not None and c[\"outcome_rate_codex_routes\"] is not None, c
assert c[\"codex_decisions_without_lane_run\"]>=1 and c[\"open_decisions_recent\"], c
" "$rep"' "$rep"

ALIAS_REPORT="$T/route-aliases.jsonl"
printf '%s\n' '{"event":"decision","policy_version":"5.12.0","actual_route":"sol_high"}' '{"event":"decision","policy_version":"5.12.0","actual_route":"sol_medium"}' '{"event":"decision","policy_version":"5.12.0","actual_route":"luna_max"}' '{"event":"decision","policy_version":"5.12.0","actual_route":"luna_high"}' > "$ALIAS_REPORT"
rep=$(python3 "$S/routing-report.py" --ledger "$ALIAS_REPORT" --json)
check "report folds sol_high into sol_medium and preserves old luna_max and luna_high rows" 'python3 -c "
import json,sys; d=json.loads(sys.argv[1])[\"current_policy\"][\"route_distribution\"]
assert d[\"sol_medium\"]==2 and d[\"luna_max\"]==1 and d[\"luna_high\"]==1 and \"sol_high\" not in d and \"terra_low\" not in d, d
" "$rep"' "$rep"

echo "Unrouted lanes are backfilled"
PATH="$JEVBIN:$CODEXBIN:$BASE"; reset_jev; rm -f "$STUB_ARGV_DIR"/*
printf '## Objective\nAdd rounding to the price formatter\n\nFiles: src/mul.py\n\n## Verification\npytest -q\n' > "$T/spec-bf"
dec() { grep '"event":"decision"' "$FABLE_LEDGER" | grep "\"id\":\"$1\"" | tail -n 1; }
last_attempt() { grep '"event":"attempt"' "$FABLE_LEDGER" | tail -n 1; }
out=$(STUB_CHOICE=luna_low STUB_CONF=0.95 "$S/codex-lane.sh" --spec "$T/spec-bf" --files src/mul.py --repo "$REPO" 2>/dev/null); rc=$?
a=$(last_attempt); bid=$(field "$a" id); d=$(dec "$bid")
check "lane without --route-id still succeeds" '[ $rc -eq 0 ]' "$out"
check "attempt joins a backfilled decision and stays unrouted" '[ "$(field "$a" unrouted)" = True ] && [ "$(field "$d" backfilled)" = True ] && ! grep -q "^unrouted-" <<<"$bid"' "$a / $d"
check "shadow Jev answer is logged beside the route that ran" '[ "$(field "$d" jev_status)|$(field "$d" jev_route)|$(field "$d" actual_route)|$(field "$d" decided_by)|$(field "$d" model)" = "shadow|luna_low|terra_low|lane|gpt-6.1-terra" ]' "$d"
check "objective and verification are read off the spec" '[ "$(field "$d" task)" = "Add rounding to the price formatter" ] && [ "$(field "$d" floor)" = luna_low ]' "$d"
check "Jev sees the objective and file count, not the spec body" 'grep -q "Add rounding" "$STUB_JEV_LOG" && ! grep -q "pytest" "$STUB_JEV_LOG"' "$(cat "$STUB_JEV_LOG" 2>/dev/null)"
check "the backfilled decision logs that same state as jev_input" 'same_input "$d" && ! grep -q pytest <<<"$d"' "$d"
check "LANE REPORT names the backfilled route id" 'grep -q "route id: $bid" <<<"$out"' "$out"
discard "$out"
rm -f "$STUB_ARGV_DIR"/*
out=$(STUB_CHOICE=luna_low STUB_CONF=0.99 FABLE_JEV_MODE=active "$S/codex-lane.sh" --spec "$T/spec-bf" --files src/mul.py --repo "$REPO" 2>/dev/null)
d=$(dec "$(field "$(last_attempt)" id)")
check "active mode: a confident Jev still cannot change a running lane" 'argv_has gpt-6.1-terra && ! argv_has gpt-6.2-sol && [ "$(field "$d" jev_status)/$(field "$d" actual_route)" = shadow/terra_low ]' "$d"
discard "$out"
out=$("$S/codex-lane.sh" --spec "$T/spec-bf" --files src/mul.py --repo "$REPO" --model gpt-6.2-sol --effort xhigh 2>/dev/null)
d=$(dec "$(field "$(last_attempt)" id)")
check "strong model at xhigh is not passed off as sol_medium: unmapped, real model/effort kept" '[ "$(field "$d" actual_route)|$(field "$d" model)|$(field "$d" effort)" = "unmapped|gpt-6.2-sol|xhigh" ]' "$d"
discard "$out"
out=$("$S/codex-lane.sh" --spec "$T/spec-bf" --files src/mul.py --repo "$REPO" --model gpt-6.2-sol --effort high 2>/dev/null)
d=$(dec "$(field "$(last_attempt)" id)")
check "strong model at old high effort backfills as unmapped" '[ "$(field "$d" actual_route)|$(field "$d" model)|$(field "$d" effort)" = "unmapped|gpt-6.2-sol|high" ]' "$d"
discard "$out"
out=$("$S/codex-lane.sh" --spec "$T/spec-bf" --files src/mul.py --repo "$REPO" --model gpt-6.2-sol --effort medium 2>/dev/null)
d=$(dec "$(field "$(last_attempt)" id)")
check "sol medium backfill -> sol_medium" '[ "$(field "$d" actual_route)|$(field "$d" model)|$(field "$d" effort)" = "sol_medium|gpt-6.2-sol|medium" ]' "$d"
discard "$out"
out=$("$S/codex-lane.sh" --spec "$T/spec-bf" --files src/mul.py --repo "$REPO" --model gpt-6.1-terra --effort medium 2>/dev/null)
d=$(dec "$(field "$(last_attempt)" id)")
check "Terra medium backfill -> terra_medium" '[ "$(field "$d" actual_route)|$(field "$d" model)|$(field "$d" effort)" = "terra_medium|gpt-6.1-terra|medium" ]' "$d"
discard "$out"
out=$("$S/codex-lane.sh" --spec "$T/spec-bf" --files src/mul.py --repo "$REPO" --model gpt-6-luna --effort max 2>/dev/null)
d=$(dec "$(field "$(last_attempt)" id)")
check "Luna max effort backfill is unmapped" '[ "$(field "$d" actual_route)|$(field "$d" effort)" = "unmapped|max" ]' "$d"
discard "$out"
rm -f "$STUB_ARGV_DIR"/*
out=$("$S/codex-lane.sh" --spec "$T/spec-bf" --files src/mul.py --repo "$REPO" --effort max 2>/dev/null)
a=$(last_attempt); d=$(dec "$(field "$a" id)")
check "default model at max backfill is unmapped, not terra_medium" '[ "$(field "$d" actual_route)|$(field "$d" effort)|$(field "$a" effort)" = "unmapped|max|max" ] && argv_has model_reasoning_effort=max' "$d"
discard "$out"
out=$("$S/codex-lane.sh" --spec "$T/spec-bf" --files src/mul.py --repo "$REPO" --effort xhigh 2>/dev/null)
d=$(dec "$(field "$(last_attempt)" id)")
check "default model at xhigh backfill is unmapped, never folded into terra_low" '[ "$(field "$d" actual_route)|$(field "$d" effort)" = "unmapped|xhigh" ]' "$d"
discard "$out"
out=$("$S/codex-lane.sh" --spec "$T/spec-bf" --files src/mul.py --repo "$REPO" --effort high 2>/dev/null)
d=$(dec "$(field "$(last_attempt)" id)")
check "Terra high backfill is unmapped, policy_version on decision and attempt" '[ "$(field "$d" actual_route)|$(field "$d" policy_version)|$(field "$(last_attempt)" policy_version)" = "unmapped|5.12.0|5.12.0" ]' "$d"
discard "$out"
out=$("$S/codex-lane.sh" --spec "$T/spec-bf" --files src/mul.py --repo "$REPO" --effort low 2>/dev/null)
d=$(dec "$(field "$(last_attempt)" id)")
check "Terra low default pair maps to terra_low" '[ "$(field "$(FABLE_CODEX_DEFAULT_MODEL=gpt-6.1-terra FABLE_CODEX_DEFAULT_EFFORT=low python3 "$S/fable-route.py" backfill --model gpt-6.1-terra --effort low --file-count 2)" actual_route)" = terra_low ]'
check "Luna low configured light pair maps to luna_low" '[ "$(field "$(FABLE_CODEX_LIGHT_MODEL=gpt-6-luna python3 "$S/fable-route.py" backfill --model gpt-6-luna --effort low --file-count 2)" actual_route)" = luna_low ]'
check "Terra medium pair maps to terra_medium" '[ "$(field "$(FABLE_CODEX_DEEP_MODEL=gpt-6.1-terra python3 "$S/fable-route.py" backfill --model gpt-6.1-terra --effort medium --file-count 2)" actual_route)" = terra_medium ]'
check "a pair shared by two routes is unmapped" '[ "$(field "$(FABLE_CODEX_DEEP_EFFORT=low python3 "$S/fable-route.py" backfill --model gpt-6.1-terra --effort low --file-count 2)" actual_route)" = unmapped ]'
check "Luna high pair is unmapped" '[ "$(field "$(FABLE_CODEX_LIGHT_MODEL=gpt-6-luna python3 "$S/fable-route.py" backfill --model gpt-6-luna --effort high --file-count 2)" actual_route)" = unmapped ]'
check "default model at low effort is recorded as terra_low" '[ "$(field "$d" actual_route)" = terra_low ]' "$d"
discard "$out"
reset_jev
out=$(FABLE_JEV_MODE=off "$S/codex-lane.sh" --spec "$T/spec-bf" --files src/mul.py --repo "$REPO" 2>/dev/null)
d=$(dec "$(field "$(last_attempt)" id)")
check "Jev off: decision backfilled, Jev never called" '[ "$(field "$d" backfilled)/$(field "$d" jev_mode)" = True/off ] && [ ! -e "$STUB_JEV_MARK" ] && ! grep -q "\"jev_input\"" <<<"$d"' "$d"
discard "$out"
n=$(wc -l < "$FABLE_LEDGER")
out=$(FABLE_LEDGER=off "$S/codex-lane.sh" --spec "$T/spec-bf" --files src/mul.py --repo "$REPO" 2>/dev/null); rc=$?
check "ledger off: no backfill, no Jev call, lane still runs" '[ $rc -eq 0 ] && [ ! -e "$STUB_JEV_MARK" ] && [ "$(wc -l < "$FABLE_LEDGER")" -eq "$n" ]' "$out"
discard "$out"
printf 'Objective: tidy the helpers.\nFiles: src/calc.py, src/mul.py\n' > "$T/spec-bf2"
reset_jev
out=$(STUB_JEV=sleep FABLE_JEV_TIMEOUT=1 "$S/codex-lane.sh" --spec "$T/spec-bf2" --files "src/calc.py, src/mul.py" --repo "$REPO" 2>/dev/null); rc=$?
d=$(dec "$(field "$(last_attempt)" id)")
check "a high-floor backfill skips Jev as a single option, lane runs" '[ $rc -eq 0 ] && [ "$(field "$d" jev_status)|$(field "$d" skip_reason)" = "skipped|single_option" ] && [ "$(field "$d" task)" = "tidy the helpers." ]' "$d"
check "no verification line: floor stays terra_low" '[ "$(field "$d" floor)" = terra_low ]' "$d"
discard "$out"
reset_jev; reset_imajev; imajev_says '{"choice":"luna_low","conf":0.93}'; rm -f "$STUB_ARGV_DIR"/*
out=$(STUB_CHOICE=terra_low STUB_CONF=0.9 FABLE_IMAJEV_MODE=shadow FABLE_IMAJEV_URL="$IMAJEV_URL" FABLE_IMAJEV_EXPERIMENT_TAG=lane-test \
      "$S/codex-lane.sh" --spec "$T/spec-bf" --files src/mul.py --repo "$REPO" 2>/dev/null); rc=$?
d=$(dec "$(field "$(last_attempt)" id)")
check "unrouted lane + Imajev shadow: both answers on the backfilled decision, same input, the lane's model unchanged" '[ $rc -eq 0 ] && [ "$(field "$d" backfilled)|$(field "$d" decided_by)|$(field "$d" actual_route)|$(field "$d" jev_route)|$(field "$d" imajev_route)|$(field "$d" imajev_experiment_tag)" = "True|lane|terra_low|terra_low|luna_low|lane-test" ] && same_decision "$d" && argv_has gpt-6.1-terra && ! argv_has gpt-6.2-sol' "$d"
discard "$out"
rep=$(python3 "$S/routing-report.py" --json)
check "report: backfills counted, unrouted runs not counted as routed, shadow evidence joins" 'python3 -c "
import json,sys; d=json.loads(sys.argv[1])[\"current_policy\"]; c=d[\"compliance\"]
assert c[\"backfilled_decisions\"]>=5 and c[\"routed_lane_run_rate\"]<0.5, c
assert d[\"jev\"][\"consulted_on_backfill\"]>=1, d[\"jev\"]
assert \"jev=luna_low ran=terra_low\" in d[\"shadow_disagreement_lanes\"], d[\"shadow_disagreement_lanes\"]
" "$rep"' "$rep"
PATH="$CODEXBIN:$BASE"; reset_jev

echo "Scope: expected by default, strict on request"
REPO="$T/repo2"; mkrepo "$REPO"; rm -f "$STUB_ARGV_DIR"/*
out=$(STUB_CODEX=violation "$S/codex-lane.sh" --spec "$T/spec1" --files src/calc.py --repo "$REPO" 2>/dev/null)
wt=$(awk '/worktree:/{print $2; exit}' <<<"$out")
check "codex gets the harness preamble and the expected-scope rule before the spec" 'p=$(cat "$STUB_ARGV_DIR"/prompt.*) && grep -q "Harness notes" <<<"$p" && grep -q "expected scope" <<<"$p" && grep -q NEED_TOOL <<<"$p" && [ "$(grep -n "^Files: src/calc.py" <<<"$p" | cut -d: -f1)" -gt "$(grep -n "Harness notes" <<<"$p" | cut -d: -f1)" ]' "$(cat "$STUB_ARGV_DIR"/prompt.* 2>/dev/null)"
check "an out-of-scope path codex did not name is reported as not applied" 'grep -A1 "OUTSIDE EXPECTED SCOPE" <<<"$out" | grep -q "docs/README.md.*not named: not applied"' "$out"
"$S/codex-lane-apply.sh" --worktree "$wt" --repo "$REPO" --remove >/dev/null
check "apply without --files lands the scope, not the unnamed path; uncommitted work intact" 'grep -q "a + b" "$REPO/src/calc.py" && grep -q "OTHER LANE UNCOMMITTED WORK" "$REPO/docs/README.md" && ! grep -q stray "$REPO/docs/README.md" && [ ! -e "$wt" ] && [ ! -e "$wt.lane" ]'

REPO="$T/repo4"; mkrepo "$REPO"
rid=$(field "$(route off '{"objective":"x","file_count":1,"verification_available":true}')" id)
out=$(STUB_CODEX=extra "$S/codex-lane.sh" --spec "$T/spec1" --files src/calc.py --repo "$REPO" --route-id "$rid" 2>/dev/null)
wt=$(awk '/worktree:/{print $2; exit}' <<<"$out")
check "an adjacent file codex names is reported as applied" 'grep -q "src/helper.py.*named by codex: applied" <<<"$out"' "$out"
a=$(grep "\"id\":\"$rid\"" "$FABLE_LEDGER" | grep '"event":"attempt"' | tail -n 1)
check "attempt row counts the out-of-scope path (same field as 5.4)" '[ "$(field "$a" scope_violations)" = 1 ] && [ -z "$(field "$a" strict_scope)" ]' "$a"
"$S/codex-lane-apply.sh" --worktree "$wt" --repo "$REPO" --remove >/dev/null; rc=$?
check "default scope: the named adjacent file lands with the lane" '[ $rc -eq 0 ] && [ -f "$REPO/src/helper.py" ] && grep -q "a + b" "$REPO/src/calc.py"'

REPO="$T/repo5"; mkrepo "$REPO"; rm -f "$STUB_ARGV_DIR"/*
out=$(STUB_CODEX=extra "$S/codex-lane.sh" --spec "$T/spec1" --files src/calc.py --repo "$REPO" --strict-scope --route-id "$rid" 2>/dev/null)
wt=$(awk '/worktree:/{print $2; exit}' <<<"$out")
check "strict scope: codex is told the strict rule" 'grep -q "Strict scope" "$STUB_ARGV_DIR"/prompt.*'
check "strict scope: even a named extra path is a violation" 'grep -A1 "SCOPE VIOLATIONS" <<<"$out" | grep -q src/helper.py' "$out"
a=$(grep "\"id\":\"$rid\"" "$FABLE_LEDGER" | grep '"event":"attempt"' | tail -n 1)
check "strict scope is recorded on the attempt" '[ "$(field "$a" strict_scope)" = True ]' "$a"
res=$("$S/codex-lane-apply.sh" --worktree "$wt" --repo "$REPO" --files src/calc.py,src/helper.py --remove 2>&1); rc=$?
check "strict scope: apply refuses the extra path even when named in --files, keeps the worktree" '[ $rc -eq 7 ] && grep -q "refused (strict scope): src/helper.py" <<<"$res" && [ ! -e "$REPO/src/helper.py" ] && grep -q "a + b" "$REPO/src/calc.py" && [ -d "$wt" ]' "$res"
discard "$out"; rm -f "$wt.lane" "$wt.prompt"

echo "Acceptance verification runs once, in the harness"
REPO="$T/repo6"; mkrepo "$REPO"
rid=$(field "$(route off '{"objective":"x","file_count":1,"verification_available":true}')" id)
out=$("$S/codex-lane.sh" --spec "$T/spec1" --files src/calc.py --repo "$REPO" --route-id "$rid" --verify "grep -q 'a + b' src/calc.py" 2>/dev/null); rc=$?
a=$(grep "\"id\":\"$rid\"" "$FABLE_LEDGER" | grep '"event":"attempt"' | tail -n 1)
check "passing acceptance: exit 0, report and attempt row say pass" '[ $rc -eq 0 ] && grep -q "verify:   pass" <<<"$out" && [ "$(field "$a" verify)|$(field "$a" lane_status)" = "pass|ok" ] && [ -n "$(field "$a" verify_s)" ]' "$out $a"
v=$(printf '{}' | FABLE_JEV_MODE=off python3 "$S/fable-route.py" review --id "$rid")
check "review gate takes verification from the lane's acceptance run" '[ "$(field "$v" verification_source)" = lane ] && [ "$(field "$v" review)" = self_review ] && [ "$(field "$v" rule)" = ordinary ]' "$v"
discard "$out"; rm -f "$(awk '/worktree:/{print $2; exit}' <<<"$out").lane"
out=$("$S/codex-lane.sh" --spec "$T/spec1" --files src/calc.py --repo "$REPO" --route-id "$rid" --verify "echo acceptance-output; exit 3" 2>/dev/null); rc=$?
wt=$(awk '/worktree:/{print $2; exit}' <<<"$out")
a=$(grep "\"id\":\"$rid\"" "$FABLE_LEDGER" | grep '"event":"attempt"' | tail -n 1)
check "failing acceptance: exit 6, output tail shown, worktree kept, lane_status still codex's own" '[ $rc -eq 6 ] && grep -q "verify:   FAIL" <<<"$out" && grep -q acceptance-output <<<"$out" && [ -d "$wt" ] && [ "$(field "$a" verify)|$(field "$a" lane_status)" = "fail|ok" ]' "$out $a"
v=$(printf '{"file_count":1,"mechanical":true}' | FABLE_JEV_MODE=off python3 "$S/fable-route.py" review --id "$rid")
check "a failed lane acceptance never gets review none" '[ "$(field "$v" review)|$(field "$v" rule)|$(field "$v" verification_source)" = "self_review|verification_not_passed|lane" ]' "$v"
v=$(printf '{"file_count":1,"mechanical":true,"verification_passed":true}' | FABLE_JEV_MODE=off python3 "$S/fable-route.py" review --id "$rid")
check "a stated pass against the lane's recorded fail is refused and logged as a conflict" '[ "$(field "$v" verification_source)|$(field "$v" verification_conflict)|$(field "$v" verification_state)|$(field "$v" review)" = "lane|True|fail|self_review" ]' "$v"
before=$(cat "$REPO/src/calc.py")
res=$("$S/codex-lane-apply.sh" --worktree "$wt" --repo "$REPO" --remove 2>&1); rc=$?
check "apply refuses a lane whose acceptance failed; nothing written" '[ $rc -eq 6 ] && [ "$(cat "$REPO/src/calc.py")" = "$before" ] && [ -d "$wt" ]' "$res"
res=$("$S/codex-lane-apply.sh" --worktree "$wt" --repo "$REPO" --remove --force 2>&1); rc=$?
check "apply --force without --reason is refused; nothing written" '[ $rc -eq 5 ] && [ "$(cat "$REPO/src/calc.py")" = "$before" ] && [ -d "$wt" ]' "$res"
res=$("$S/codex-lane-apply.sh" --worktree "$wt" --repo "$REPO" --remove --force --reason "user accepted the failing check" 2>&1); rc=$?
ap=$(grep '"event":"apply"' "$FABLE_LEDGER" | grep "\"id\":\"$rid\"" | tail -n 1)
check "apply --force --reason lands it anyway, says it is not a pass, and the ledger records the override" '[ $rc -eq 0 ] && grep -q "a + b" "$REPO/src/calc.py" && grep -q "verify: fail — NOT a pass" <<<"$res" && [ "$(field "$ap" forced)|$(field "$ap" verify_state)|$(field "$ap" reason)" = "True|fail|user accepted the failing check" ]' "$res $ap"
o=$(python3 "$S/fable-route.py" outcome --id "$rid" --outcome success --verdict fix_first --findings 2)
check "outcome records the last acceptance result and the review verdict/findings" '[ "$(field "$o" verify)|$(field "$o" review_verdict)|$(field "$o" review_findings)" = "fail|fix_first|2" ]' "$o"

echo "Apply never overwrites newer main-tree work"
REPO="$T/repo7"; mkrepo "$REPO"
out=$("$S/codex-lane.sh" --spec "$T/spec1" --files src/calc.py --repo "$REPO" 2>/dev/null)
wt=$(awk '/worktree:/{print $2; exit}' <<<"$out")
echo "# edited in the main tree after the lane started" >> "$REPO/src/calc.py"
res=$("$S/codex-lane-apply.sh" --worktree "$wt" --repo "$REPO" --remove 2>&1); rc=$?
check "a path changed in the main tree since seeding is a conflict: skipped, worktree kept" '[ $rc -eq 7 ] && grep -q "CONFLICT.*src/calc.py" <<<"$res" && grep -q "edited in the main tree" "$REPO/src/calc.py" && [ -d "$wt" ]' "$res"
discard "$out"; rm -f "$wt.lane" "$wt.prompt"
out=$(STUB_CODEX=commit "$S/codex-lane.sh" --spec "$T/spec-mul" --files src/mul.py --repo "$REPO" 2>/dev/null); rc=$?
check "a codex that commits in its worktree is not misread as an empty diff" '[ $rc -eq 0 ] && grep -A1 "touched:" <<<"$out" | grep -q src/mul.py' "$out"
discard "$out"
out=$(STUB_CODEX=sleep "$S/codex-lane.sh" --spec "$T/spec1" --files src/calc.py --repo "$REPO" --timeout 1 2>/dev/null); rc=$?
check "timeout: the lane prints codex's handoff file itself" '[ $rc -eq 4 ] && grep -A2 "handoff:" <<<"$out" | grep -q "NEXT: write src/calc.py"' "$out"
discard "$out"

echo "Acceptance harness 5.10: verification that covers what lands"
PATH="$BASE"
r=$(route off '{"objective":"Rotate session tokens","file_count":1,"security_sensitive":true,"verification_available":true}')
check "high-risk work requires verification: recorded, in lane_args and the declare line" '[ "$(field "$r" verify_required)|$(field "$r" verify_required_reason)" = "True|security_sensitive" ] && grep -q -- "--require-verify" <<<"$(field "$r" lane_args)" && grep -q "\[verify required\]" <<<"$(field "$r" declare)"' "$r"
r=$(route off '{"objective":"Fix a typo in the README","file_count":1,"mechanical":true,"verification_available":false}')
check "a low-risk typo fix does not require verification (no over-constraint)" '[ -z "$(field "$r" verify_required)" ] && ! grep -q require-verify <<<"$(field "$r" lane_args)"' "$r"
r=$(route off "$MIDDLE")
check "ordinary work keeps verification optional" '[ -z "$(field "$r" verify_required)" ]' "$r"
r=$(route off '{"file_count":2,"verification_available":true,"verification_required":true}')
check "the project can require verification (verification_required), route unchanged" '[ "$(field "$r" verify_required_reason)|$(field "$r" actual_route)" = "requested|terra_low" ]' "$r"
r=$(route off '{"file_count":2,"verification_available":true,"strict_scope":true}')
check "requested strict scope also requires verification" '[ "$(field "$r" verify_required_reason)" = strict_scope ]' "$r"
PATH="$JEVBIN:$BASE"; reset_jev; export STUB_CHOICE=terra_low STUB_CONF=0.9
r=$(route active '{"file_count":4,"verification_available":true,"verification_required":true}')
check "verification_required is never sent to Jev; Jev still answers the route" '[ -e "$STUB_JEV_MARK" ] && ! grep -q verification_required "$STUB_JEV_LOG" && [ "$(field "$r" verify_required)" = True ]' "$(cat "$STUB_JEV_LOG" 2>/dev/null)"
reset_jev; PATH="$CODEXBIN:$BASE"

REPO="$T/repo8"; mkrepo "$REPO"; spec "src/calc.py,src/mul.py" "$T/spec-two"
n0=$(git -C "$REPO" worktree list | wc -l)
rid=$(field "$(route off '{"objective":"auth fix","file_count":1,"security_sensitive":true,"verification_available":false}')" id)
out=$("$S/codex-lane.sh" --spec "$T/spec1" --files src/calc.py --repo "$REPO" --route-id "$rid" --require-verify 2>&1); rc=$?
a=$(grep "\"id\":\"$rid\"" "$FABLE_LEDGER" | grep '"event":"attempt"' | tail -n 1)
check "required verification but no --verify: blocked before any worktree, recorded" '[ $rc -eq 5 ] && grep -q "requires an acceptance command" <<<"$out" && [ "$(git -C "$REPO" worktree list | wc -l)" -eq "$n0" ] && [ "$(field "$a" lane_status)|$(field "$a" verify_required)" = "blocked|True" ]' "$out $a"

out=$("$S/codex-lane.sh" --spec "$T/spec1" --files src/calc.py --repo "$REPO" --route-id "$rid" --require-verify --verify "grep -q 'a + b' src/calc.py" 2>/dev/null); rc=$?
wt=$(awk '/worktree:/{print $2; exit}' <<<"$out")
check "a required, passing lane says so; the metadata carries a fingerprint and the route id" '[ $rc -eq 0 ] && grep -q "required: a current pass" <<<"$out" && grep -q "^verified_fp=[0-9]" "$wt.lane" && grep -qx "route_id=$rid" "$wt.lane" && grep -qx "verify_required=1" "$wt.lane"' "$out"
echo "def add(a, b): return 42  # edited after acceptance" > "$wt/src/calc.py"
before=$(cat "$REPO/src/calc.py")
res=$("$S/codex-lane-apply.sh" --worktree "$wt" --repo "$REPO" --remove 2>&1); rc=$?
ap=$(grep '"event":"apply"' "$FABLE_LEDGER" | grep "\"id\":\"$rid\"" | tail -n 1)
check "required lane edited after acceptance: stale, nothing applied, worktree kept, apply row says stale" '[ $rc -eq 6 ] && grep -q "verify is .stale." <<<"$res" && [ "$(cat "$REPO/src/calc.py")" = "$before" ] && [ -d "$wt" ] && [ "$(field "$ap" verify_state)|$(field "$ap" applied)" = "stale|0" ]' "$res $ap"
v=$(printf '{"file_count":1,"mechanical":true}' | FABLE_JEV_MODE=off python3 "$S/fable-route.py" review --id "$rid")
check "the review gate sees the stale apply, not the lane's earlier pass" '[ "$(field "$v" verification_state)|$(field "$v" verification_source)" = "stale|lane" ] && [ "$(field "$v" rule)" != one_file_mechanical_verified ]' "$v"
discard "$out"; rm -f "$wt.lane" "$wt.prompt"

out=$("$S/codex-lane.sh" --spec "$T/spec1" --files src/calc.py --repo "$REPO" --route-id "$rid" --require-verify --verify "grep -q 'a + b' src/calc.py" 2>/dev/null)
wt=$(awk '/worktree:/{print $2; exit}' <<<"$out")
res=$("$S/codex-lane-apply.sh" --worktree "$wt" --repo "$REPO" --remove 2>&1); rc=$?
ap=$(grep '"event":"apply"' "$FABLE_LEDGER" | grep "\"id\":\"$rid\"" | tail -n 1)
check "required lane, unchanged since its pass: lands, verify pass covers what landed" '[ $rc -eq 0 ] && grep -q "a + b" "$REPO/src/calc.py" && grep -q "verify: pass — covers exactly" <<<"$res" && [ "$(field "$ap" verify_state)|$(field "$ap" verify_required)" = "pass|True" ]' "$res $ap"
v=$(printf '{"file_count":1,"mechanical":true}' | FABLE_JEV_MODE=off python3 "$S/fable-route.py" review --id "$rid")
check "...and the review gate reads that pass" '[ "$(field "$v" verification_state)|$(field "$v" review)" = "pass|none" ]' "$v"

REPO="$T/repo9"; mkrepo "$REPO"
out=$("$S/codex-lane.sh" --spec "$T/spec1" --files src/calc.py --repo "$REPO" --verify "grep -q 'a + b' src/calc.py" 2>/dev/null)
wt=$(awk '/worktree:/{print $2; exit}' <<<"$out")
echo "# touched after acceptance" >> "$wt/src/calc.py"
res=$("$S/codex-lane-apply.sh" --worktree "$wt" --repo "$REPO" --remove 2>&1); rc=$?
check "optional verification, edited after the run: still lands, but reported stale (not a pass)" '[ $rc -eq 0 ] && grep -q "touched after acceptance" "$REPO/src/calc.py" && grep -q "verify: stale — NOT a pass" <<<"$res"' "$res"

REPO="$T/repo10"; mkrepo "$REPO"
VNEED='grep -q stray docs/README.md && grep -q "a + b" src/calc.py'
out=$(STUB_CODEX=violation "$S/codex-lane.sh" --spec "$T/spec1" --files src/calc.py --repo "$REPO" --verify "$VNEED" 2>/dev/null); rc=$?
wt=$(awk '/worktree:/{print $2; exit}' <<<"$out")
check "acceptance runs on what can land: an unnamed out-of-scope file is moved aside first, so a pass that needed it fails" '[ $rc -eq 6 ] && grep -q "verify:   FAIL" <<<"$out" && grep -q "excluded: $wt.excluded" <<<"$out" && grep -q stray "$wt.excluded/docs/README.md" && ! grep -q stray "$wt/docs/README.md"' "$out"
res=$("$S/codex-lane-apply.sh" --worktree "$wt" --repo "$REPO" --files src/calc.py,docs/README.md --force --reason test 2>&1)
check "a moved-aside path is reported as such, never landed" 'grep -q "skip (outside scope and unnamed; moved aside" <<<"$res" && ! grep -q stray "$REPO/docs/README.md"' "$res"
discard "$out"; rm -rf "$wt.lane" "$wt.prompt" "$wt.excluded"

REPO="$T/repo11"; mkrepo "$REPO"
out=$("$S/codex-lane.sh" --spec "$T/spec-two" --files src/calc.py,src/mul.py --repo "$REPO" --require-verify --verify true 2>/dev/null)
wt=$(awk '/worktree:/{print $2; exit}' <<<"$out")
echo "# newer main-tree work" >> "$REPO/src/mul.py"
before=$(cat "$REPO/src/calc.py")
res=$("$S/codex-lane-apply.sh" --worktree "$wt" --repo "$REPO" --remove 2>&1); rc=$?
check "required lane with a conflict on one file: nothing applied (no half-verified landing), rc 7" '[ $rc -eq 7 ] && grep -q "CONFLICT.*src/mul.py" <<<"$res" && grep -q "partial" <<<"$res" && [ "$(cat "$REPO/src/calc.py")" = "$before" ] && [ -d "$wt" ]' "$res"
sed -i.bak '$d' "$REPO/src/mul.py"; rm -f "$REPO/src/mul.py.bak"
res=$("$S/codex-lane-apply.sh" --worktree "$wt" --repo "$REPO" --files src/calc.py --remove 2>&1); rc=$?
check "required lane, --files subset of what was verified: refused as partial" '[ $rc -eq 6 ] && grep -q "verify is .partial." <<<"$res" && [ "$(cat "$REPO/src/calc.py")" = "$before" ]' "$res"
res=$("$S/codex-lane-apply.sh" --worktree "$wt" --repo "$REPO" --remove 2>&1); rc=$?
check "...and once the conflict is gone, the whole verified set lands" '[ $rc -eq 0 ] && grep -q "a + b" "$REPO/src/calc.py" && grep -q "a + b" "$REPO/src/mul.py"' "$res"
REPO="$T/repo12"; mkrepo "$REPO"
out=$("$S/codex-lane.sh" --spec "$T/spec-two" --files src/calc.py,src/mul.py --repo "$REPO" --verify true 2>/dev/null)
wt=$(awk '/worktree:/{print $2; exit}' <<<"$out")
res=$("$S/codex-lane-apply.sh" --worktree "$wt" --repo "$REPO" --files src/calc.py --remove 2>&1); rc=$?
check "optional verification, --files subset: lands, reported partial" '[ $rc -eq 0 ] && grep -q "verify: partial — NOT a pass" <<<"$res"' "$res"

REPO="$T/repo13"; mkrepo "$REPO"
rid=$(field "$(route off '{"objective":"x","file_count":1,"verification_available":true}')" id)
out=$("$S/codex-lane.sh" --spec "$T/spec1" --files src/calc.py --repo "$REPO" --route-id "$rid" --verify true 2>/dev/null); discard "$out"
out=$("$S/codex-lane.sh" --spec "$T/spec1" --files src/calc.py --repo "$REPO" --route-id "$rid" 2>/dev/null); discard "$out"
v=$(printf '{}' | FABLE_JEV_MODE=off python3 "$S/fable-route.py" review --id "$rid")
check "an earlier pass never covers a newer run that had no verification" '[ "$(field "$v" verification_state)|$(field "$v" rule)" = "none|verification_not_passed" ]' "$v"
out=$(STUB_CODEX=quota "$S/codex-lane.sh" --spec "$T/spec1" --files src/calc.py --repo "$REPO" --route-id "$rid" --verify true 2>/dev/null)
out=$("$S/codex-lane.sh" --spec "$T/spec1" --files src/calc.py --repo "$REPO" --route-id "$rid" --verify true 2>/dev/null); discard "$out"
"$S/codex-lane.sh" --spec "$T/spec1" --files src/calc.py --repo "$REPO" --route-id "$rid" --effort ultra >/dev/null 2>&1
v=$(printf '{}' | FABLE_JEV_MODE=off python3 "$S/fable-route.py" review --id "$rid")
check "a later run that delivered nothing (blocked, unavailable) does not erase the latest pass" '[ "$(field "$v" verification_state)|$(field "$v" rule)" = "pass|ordinary" ]' "$v"
v=$(printf '{"verification_passed":false}' | FABLE_JEV_MODE=off python3 "$S/fable-route.py" review --id "$rid")
check "a stated fail stands against a lane pass, and the disagreement is logged" '[ "$(field "$v" verification_source)|$(field "$v" verification_conflict)|$(field "$v" rule)" = "caller|True|verification_not_passed" ]' "$v"
v=$(printf '{"verification_passed":true}' | FABLE_JEV_MODE=off python3 "$S/fable-route.py" review --id "$(field "$(route off "$MIDDLE")" id)")
check "with no lane evidence (a Claude-side worker) the caller's result stands" '[ "$(field "$v" verification_source)|$(field "$v" verification_conflict)" = "caller|" ]' "$v"

REPO="$T/repo14"; mkrepo "$REPO"
rid=$(field "$(route off '{"objective":"x","file_count":1,"verification_available":true}')" id)
out=$("$S/codex-lane.sh" --spec "$T/spec1" --files src/calc.py --repo "$REPO" --route-id "$rid" --require-verify --verify "no-such-test-runner --all" 2>/dev/null); rc=$?
wt=$(awk '/worktree:/{print $2; exit}' <<<"$out")
a=$(grep "\"id\":\"$rid\"" "$FABLE_LEDGER" | grep '"event":"attempt"' | tail -n 1)
check "a verification command that cannot run is infra_error, not fail: no escalation exit, not a pass" '[ $rc -eq 0 ] && grep -q "INFRA ERROR" <<<"$out" && [ "$(field "$a" verify)" = infra_error ]' "$out $a"
res=$("$S/codex-lane-apply.sh" --worktree "$wt" --repo "$REPO" --remove 2>&1); rc=$?
check "...and a required lane with infra_error does not land" '[ $rc -eq 6 ] && grep -q "infra_error" <<<"$res" && ! grep -q "a + b" "$REPO/src/calc.py"' "$res"
discard "$out"; rm -f "$wt.lane" "$wt.prompt"
out=$(STUB_CODEX=sleep "$S/codex-lane.sh" --spec "$T/spec1" --files src/calc.py --repo "$REPO" --timeout 1 --require-verify --verify true 2>/dev/null); rc=$?
wt=$(awk '/worktree:/{print $2; exit}' <<<"$out")
check "a timeout keeps lane metadata: baseline for conflict checks, verify not_run" '[ $rc -eq 4 ] && grep -q "^baseline=[0-9a-f]" "$wt.lane" && grep -qx "verify=not_run" "$wt.lane"' "$out"
res=$("$S/codex-lane-apply.sh" --worktree "$wt" --repo "$REPO" --files src/calc.py 2>&1); rc=$?
check "...so a required lane that timed out cannot be landed as if verified" '[ $rc -eq 6 ] && grep -q "not_run" <<<"$res"' "$res"
discard "$out"; rm -f "$wt.lane" "$wt.prompt"

echo "Quality gates: flagged for an independent review, never silently landed"
REPO="$T/repo15"; mkrepo "$REPO"
( cd "$REPO" && mkdir -p tests .github/workflows src/auth && echo "def test_add(): pass" > tests/test_calc.py && echo "def test_mul(): pass" > tests/test_mul.py \
  && echo "on: push" > .github/workflows/ci.yml && echo "x=1" > src/auth/guard.py && printf '# project gates\nsrc/auth/*\n' > .fable-gates && git add -A && git commit -qm gates )
rid=$(field "$(route off '{"objective":"x","file_count":2,"verification_available":true}')" id)
printf 'Objective: x.\nFiles: tests/test_calc.py,tests/test_mul.py\n' > "$T/spec-weak"
out=$(STUB_CODEX=weaken "$S/codex-lane.sh" --spec "$T/spec-weak" --files tests/test_calc.py,tests/test_mul.py --repo "$REPO" --route-id "$rid" 2>/dev/null); rc=$?
a=$(grep "\"id\":\"$rid\"" "$FABLE_LEDGER" | grep '"event":"attempt"' | tail -n 1)
check "an added skip and a deleted test are quality-gate changes, counted on the attempt" '[ $rc -eq 0 ] && grep -A3 "QUALITY GATES" <<<"$out" | grep -q "tests/test_calc.py (skip added)" && grep -A3 "QUALITY GATES" <<<"$out" | grep -q "tests/test_mul.py (test deleted)" && [ "$(field "$a" gate_changes)" = 2 ]' "$out $a"
v=$(printf '{"file_count":2,"verification_passed":true}' | FABLE_JEV_MODE=off python3 "$S/fable-route.py" review --id "$rid")
check "the review gate puts a quality-gate change at opus_review, read from the lane" '[ "$(field "$v" review)|$(field "$v" rule)|$(field "$v" quality_gate_change)" = "opus_review|high_risk:quality_gate_change|True" ]' "$v"
discard "$out"
spec ".github/workflows/ci.yml,src/auth/guard.py,src/calc.py" "$T/spec-ci"
out=$("$S/codex-lane.sh" --spec "$T/spec-ci" --files .github/workflows/ci.yml,src/auth/guard.py,src/calc.py --repo "$REPO" 2>/dev/null)
check "CI config (generic pattern) and a project-declared path (.fable-gates) are flagged; ordinary code is not" 'grep -q ".github/workflows/ci.yml (config)" <<<"$out" && grep -q "src/auth/guard.py (declared)" <<<"$out" && ! grep -q "src/calc.py (" <<<"$out"' "$out"
discard "$out"
rid=$(field "$(route off '{"objective":"x","file_count":1,"verification_available":true,"mechanical":true}')" id)
out=$("$S/codex-lane.sh" --spec "$T/spec1" --files src/calc.py --repo "$REPO" --route-id "$rid" --verify true 2>/dev/null)
v=$(printf '{"file_count":1,"mechanical":true}' | FABLE_JEV_MODE=off python3 "$S/fable-route.py" review --id "$rid")
check "an ordinary verified one-file change gets no gate flag and no extra review" '! grep -q "QUALITY GATES" <<<"$out" && [ "$(field "$v" review)" = none ] && [ -z "$(field "$v" quality_gate_change)" ]' "$out $v"
discard "$out"
check "codex is told not to weaken gates to pass acceptance" 'grep -qi "weaken" "$S/lane-preamble.md"'
o=$(python3 "$S/fable-route.py" outcome --id "$rid" --outcome success --verdict ship --findings 1 --guardrails 1)
check "outcome records GUARDRAIL proposals and the latest verify state" '[ "$(field "$o" guardrails)|$(field "$o" verify_state)" = "1|pass" ]' "$o"
PATH="$CODEXBIN:$BASE"

cat > "$T/harness-ledger.jsonl" <<'EOF'
{"event":"decision","id":"h1","policy_version":"5.12.0","verify_required":true}
{"event":"attempt","id":"h1","lane_status":"ok","verify":"pass","gate_changes":2}
{"event":"attempt","id":"h1","lane_status":"error","verify":"infra_error"}
{"event":"attempt","id":"h1","lane_status":"timeout"}
{"event":"attempt","id":"h1","lane_status":"blocked","verify_required":true}
{"event":"apply","id":"h1","verify_state":"pass","applied":1}
{"event":"apply","id":"h1","verify_state":"stale","applied":0}
{"event":"apply","id":"h1","verify_state":"partial","applied":1,"forced":true}
{"event":"review","id":"h1","verification_conflict":true,"quality_gate_change":true}
{"event":"outcome","id":"h1","guardrails":2}
EOF
rep=$(python3 "$S/routing-report.py" --ledger "$T/harness-ledger.jsonl" --json 2>&1)
check "report summarizes acceptance harness evidence for the policy" 'python3 -c "
import json,sys; d=json.loads(sys.argv[1]); h=d[\"current_policy\"][\"harness\"]
assert h == {\"verify_required_decisions\":1, \"attempt_verify\":{\"pass\":1,\"infra_error\":1,\"none\":1}, \"blocked_for_missing_verify\":1, \"gate_change_attempts\":1, \"applies\":3, \"apply_verify_state\":{\"pass\":1,\"stale\":1,\"partial\":1}, \"apply_refused\":1, \"landed_unverified\":1, \"forced_applies\":1, \"verification_conflicts\":1, \"quality_gate_reviews\":1, \"guardrails_proposed\":2}, h
assert d[\"policy_version_distribution\"][\"apply\"] == {\"5.12.0\":3}
" "$rep"' "$rep"

echo "Acceptance harness 5.10: review follow-ups"
REPO="$T/repo16"; mkrepo "$REPO"
spec docs/other.md "$T/spec-other"
out=$("$S/codex-lane.sh" --spec "$T/spec-other" --files src/calc.py --repo "$REPO" --strict-scope --verify true 2>/dev/null); rc=$?
wt=$(awk '/worktree:/{print $2; exit}' <<<"$out")
check "nothing can land (all out of scope): acceptance is not run against the bare baseline" 'grep -q "verify:   not run (nothing can land)" <<<"$out" && grep -qx "verify=not_run" "$wt.lane"' "$out"
discard "$out"; rm -rf "$wt.lane" "$wt.prompt" "$wt.excluded"

out=$("$S/codex-lane.sh" --spec "$T/spec-two" --files src/calc.py,src/mul.py --repo "$REPO" --verify "echo no; exit 1" 2>/dev/null)
wt=$(awk '/worktree:/{print $2; exit}' <<<"$out")
echo "# newer" >> "$REPO/src/mul.py"
res=$("$S/codex-lane-apply.sh" --worktree "$wt" --repo "$REPO" 2>&1); rc=$?
check "a failed acceptance exits 6 even when a path also conflicts (unchanged exit contract)" '[ $rc -eq 6 ]' "$res"
sed -i.bak '$d' "$REPO/src/mul.py"; rm -f "$REPO/src/mul.py.bak"; discard "$out"; rm -f "$wt.lane" "$wt.prompt"

REPO="$T/repo17"; mkrepo "$REPO"
rid=$(field "$(route off '{"objective":"x","file_count":1,"verification_available":true}')" id)
oa=$("$S/codex-lane.sh" --spec "$T/spec1" --files src/calc.py --repo "$REPO" --verify true 2>/dev/null)
ob=$("$S/codex-lane.sh" --spec "$T/spec-mul" --files src/mul.py --repo "$REPO" --route-id "$rid" --require-verify --verify true 2>/dev/null)
wa=$(awk '/worktree:/{print $2; exit}' <<<"$oa"); wb=$(awk '/worktree:/{print $2; exit}' <<<"$ob")
"$S/codex-lane-apply.sh" --worktree "$wa" --repo "$REPO" --remove >/dev/null
before=$(cat "$REPO/src/mul.py")
res=$("$S/codex-lane-apply.sh" --worktree "$wb" --repo "$REPO" --remove 2>&1); rc=$?
check "parallel lanes: a pass from before another lane landed is stale; a required lane is not landed" '[ $rc -eq 6 ] && grep -q "main tree changed since the lane.s base: src/calc.py" <<<"$res" && grep -q "verify is .stale." <<<"$res" && [ "$(cat "$REPO/src/mul.py")" = "$before" ]' "$res"
v=$(printf '{"verification_passed":true}' | FABLE_JEV_MODE=off python3 "$S/fable-route.py" review --id "$rid")
check "a caller pass against a recorded stale is kept (it may be a re-run) but logged as a conflict" '[ "$(field "$v" verification_source)|$(field "$v" verification_conflict)|$(field "$v" verification_state)" = "caller|True|stale" ]' "$v"
discard "$ob"; rm -f "$wb.lane" "$wb.prompt"

REPO="$T/repo18"; mkrepo "$REPO"
rid=$(field "$(route off '{"objective":"x","file_count":1,"verification_available":true}')" id)
spec .github/workflows/ci.yml "$T/spec-ci1"
out=$(STUB_CODEX=netdown_after_write "$S/codex-lane.sh" --spec "$T/spec-ci1" --files .github/workflows/ci.yml --repo "$REPO" --route-id "$rid" --timeout 2 2>/dev/null); rc=$?
a=$(grep "\"id\":\"$rid\"" "$FABLE_LEDGER" | grep '"event":"attempt"' | tail -n 1)
check "a timed-out lane still reports and counts its quality-gate changes" '[ $rc -eq 4 ] && grep -q "QUALITY GATES" <<<"$out" && [ "$(field "$a" gate_changes)" = 1 ]' "$out $a"
v=$(printf '{"quality_gate_change":false,"verification_passed":true}' | FABLE_JEV_MODE=off python3 "$S/fable-route.py" review --id "$rid")
check "a stated quality_gate_change:false cannot drop the review floor the lane's count sets" '[ "$(field "$v" review)|$(field "$v" gate_conflict)|$(field "$v" verification_conflict)" = "opus_review|True|" ]' "$v"
discard "$out"; rm -f "$(awk '/worktree:/{print $2; exit}' <<<"$out").lane"

REPO="$T/repo19"; mkrepo "$REPO"; ( cd "$REPO" && mkdir -p tests && echo "def test_mul(): pass" > tests/test_mul.py && git add -A && git commit -qm t )
printf 'Objective: x.\nFiles: src/calc.py\n' > "$T/spec-del"
out=$(STUB_CODEX=weaken "$S/codex-lane.sh" --spec "$T/spec-del" --files src/calc.py,tests/test_mul.py --repo "$REPO" 2>/dev/null)
wt=$(awk '/worktree:/{print $2; exit}' <<<"$out")
res=$("$S/codex-lane-apply.sh" --worktree "$wt" --repo "$REPO" --dry-run 2>&1)
check "a deletion is named as one apply will not perform" 'grep -q "the lane deleted it; apply never deletes" <<<"$res" && [ -f "$REPO/tests/test_mul.py" ]' "$res"
discard "$out"; rm -f "$wt.lane" "$wt.prompt"
PATH="$CODEXBIN:$BASE"

echo "Routing 5.5: strict scope, lane args, model roles"
PATH="$BASE"
r=$(route off '{"objective":"Rotate session tokens","file_count":3,"security_sensitive":true,"verification_available":true}')
check "security-sensitive work runs under strict scope, and lane_args carry it" '[ "$(field "$r" strict_scope)|$(field "$r" strict_scope_reason)" = "True|security_sensitive" ] && grep -q -- "--strict-scope" <<<"$(field "$r" lane_args)" && grep -q -- "--route-id $(field "$r" id)" <<<"$(field "$r" lane_args)"' "$r"
r=$(route off "$MIDDLE")
check "ordinary work: expected scope, no strict flag" '[ -z "$(field "$r" strict_scope)" ] && ! grep -q strict <<<"$(field "$r" lane_args)" && [ "$(field "$r" role)" = default_worker ]' "$r"
r=$(route off '{"file_count":2,"verification_available":true,"strict_scope":true}')
check "strict_scope can be requested explicitly, without changing the route" '[ "$(field "$r" strict_scope_reason)|$(field "$r" actual_route)" = "requested|terra_low" ]' "$r"
PATH="$JEVBIN:$BASE"; reset_jev; export STUB_CHOICE=terra_low STUB_CONF=0.9
route active '{"file_count":4,"verification_available":true,"strict_scope":true}' >/dev/null
check "strict_scope is never sent to Jev" '! grep -q strict_scope "$STUB_JEV_LOG"' "$(cat "$STUB_JEV_LOG")"
reset_jev; PATH="$BASE"
r=$(FABLE_SENIOR_MODEL=sonnet route off '{"file_count":3,"prior_failures":3}')
check "the senior worker's model is configuration, not code" '[ "$(field "$r" model)|$(field "$r" role)" = "sonnet|senior_worker" ]' "$r"
PLUG="$T/plugin"; mkdir -p "$PLUG"; cp -R "$ROOT/scripts" "$ROOT/agents" "$PLUG/"
sed -i.bak 's/^effort: high$/effort: medium/' "$PLUG/agents/implementer.md" "$PLUG/agents/opus-reviewer.md"
r=$(printf '%s' '{"file_count":3,"prior_failures":3}' | FABLE_JEV_MODE=off python3 "$PLUG/scripts/fable-route.py" route)
v=$(printf '%s' '{"file_count":3,"irreversible":true,"verification_passed":true}' | FABLE_JEV_MODE=off python3 "$PLUG/scripts/fable-route.py" review)
check "Opus effort is read from the agent pin: medium there is medium in the ledger" '[ "$(field "$r" effort)|$(field "$v" reviewer_effort)" = "medium|medium" ]' "$r $v"
check "the shipped pins are high (5.4-comparable default)" '[ "$(field "$(route off '"'"'{"file_count":3,"prior_failures":3}'"'"')" effort)" = high ]'
PATH="$CODEXBIN:$BASE"

echo "Prompt surfaces"
pb=$(python3 "$S/prompt-budget.py" --json); rc=$?
check "prompt-budget runs; the normal codex path stays under 4k Claude-side tokens" '[ $rc -eq 0 ] && python3 -c "
import json,sys; n=json.loads(sys.argv[1])[\"now\"]
assert n[\"normal_task_claude_tokens\"] < 4000, n[\"normal_task_claude_tokens\"]
assert n[\"paths\"][\"implement_codex\"][\"codex\"] > 0   # the lane preamble is measured, not hidden
" "$pb"' "$pb"
check "prompt-budget compares against a git revision" 'python3 "$S/prompt-budget.py" --ref HEAD >/dev/null'
check "no model versions in prompts: a model update is a config change" '! grep -nE "GPT-6|gpt-6|Opus 5|Fable 5|Luna|Sol\b" "$ROOT/skills/orchestration/SKILL.md" "$ROOT"/agents/*.md' "$(grep -nE "GPT-6|gpt-6|Opus 5|Fable 5|Luna|Sol\b" "$ROOT/skills/orchestration/SKILL.md" "$ROOT"/agents/*.md)"

echo "Concurrent lanes"
REPO="$T/repo3"; mkrepo "$REPO"; spec src/mul.py "$T/spec2"
STUB_DELAY=1 "$S/codex-lane.sh" --spec "$T/spec1" --files src/calc.py --repo "$REPO" >"$T/laneA" 2>/dev/null &
pa=$!
STUB_DELAY=1 "$S/codex-lane.sh" --spec "$T/spec2" --files src/mul.py --repo "$REPO" >"$T/laneB" 2>/dev/null &
pb=$!
wait $pa; ra=$?; wait $pb; rb=$?
wa=$(awk '/worktree:/{print $2; exit}' "$T/laneA"); wb=$(awk '/worktree:/{print $2; exit}' "$T/laneB")
check "two lanes run concurrently in separate worktrees" '[ $ra -eq 0 ] && [ $rb -eq 0 ] && [ -n "$wa" ] && [ "$wa" != "$wb" ]'
check "neither lane saw the other's edit" '! git -C "$wa" diff --name-only HEAD | grep -q mul.py && ! git -C "$wb" diff --name-only HEAD | grep -q calc.py'
out=$("$S/codex-lane.sh" --spec "$T/spec2" --files src/mul.py --repo "$REPO" 2>/dev/null)
check "a third lane run leaves lane A's uncommitted output intact" 'git -C "$wa" diff --name-only HEAD | grep -qx src/calc.py'
discard "$out"
"$S/codex-lane-apply.sh" --worktree "$wa" --repo "$REPO" --files src/calc.py --remove >/dev/null
"$S/codex-lane-apply.sh" --worktree "$wb" --repo "$REPO" --files src/mul.py --remove >/dev/null
check "both lanes applied; co-resident work survived" 'grep -q "a + b" "$REPO/src/calc.py" && grep -q "a + b" "$REPO/src/mul.py" && grep -q "OTHER LANE UNCOMMITTED WORK" "$REPO/docs/README.md"'

echo
echo "passed $pass, failed $fail"
[ "$fail" -eq 0 ]
