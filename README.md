# fable-advisor

A small control plane for delegation in Claude Code.

Implementation goes to the Codex lane by default, because the two subscriptions
are not interchangeable: Claude quota is the scarce resource that your reasoning,
review and integration consume, while the ChatGPT side runs Terra at low by
default, Luna at low for mechanical edits, and Sol or Terra at medium after a
failure. Work stays Claude-side only for one of five named reasons;
when it does, it runs on Claude Opus 5.5. Fable is kept for what only it is for:
questioning the approach when everything else has stalled.

Every Codex lane runs in its own disposable git worktree, so a lane cannot reach
the main tree or another lane's tree, a spec's Files are the expected scope
(strict only where it matters), the harness runs the acceptance command itself,
nothing lands over newer main-tree work, and undoing a lane is `git worktree remove` rather than a `git checkout`
that takes a co-resident lane's uncommitted work with it. Reviews are sized to
blast radius rather than applied to everything.

This is a fork of [DannyMac180/fable-advisor](https://github.com/DannyMac180/fable-advisor).

## Adaptive Routing

```bash
# Jev completely disabled — back to deterministic routing
export FABLE_JEV_MODE=off

# Measure Jev without changing behavior (the default)
export FABLE_JEV_MODE=shadow

# Let Jev participate in routing
export FABLE_JEV_MODE=active
```

| Mode | What happens |
|---|---|
| `off` | Legacy deterministic routing only. Jev code is never imported; no Jev binary, key, MCP or network is needed. |
| `shadow` | Log only. Jev classifies the ambiguous cases; its answer goes to the ledger next to the route that actually ran. |
| `active` | Jev + confidence gate + deterministic fallback. Jev's route is used only at confidence ≥ `FABLE_JEV_MIN_CONFIDENCE`, never below the risk floor and only when the route is eligible for the task; any failure falls back and is logged. |

**To stop using Jev: `export FABLE_JEV_MODE=off`.** Nothing else.

```
decision state ──► hard rules ──obvious──────────────────────────┐
                      │   (≥3 failures, deadlock, opus_failed,    │
                      │    schema/API/migration/irreversible      │
                      │    ──► also consult_first: fable-advisor) │
                      └─ambiguous──► Jev (shadow/active only)     │
                                      │ eligible options only     │
                                      │ confidence ≥ 0.80?        │
                                      │ above the risk floor?     │
                                      ├─no / error / timeout ─► deterministic route
                                      └─yes (active) ─────────────┤
                                                                  ▼
             luna_low · terra_low · terra_medium · neon_medium · sol_medium · claude_opus_high · self
                                                                  │
                                              verification ◄──────┘
                                                  │
         review hard rules ──obvious──► none / self_review / opus_review / fable_review
                                                  │
                                      ambiguous ──► Jev (same gate) ──► self_review / opus_review
```

The implementation routes form a ladder. `sol_high` is a legacy alias for `sol_medium`; reports fold both into `sol_medium`.

```
luna_low ──► terra_low ──► 1 failure: terra_low, or terra_medium (narrow, verifiable)
                       ──► 2 failures: neon_medium ──(Antigravity unavailable)──► sol_medium
                       ──► 3 failures: claude_opus_high, after a Fable consult
```

| Route | Runs as | For |
|---|---|---|
| `luna_low` | codex, `gpt-6-luna`, effort `low` | Mechanical, one file, runnable verification, no risk flag. |
| `terra_low` | codex, `gpt-6.1-terra`, effort `low` | Ordinary implementation — the default and first retry. |
| `terra_medium` | codex, `gpt-6.1-terra`, effort `medium` | A narrow retry: failed once, runnable verification, ≤ 3 files, not multi-component, no interface change, no risk flag. Never a first attempt. |
| `neon_medium` | Antigravity `agy`, `gemini-4-neon`, effort `medium` (`FABLE_NEON_MODEL`/`FABLE_NEON_EFFORT`) | Two failed attempts. |
| `sol_medium` | codex, `gpt-6.2-sol`, effort `medium` (`FABLE_CODEX_STRONG_EFFORT`) | `neon_medium`'s failover when Antigravity is unavailable. Refused as a `--route` choice. |
| `claude_opus_high` | `implementer`, `model: opus` (Opus 5.5), effort `high` | Three failed attempts, or judgment a spec cannot carry. Not "hard code". |
| `self` | the orchestrator | Context-bound, or below the spawn floor. |

| Fable | Runs as | For |
|---|---|---|
| `consult_first: fable-advisor` | `fable-advisor` (read-only) | Three failures, an architectural deadlock, an Opus attempt that failed, or a schema/API/migration/irreversible decision. Fable reframes; a Terra/Sol/Opus lane implements the result. |
| `fable_review` | `fable-advisor` (read-only) | Exceptional review: an Opus review could not settle it, a lane/model disagreement, or the framing itself in doubt. |

| Review | Runs as | For |
|---|---|---|
| `none` | — | One file, mechanical, verification passed, no silence gap. Rule only. |
| `self_review` | the orchestrator | Ordinary change. |
| `opus_review` | `opus-reviewer` (Opus 5.5, `high`) | Security, schema, API, migration, concurrency, irreversible, wide blast radius, or resisted two attempts. |
| `fable_review` | `fable-advisor` (Fable 5.2) | Exceptional only (above). Rule only. |

Jev is a cheap control-plane classifier that exists to avoid *unnecessary* Sol,
Max and Opus calls — not a cheap substitute for any of them. It picks one key
from a fixed list and returns a confidence; it never writes code, reviews code,
or sees any: the router sends it a whitelisted decision state (objective ≤ 280
chars, file count, risk flags, prior failures, verification availability) and
drops every other key. Rules still own the obvious cases — Jev is not called for
them — and the high-risk rules (security, data migration, schema, public API,
concurrency, irreversible, two failures) cannot be overridden by any Jev answer.
Jev only ever sees the routes the task is eligible for: a first attempt is
offered `luna_low`/`terra_low` when the floor allows both, or just
`terra_low` when the floor requires it. `terra_medium` is refused on a
first attempt, `neon_medium` before two failures, and `sol_medium` always (it is only
`neon_medium`'s failover), for Jev and caller overrides alike. A refused `--route`
exits 2 without `lane_args`, so no lane starts. After one failure, options are `terra_low`, `claude_opus_high`, and
`terra_medium` when eligible. Fable is never an
option. When only one route remains, Jev and Imajev are skipped and the ledger
records `skip_reason: single_option`. In review
gating Jev can only escalate (`self_review` → `opus_review`); `none` and
`fable_review` are rule outcomes, never Jev answers.

Settings live in one file, [`scripts/fable-config.sh`](scripts/fable-config.sh),
all as environment variables:

| Variable | Default | |
|---|---|---|
| `FABLE_JEV_MODE` | `shadow` | `off` \| `shadow` \| `active`; anything else is treated as `off` |
| `FABLE_JEV_MIN_CONFIDENCE` | `0.80` | below it, active mode uses the deterministic route |
| `FABLE_JEV_TIMEOUT` | `8` | seconds before a Jev call counts as a fallback |
| `FABLE_JEV_BACKEND` | `auto` | `semdecide` \| `jev-cli`; `auto` prefers semdecide |
| `FABLE_CODEX_DEFAULT_MODEL` | `gpt-6.1-terra` | the `terra_low` default; change models here, not in scripts |
| `FABLE_CODEX_DEFAULT_EFFORT` | `low` | the `terra_low` effort |
| `FABLE_CODEX_LIGHT_MODEL` | `gpt-6-luna` | the mechanical `luna_low` model |
| `FABLE_CODEX_STRONG_MODEL` | `gpt-6.2-sol` | the `sol_medium` model |
| `FABLE_CODEX_STRONG_EFFORT` | `medium` | the `sol_medium` effort |
| `FABLE_CODEX_DEEP_MODEL` | `gpt-6.1-terra` | the `terra_medium` model |
| `FABLE_CODEX_DEEP_EFFORT` | `medium` | the `terra_medium` effort |
| `FABLE_AGY_FAILOVER` | `on` | `on` \| `off`: codex unavailable (exit 3 cases) → the same lane runs once on Antigravity `agy` |
| `FABLE_AGY_MODEL` | `gemini-helium` | the Antigravity failover worker; `agy` gets `<model>-<effort>` |
| `FABLE_AGY_EFFORT` | `high` | `low` \| `medium` \| `high` \| `xhigh` |
| `FABLE_HERMES_FAILOVER` | `on` | `on` \| `off`: codex and Antigravity both unavailable → the same lane runs once on the local Hermes profile (no write sandbox) |
| `FABLE_HERMES_PROFILE` | `hermes-builder` | the Hermes profile (`hermes -p`); it owns the model and effort |
| `FABLE_NEON_MODEL` | `gemini-4-neon` | the `neon_medium` model, run on `agy` |
| `FABLE_NEON_EFFORT` | `medium` | the `neon_medium` effort: `low` \| `medium` \| `high` \| `xhigh` |
| `FABLE_SENIOR_MODEL` | `opus` | the senior worker (`claude_opus_high`) and senior reviewer (`opus_review`), passed as the spawn's `model` |
| `FABLE_FRONTIER_MODEL` | `claude-fable-5-2` | the frontier advisor (`consult_first`, `fable_review`) |
| `FABLE_LEDGER` | `~/.claude/fable-advisor/routing.jsonl` | `off` disables the ledger |
| `FABLE_IMAJEV_MODE` | `off` | `off` \| `shadow`; anything else (including `active`) is `off`. See [Imajev-4B shadow comparison](#imajev-4b-shadow-comparison) |
| `FABLE_IMAJEV_URL` | `http://127.0.0.1:8765/v1/systemone` | the Imajev server's System One endpoint |
| `FABLE_IMAJEV_TIMEOUT` | `8` | seconds; same budget as Jev's |
| `FABLE_IMAJEV_MIN_CONFIDENCE` | `0.80` | only decides `imajev_would_accept`; never a route |
| `FABLE_IMAJEV_EXPERIMENT_TAG` | *(empty)* | free text logged on every Imajev row, e.g. `mlx-4b-rot4-cal` |

Claude-side **effort** is not an environment variable: the Agent tool takes no
effort per spawn and Claude Code has no variable for subagent effort, so the only
switch that takes effect is the `effort:` line in `agents/implementer.md`
(senior worker) and `agents/opus-reviewer.md` (senior reviewer). The router reads
those pins into every ledger row, so changing one from `high` to `medium` is
the whole experiment: `routing-report.py` shows `outcomes_by_model_effort`
(e.g. `claude_opus_high opus/medium` beside `opus/high`) and
`review.results_by_reviewer` (verdicts and findings per reviewer model/effort).

**Jev answers (shadow or active)** need one existing OSS CLI and a TypeSafe key —
neither is needed for `off`, and without them shadow logs each ambiguous case as
`jev_status: fallback` and routes exactly as `off` would:
[semdecide](https://github.com/sharziki/semdecide) (preferred: validates responses,
per-attempt timeout) or [jev-cli](https://pypi.org/project/jev-cli/)
(`uv tool install jev-cli`), plus `TYPESAFE_API_KEY`. Check the setup with
`python3 scripts/jev_route.py probe`, then read the results with
`scripts/routing-report.py`.

Measurement data accumulates mostly on its own: routing and review decisions
are logged by the router, and every lane run is logged by `codex-lane.sh
--route-id <id>` (status, duration, model, effort, scope violations) — the
report's `lane_attempts` and `shadow_disagreement_lanes` need nothing else. A lane
run without `--route-id` is still logged, as `unrouted`, and gets a *backfilled*
decision: the lane reads the objective, file count and whether a verification
command is named off the spec, records the model/effort it runs as the actual
route, and logs Jev's answer beside it (always log-only — a running lane's model
and effort never change). The observed route is an exact, unique match against configured route pairs: Luna at
`low` is `luna_low`, Terra at the default effort is `terra_low`, Terra at the deep
effort is `terra_medium`, and Sol at its configured effort is `sol_medium`. Duplicate
configured pairs and anything else (Luna at `max` or `xhigh`, say) is `unmapped` rather than
folded into the nearest route; the real model and effort stay on the row. The
`LANE REPORT` prints that `route id:`. The one manual step is
`fable-route.py outcome --id <id> --outcome success|...`, which records whether
the result was accepted.

**Every new row carries `policy_version`** (`5.10.0`). The report never averages
policies together: `current_policy` is the headline, `by_policy_version` holds
one full section per policy (rows written before 5.4 have no version and form
`pre-5.4`), and `historical_all` is the labelled mix. A row belongs to the policy
of the decision it joins. Each section has `lane_attempts.by_route` (first-try
and eventual success, retry rate, average/p50/p90 lane seconds, timeout rate,
scope violations), `by_model_effort` (the same per attempt, keyed by what
actually ran, e.g. `gpt-6-luna/max`), `harness` (required-verification
decisions, lane and apply verify states, refusals, unverified landings, forced
applies, gate changes, verification conflicts, GUARDRAIL proposals), outcome stats by route (Opus included),
Jev's `jev_recommendation_distribution` and `recommendation_by_input` (the same,
split by `prior_failures`, `file_count`, `multi_component` and
`interface_change` from the decision's `jev_input`), agreement, disagreements, confidence
buckets, and the shadow counterfactuals — `jev=terra_medium ran=terra_low` with how
the route that actually ran did, and how many of those `active` would have
adopted. Nothing in an existing ledger is rewritten.

Each section's `compliance` block says whether the data can be trusted before you
draw conclusions from it: the share of lane runs that carried a route id,
unrouted runs, backfilled decisions, codex decisions with no lane run, outcome rates (codex and
Claude-side routes separately), reviews linked to a decision, and the most
recent decisions still open. If the routed share stays under ~90% or the outcome
rate under ~70%, the next step is a warning hook — not before.

## Imajev-4B shadow comparison

The question this answers: can Jev be replaced by
[Imajev-4B](https://github.com/mohit67890/imajev), an open-weight model that
serves Jev's System One contract locally? Not by switching — by running both in
shadow on the same real tasks for a while, then reading the comparison.

```bash
export FABLE_JEV_MODE=shadow
export FABLE_IMAJEV_MODE=shadow
export FABLE_IMAJEV_URL=http://127.0.0.1:8765/v1/systemone
export FABLE_IMAJEV_EXPERIMENT_TAG=mlx-4b-rot4-cal
```

- **Same decision, by construction.** Imajev is asked at exactly the points
  Jev is (ambiguous `route`, `backfill` and `review` decisions — never an
  obvious one, never a caller override) and is handed the *same* question,
  the *same* state object and the *same* option map: the whitelist, the
  rule-only filter, the 280-character objective and the 2 KB state cap all
  apply before either model sees anything. Imajev's larger limits are not used.
- **Log-only.** There is no `active` mode. Imajev's answer is written as
  `imajev_*` beside `jev_*` on the same row; it never changes a route or a
  review, whatever the Jev mode (`active` Jev behaves exactly as before).
- **Concurrent.** Both calls start before either is awaited, so the added
  latency is the slower of the two, not their sum. Imajev runs on a daemon
  thread with a hard deadline (`FABLE_IMAJEV_TIMEOUT` + 1 s).
- **Failures cost only that answer.** A stopped server, a timeout, an HTTP
  error, malformed JSON, a missing answer or confidence, an off-list choice:
  `imajev_status: fallback` with an `imajev_reason`, Jev and the route
  untouched. Either model can fail without affecting the other.
- **Off by default.** Updating never starts talking to a local server.
  Off never imports `scripts/imajev_route.py` and opens no socket. Standard
  library only (`urllib`); a loopback URL bypasses `HTTP(S)_PROXY`.

Row fields (absent when `FABLE_IMAJEV_MODE=off`; `None` values are not written):

| Field | |
|---|---|
| `imajev_mode`, `imajev_experiment_tag` | `shadow`; the tag when set |
| `imajev_status` | `shadow` (answered) · `fallback` (no usable answer) · `skipped` (obvious case) |
| `imajev_reason` | shadow: `abstained`, `low_confidence`, or absent. fallback: `unavailable`, `timeout`, `http_<status>`, `malformed`, `missing_answer`, `no_confidence`, `unknown_choice`, `invalid_url`, `state_too_large`, `adapter_missing`, `adapter_error` |
| `imajev_route`, `imajev_confidence` | its choice and confidence (an off-list choice is kept on a fallback) |
| `imajev_would_accept` | `true` only if on-list, not abstained and confidence ≥ `FABLE_IMAJEV_MIN_CONFIDENCE` |
| `imajev_probabilities` | one probability per *offered* option, nothing else |
| `imajev_unknown_probability`, `imajev_abstained` | Imajev's trained "can't tell" mass, and whether it was the top outcome. An abstention keeps its top choice in `imajev_route` |
| `imajev_latency_ms`, `imajev_server_ms` | client wall clock (comparable with `jev_latency_ms`); the server's `usage.total_ms` |
| `imajev_model`, `imajev_backend`, `imajev_calibration_version` | e.g. `imajev-4b`, `imajev-local`, the calibration file's version when served with one |
| `imajev_input` | the state Imajev was sent — on `route`/`backfill` rows, equal to `jev_input`; absent when nothing was sent. Review rows log no state for either model |

`outcome` copies them from the decision, and from the review as
`review_imajev_*`. `routing-report.py` adds, per policy version:

- `imajev` — the `jev` block's measurements (consulted, fallback reasons,
  recommendation distribution, agreement with the deterministic route,
  `would_accept_in_active`, latency, `recommendation_by_input`) plus
  `avg_confidence`, `confidence_buckets`, `abstain_rate`,
  `avg_unknown_probability`, `avg_top2_margin`, its own shadow
  counterfactuals and `by_experiment_tag`, so runs at different rotations or
  calibrations are never pooled unseen.
- `decision_model_comparison` — on rows both models answered: agreement rate,
  `route_pairs`, agreement with the deterministic route, paired latency and
  confidence, `would_accept_in_active`, Imajev's abstain rate, rows only one
  model answered, `agreement_by_input`, and `disagreement_evidence` keyed
  `jev=… imajev=… ran=…`. `review.model_comparison` is the same for reviews.

**No accuracy.** In shadow only `actual_route` ran. If Terra at low succeeded
while Jev said `terra_low` and Imajev said `luna_low`, another route might have
succeeded too, so the report never scores either model as right or wrong. It shows
agreement, confidence, latency and abstention, and keeps what the route that
ran did (`ran=`) as evidence, separate from the recommendations.

### Running Imajev-4B on a Mac (Apple silicon, MLX)

From the official README's Quickstart (checked against
[mohit67890/imajev](https://github.com/mohit67890/imajev) at `ccf586d`,
1 Oct 2026 — check it again before you start, the flags move):

```sh
git clone https://github.com/mohit67890/imajev && cd imajev
python3.11 -m venv .venv && source .venv/bin/activate
pip install -e ".[serve,mlx]"
python scripts/download_model.py --model 4b
hf download mohit67890/imajev-4b --local-dir adapters/imajev-4b
PYTHONPATH=src:scripts python scripts/playground/server.py --model-bundle artifacts/model-qwen4b.json \
  --adapter adapters/imajev-4b/mlx --calibration adapters/imajev-4b/calibration.json \
  --model-name imajev-4b --rotations 4 --port 8765
```

For a comparison that resembles the published numbers, serve the **4B** with
its **calibration file** and **state the rotations**: the README's own figures
use `--rotations 4` with `--calibration` (about 3× the latency of one
rotation), the official JevBench setup uses `--rotations 1` with the same
calibration file. Pick one per experiment and say so in the tag
(`mlx-4b-rot4-cal`, `mlx-4b-rot1-cal`); change the tag whenever the server
flags change. Check the server with `python3 scripts/imajev_route.py probe`
(one trivial request to `FABLE_IMAJEV_URL`).

**Ending the experiment.** Keep Jev: `export FABLE_IMAJEV_MODE=off` and delete
`scripts/imajev_route.py`. Move to Imajev: that is a policy change (a new
`POLICY_VERSION`), and the work is to give `consult_jev()` an Imajev backend
(the adapter already returns the same shape as `jev_route.classify()`), then
remove the Imajev shadow pieces — `imajev_start`/`imajev_finish`/`consult` in
`fable-route.py`, the `FABLE_IMAJEV_*` block in `fable-config.sh`, and the
`imajev`/`decision_model_comparison` blocks in `routing-report.py`.

## Install

```
/plugin marketplace add okkyok/fable-advisor
/plugin install fable-advisor@fable-advisor
```

The `codex` lane additionally needs the [OpenAI Codex CLI](https://github.com/openai/codex)
installed and authenticated. When codex is unavailable (missing, auth, quota,
model access, network) and the Antigravity CLI `agy` plus `sandbox-exec` (macOS)
are installed, the same lane runs once on Gemini Helium (see 6.3.0), then on the local Hermes profile (see 6.7.0); otherwise
the lane reports `unavailable` and the caller reroutes. It never substitutes a Claude model.

## What ships

| | |
|---|---|
| `skills/orchestration` | The routing policy. Loads when you are deciding whether and how to delegate. |
| `agents/codex-implementer` | Runs `codex exec` (GPT-6.1 Terra at `low`/`medium`, GPT-6 Luna at `low`, or Sol, as routed). The cross-vendor implementation lane. |
| `agents/implementer` | Claude-side implementation. Depth chosen on the spawn: `model: haiku` / `sonnet` / `opus` (`claude_opus_high`), effort pinned `high`. |
| `agents/failover-implementer` | The same contract as `implementer`, for an authorised codex failover only: `model: sonnet`, effort pinned `medium`. |
| `scripts/fable-route.py` | The routing policy as code (`POLICY_VERSION`): hard rules, risk floor, `terra_medium` eligibility, Fable consult triggers, review gate, ledger. Optional Jev layer behind `FABLE_JEV_MODE`. |
| `scripts/fable-config.sh` | Every setting, as an environment variable with a safe default. |
| `scripts/lane-preamble.md` | What codex reads before every spec: no delegation, the handoff file, NEED_TOOL, acceptance. Sent by `codex-lane.sh`, so no caller pastes it. |
| `scripts/prompt-budget.py` | Estimated tokens per prompt surface and per execution path (normal codex task, senior worker, review, Fable), against any git revision with `--ref`. |
| `scripts/jev_route.py` | The only Jev-specific file: a typed-choice adapter over semdecide / jev-cli. Never imported when Jev is off. |
| `scripts/imajev_route.py` | Imajev shadow adapter: `POST /v1/systemone` over the standard library, the same contract as `jev_route.py` plus probabilities, `unknown_probability` and `abstained`. Never imported when `FABLE_IMAJEV_MODE` is off. |
| `scripts/routing-report.py` | Ledger summary per policy version: route and model/effort success, retries, p50/p90 duration and timeouts; Jev recommendations, agreement, confidence buckets and shadow counterfactuals; Imajev's, and Jev vs Imajev head to head. |
| `scripts/codex-lane.sh` | Runs a Codex lane inside an isolated worktree with `--model`/`--effort` from the caller, runs the acceptance command (`--verify`) on exactly what can land and fingerprints it, flags quality-gate changes, and reports what it touched, inside and outside the expected scope (`--strict-scope` makes Files an allowlist; `--require-verify` blocks a run without `--verify`). With `--route-id` it records every run in the ledger itself. |
| `scripts/codex-lane-apply.sh` | Lands a lane in the main tree: its scope plus any extra path codex named, never a strict-scope violation, never a lane that failed acceptance, never over a file the main tree changed since the lane started; a required-verification lane only on a pass that still covers exactly what lands (`stale`/`partial` otherwise). `--force` needs `--reason`; every apply is a ledger row. Purely additive — never checkout/reset/clean/stash. |
| `scripts/verify-codex-lane.sh` | End-to-end check: runs a real lane against a scratch repo and asserts a co-resident lane's uncommitted work survives. |
| `tests/run.sh` | Offline suite (stub codex and Jev, a loopback Imajev stub server): routing in all three modes, Imajev shadow (same input, every failure, concurrency), every fallback, hard rules, `terra_medium` eligibility, Opus escalation, Fable consult triggers, review gate, ledger, policy-versioned report, backfill, lane model/effort, expected/strict scope, harness acceptance, apply guards, isolation, concurrent lanes, prompt budgets. |
| `agents/opus-reviewer` | `opus_review`: read-only senior reviewer (Opus, effort pinned `high`), fresh-context review with the silence gap; a second pass only when needed. |
| `agents/fable-advisor` | Read-only frontier consult and exceptional reviewer (Fable 5.2): reframes stuck problems, never implements. Holds no write tools, so "advises only" is mechanical rather than aspirational. |

## The routing policy in one paragraph

Implementation goes to codex unless one of five reasons keeps it Claude-side:
context-bound, below the spawn floor, judgment-dominated (Opus 5.5, as are three
lane failures), review, or Claude-only tooling (which licenses the tool
operation, not the implementation). Fable does not implement: when attempts
keep failing or the design is deadlocked it is consulted to reframe the problem,
and a lane implements what comes back. Write a
five-part spec — objective, files, interfaces, constraints, verification — and
run the lane through `codex-lane.sh`; anything you leave out, the lane invents,
and Files is the expected scope — an extra file lands only if the lane names it,
and never under `strict_scope`. Codex *quota*
exhaustion fails over once to Antigravity (Gemini Helium), then to a local Hermes profile, never to Claude,
because failing over to Claude spends the scarce subscription exactly when the
abundant one is unavailable (the `neon_medium` lane fails over the other way, to Sol); if those are unavailable too, the lane stops and reports.
A codex *timeout* does not move lanes — it resumes against the same worktree.
Review in proportion to blast radius — Opus for risk, Fable only when the
review itself is contested — and before reviewing compute the *silence
gap*: what the change should have touched minus what it did, because a diff shows
what changed and never what should have changed and didn't.

## 6.8.1

**The product's models are the user's choice.** An orchestrator had to pick a
"different model" for a verification step, copied the default from the codex
config into the spec, and nobody was asked: the router was told only "second
model", and `fable-advisor` was never consulted. The Spec section of the skill now
says to ask before a spec fixes a model or paid service that neither the user nor
the project's docs named. This is guidance, not a gate; a project that needs
enforcement should check an approved list in code.

## 6.8.0

**Repeated empty diffs raise a warning.** From 2026-12-16 to 12-23, 60 of 389
`terra_low` lanes (excluding `unavailable`) ended as a bare `empty_diff`. The onset
matched the update from codex 0.177.4 to 0.178.0 (1 of 80 lanes before it that day,
7 of 27 after). Whether 0.180.0 fixed it is unproven: a 40-lane comparison
of 0.179.0 and 0.180.0 on a synthetic task produced no empty diff on either.

- On a bare empty diff, the LANE REPORT prints a `WARN:` line with the codex version
  when 3 or more of the last 20 lanes of that model and effort were empty, this one
  included. `unavailable` lanes are not counted.
- It only reads the ledger. The lane is not re-run, and its exit code stays 1.
- Replayed on the ledger, this rule fires on the 14th lane after that update.

## 6.7.0

**A local third candidate: codex → Gemini Helium → Hermes `hermes-builder`.** When
codex and Antigravity are both unavailable, the lane runs once more as
`hermes -p hermes-builder -z <prompt>` in a fresh worktree, with the same scope,
`--verify`, acceptance and apply, under the same route id. Its ledger row carries
the profile name as the model and `default` as the effort.

- `FABLE_AGY_FAILOVER=off`, or no `agy`, skips straight to Hermes.
  `FABLE_HERMES_FAILOVER=off` restores the two-engine chain.
- `neon_medium` still fails over only to Sol.
- *No write sandbox.* `hermes -z` is a client of a shared gateway daemon that does
  the writing, so `sandbox-exec` cannot contain it. The lane omits `--yolo` and
  warns when the main repo changed during the run; it cannot prevent that write.

## 6.6.1

**The codex failover worker is Gemini Helium.** `FABLE_AGY_MODEL` defaults to
`gemini-helium` (was `gemini-4-hydrogen`); the effort stays `high`.

## 6.6.0

**A refused `--route` stops, and Sol is no longer a choice.** Policy 5.12.0. On
2026-12-17 a session asked for `terra_medium`, was refused, and ran `terra_low`
under the "terra_medium" label; after the second failure it chose `sol_medium`,
so `neon_medium` never ran.

- A refused `--route` exits 2 with `event: refused`, the reason and the route the
  rules give, but no `lane_args` and no ledger line. It used to fall back to that route.
- `--route sol_medium` (and `sol_high`) is always refused
  (`sol_medium_failover_only`). `codex-lane.sh` still fails `neon_medium` over to Sol.

## 6.5.0

**Sol waits for a second failure, and Gemini 4 Neon goes first.** Policy 5.11.0.

- One failure: `terra_low` again, or `terra_medium` when eligible. `sol_medium`
  is refused (`sol_medium_needs_two_failures`) and Jev is no longer offered it.
- Two failures: the new route `neon_medium` (`gemini-4-neon` at `medium`, on
  Antigravity), by rule; it spends no codex quota. When `agy` is unavailable
  (missing, auth, quota) the same lane reruns once on codex as Sol at `medium`,
  under the same route id. If codex is unavailable as well, exit 3.
- Three failures (previously two): `claude_opus_high`, with the Fable consult
  that three failures already triggered.
- A lane fails over at most once. `FABLE_AGY_FAILOVER` still governs only
  codex → Gemini 4 Hydrogen.

## 6.4.0

**Lanes get their ignored dependencies, and an empty diff says why.** An audit
of the ledger (2026-12-10) found 7 of 111 Terra/low lanes since 11-24 ending as
a bare `empty_diff`; in 6 the worker stopped on `NEED_TOOL` because
`node_modules/.bin/tsc`, `tsx` or a gitignored CSV was missing from the lane
worktree, and the sandbox has no network to install them. A worktree only ever
held tracked and untracked-but-not-ignored files.

- `codex-lane.sh` symlinks every ignored `node_modules` (any depth), `.venv`
  and `vendor/bundle` of the main repo into the worktree. The links are
  excluded from the diff, scope, quality gates and apply, and removing the
  worktree unlinks them without touching the targets. codex's and agy's
  sandboxes deny writes to the repo, so neither can write through them; an
  acceptance command that installs packages could. A workspace package or an
  editable install resolved through a link reads the main tree's source, not
  the lane's.
- `--seed <p1,p2>` copies other ignored files or directories the task needs.
- An empty diff whose final message has a `NEED_TOOL:` line is `need_tool`
  (exit 8); one with `SCOPE_NEED:` is `scope_blocked` (exit 9). The line is the
  ledger `reason`. A bare empty diff stays `empty_diff` (exit 1) with the final
  message's last line as the reason. Every empty diff now keeps its log and
  `<worktree>.final-message` (reaped after 24h) instead of deleting them.
- The preamble asks a strict-scope worker for one `SCOPE_NEED: <file> — <why>`
  line per missing file (2 of 10 Antigravity failovers on 12-09 stopped because a
  test asserting the old behaviour was not in Files), and says dependencies are
  pre-linked. The orchestration skill tells spec writers to list those tests
  under strict scope and never to ask a worker to install packages.

Routing policy, model/effort defaults, review rules and the Antigravity failover
are unchanged.

## 6.3.0

**Antigravity failover for an unavailable codex.** When `codex-lane.sh` meets a
codex that cannot run (missing, auth, quota, model access, no network — the exit-3
cases), it records that attempt and runs the same lane once more with
`--engine agy`: the unmodified Antigravity CLI in headless mode (`agy -p`) on
`FABLE_AGY_MODEL`/`FABLE_AGY_EFFORT` (`gemini-4-hydrogen-high`), in a fresh
worktree, with the same spec, scope, `--verify`, acceptance, quality gates and
`codex-lane-apply.sh`. Both attempts land in the ledger under the same route id.
If `agy` is unavailable as well, the lane exits 3 as before; Claude is never the
failover. `FABLE_AGY_FAILOVER=off` restores 6.2.0 behaviour.

*Terms.* 6.0.0 deliberately never started or wrapped an Antigravity agent. The
Antigravity Additional Terms §6 (revised 2026-11/12) now permit "running the
unmodified Antigravity harness through its supported interfaces", including
"calling it as a tool or subagent from another harness" and "using the Antigravity
CLI in headless mode". Still prohibited, and not done here: using Antigravity
OAuth tokens or entitlements outside the official runtime, using it as a raw
model proxy, and sharing, pooling or reselling entitlements.

*Containment.* `agy --sandbox` does not keep file writes inside the workspace
(verified: a shell `echo > ../file` succeeded), and headless mode cannot answer
permission prompts. So `agy` runs with `--dangerously-skip-permissions` inside
`sandbox-exec`, whose profile denies writes to `$HOME` and the repo and re-allows
the worktree, its git admin dir and agy's own state (`~/.gemini`, `~/Library`,
`~/.cache`, `~/.config`). Verified with real `agy`: writes to the repo and `$HOME`
fail with `operation not permitted`, writes in the worktree succeed. Without
`sandbox-exec` (non-macOS) the failover does not run.

## 6.2.0

**An acceptance result now has to cover what lands (policy 5.10.0).** Before, a
lane's `verify=pass` was trusted at apply time even when the worktree had been
edited since, when only some of its files landed, or when it passed because of
an out-of-scope file that was never applied; a high-risk lane could run with no
verification at all; a later unverified run inherited an earlier pass in the
review gate; and a caller's `verification_passed: true` silently beat a recorded
fail. Each of these was reproduced with the stub harness before the fix.

- **States.** The lane records `pass`, `fail`, `not_run` (no wall clock left, or
  killed by it) and `infra_error` (exit 126/127: the command could not run —
  exit 0, not an escalating exit 6). Apply adds `stale` (a verified file
  changed after the run; content fingerprint) and `partial` (what would land is
  not the verified set). Only `pass` is a pass; `none` is no evidence.
- **What is verified is what lands.** Before acceptance the lane moves unapplied
  out-of-scope paths aside to `<worktree>.excluded/`, restoring their baseline.
  Apply checks every path before copying any.
- **`verify_required`.** The router sets it for high-risk and strict-scope work
  and for `verification_required: true` (the project demands it; rule-only,
  never sent to Jev), and adds `--require-verify` to `lane_args`. Such a lane is
  blocked without `--verify`, and apply lands it only on `pass` — otherwise
  nothing. Low-risk work keeps verification optional: a typo fix is not blocked.
- **`--force` needs `--reason`**, and every non-dry apply writes an `apply` row
  (`verify_state`, applied/refused, `forced`, `reason`) under the lane's route id.
- **Latest evidence wins.** The review gate reads the latest delivering attempt
  or apply for the id. A stated pass against a recorded `fail` is overruled and
  logged as `verification_conflict`; a stated `quality_gate_change: false`
  against the lane's count is overruled as `gate_conflict`.
- **Quality gates.** A landing path that is CI, test/lint/type/coverage
  config (`FABLE_GATE_PATHS`), a deleted test or an added skip
  (`FABLE_TEST_PATHS`, `FABLE_SKIP_MARKERS`), or a glob in the repo's own
  `.fable-gates` is listed under `QUALITY GATES`, counted as `gate_changes`, and
  puts the review at `opus_review` (`high_risk:quality_gate_change`). The
  reviewer judges whether the gate got weaker; nothing is forbidden outright.
- **GUARDRAIL proposals.** `opus-reviewer` may add one
  `GUARDRAIL: <failure class> — <mechanism> — <task|project> — <priority>` line
  per recurring, mechanically checkable failure class, and nothing otherwise;
  `outcome --guardrails N` records the count. What to do with one, project
  guardrail discovery, verification choice and feature maps live in
  `skills/orchestration/guardrails.md`, read on demand only.
- **Verification tiers.** CI minutes are scarce, local runs are free: the
  whole suite runs locally before every merge (one project command; merge only
  on exit 0, result recorded in the PR), CI runs only fast, deterministic checks
  through one light command, and each lane verifies only its task. A project
  declares its tiers in `AGENTS.md` / `CLAUDE.md`; without them nothing changes
  and tiers are proposed, never written unasked. Also in `guardrails.md`.

**Limits.** These checks keep an honest workflow honest; they are not a security
boundary — anyone with a shell can copy files or edit the scripts. Gate
detection is pattern-based and advisory (a weakened gate in an unlisted file is
missed; `package.json`/`pyproject.toml` are not listed by default because most
of their edits are not gates — add them to `.fable-gates` where they are).
Apply never deletes, so a lane that deletes a file lands as `partial` (a
required one only with `--force --reason`); the apply output names the file to
remove by hand. Files a lane writes under gitignored paths are not moved aside
before acceptance. A pass made before another lane landed is `stale` when the
main tree differs from the lane's base outside what lands; a required lane
caught that way is re-run (it reseeds from the current tree).
Mandatory gates belong in the repository's CI and branch protection.

**Prompt cost** (`prompt-budget.py --ref 17dc88a`): normal codex path Claude-side
2555 → 2678 (+4.8%), codex preamble 243 → 260 (both together +5.0%);
`review_opus` 346 → 460 (only on high-risk reviews); `always_on` unchanged.

**Revert:** check out `scripts/`, `agents/`, `skills/` and `tests/` from 6.1.0.
Ledger rows stay readable either way (only fields and an `apply` event were added).

## 6.1.0

**One orchestrator.** The orchestrator is Claude Opus 5.5 at `medium`, and nothing else.
The Orca primary-architect mechanism of 6.0.0 (Gemini 4 Neon via Antigravity,
`fable-architect.py`, `docs/ARCHITECT-PRIMARY.md`, the `FABLE_ARCHITECT_*` variables) is
removed, so no Antigravity agent starts, hands work to, or wraps the Codex lane. Routing
policy and ledger are unchanged (`policy_version` stays `5.9.0`).

## 5.9.0

**Default route.** The default route is now `terra_low` (`gpt-6.1-terra` at
`low`, via `FABLE_CODEX_DEFAULT_MODEL` / `FABLE_CODEX_DEFAULT_EFFORT`, which an
unrouted `codex-lane.sh` run also uses). Mechanical one-file work stays on
`luna_low`, now on its own `FABLE_CODEX_LIGHT_MODEL` (`gpt-6-luna`) at `low`.
`luna_high` is retired and not aliased: `--route luna_high` is refused and old
`luna_high` rows stay separate in the report.

**Escalation routes.** The broad route is now `sol_medium`, running
`gpt-6.2-sol` at `medium`. The narrow retry route `luna_max` is replaced by
`terra_medium`, running `gpt-6.1-terra` at `medium` (`FABLE_CODEX_DEEP_MODEL` /
`FABLE_CODEX_DEEP_EFFORT`), with the same eligibility gate. Neither can be a
first attempt, for Jev and caller alike: `sol_medium` is refused with
`sol_medium_first_attempt`, and `terra_medium` still needs exactly one prior
failure. (`claude_opus_high` on a first attempt by caller choice is unchanged.)
`sol_high` remains an accepted `--route` alias and old report rows fold into
`sol_medium`; `luna_max` is not an alias, old rows stay separate, and
`--route luna_max` is refused.

**Backfill.** A lane that skipped the router is mapped by an exact, unique
lookup over the configured (model, effort) pairs; a pair that matches no route,
or more than one, is `unmapped`.

These follow the user's decisions; `luna_max` had run once in the ledger.
Compare `scripts/routing-report.py` `by_policy_version["5.7.0"]` vs
`by_policy_version["5.9.0"]`. To revert the models without changing route ids,
set `FABLE_CODEX_DEFAULT_MODEL=gpt-6-luna FABLE_CODEX_DEFAULT_EFFORT=high`,
`FABLE_CODEX_STRONG_MODEL=gpt-6.1-sol`, and
`FABLE_CODEX_DEEP_MODEL=gpt-6-luna FABLE_CODEX_DEEP_EFFORT=max`.

**Why 5.9.0, not 5.8.0.** The ledger already holds rows stamped `5.8.0` from an unreleased computer-lane experiment (`terra_computer`, 2026-11-05). Skipping the number keeps `by_policy_version` from mixing them with this policy.

## 5.7.1

The frontier advisor (`fable-advisor`: `consult_first`, `fable_review`) now runs
Fable 5.2, pinned as `model: claude-fable-5-2` in `agents/fable-advisor.md`, and
`FABLE_FRONTIER_MODEL` defaults to the same id so the ledger records it. The
`fable` alias still resolves to `claude-fable-5-1` in Claude Code 2.1.319's
catalog, and the Agent tool's per-spawn `model` takes aliases only, so the id
lives in the agent file and the spawn omits `model` for this role (see the
orchestration skill). Overriding `FABLE_FRONTIER_MODEL` changes the ledger
value only; to change the model, edit the agent file.

**Why no policy bump.** No route, rule or review trigger changes; rows already
carry `reviewer_model`, so 5.1 and 5.2 consults split within policy 5.7.0.

## 5.7.0

`sol_high` now runs `gpt-6.1-sol` (latest workhorse) at `medium` instead of
`gpt-6-sol` at `high`. The route id is unchanged, so `by_route` stays
continuous. Since 5.6.0 Sol is only an escalation after a failure (8 of 147
decisions in 5.6.0), and its lane p90 was 591 s against the 570 s wall clock
with 1 timeout in 7 attempts, this tries a newer model at lower effort for
cost and wall-clock. Compare
`scripts/routing-report.py` `by_policy_version["5.6.0"]` vs `by_policy_version["5.7.0"]`:
`lane_attempts.by_route.sol_high` and `by_model_effort` `gpt-6-sol/high` vs
`gpt-6.1-sol/medium`. Revert with `FABLE_CODEX_STRONG_EFFORT=high` (and/or the
model var) without a code change. Backfill of the strong model at the old
`high` effort is now `unmapped`.

**`failover-implementer` is back, at `medium`.** An authorised codex failover
ran `implementer` with `model: sonnet` at its `high` pin. That pin is shared
with `claude_opus_high`, and a subagent's effort can only come from its agent
file, so a cheaper failover needs its own file: `failover-implementer`
(`sonnet`, effort `medium`), with `implementer`'s body unchanged. The senior
worker stays on `implementer` at `high`. Keep the two bodies in step.

## 5.6.0

**Sol is an escalation after a failure.** Jev and Imajev no longer receive
`sol_high` on first attempts; explicit caller `--route sol_high` remains
available. Shadow data (75 Jev classifications, 2026-09-28 through 2026-10-08)
showed Jev recommending `sol_high` on 71% of first attempts, while `luna_high`
succeeded on 38 of the 39 such tasks without a Codex-quota failover. This
included every `multi_component` task and every task touching at least eight
files. First-attempt cases with one eligible route now skip both classifiers
and record `skip_reason: single_option`. `routing-report.py` separates 5.6.0
rows from 5.5.x by policy version so before/after results can be compared.

## 5.5.2

**Imajev-4B shadow comparison (policy stays 5.5.0).** `FABLE_IMAJEV_MODE=shadow`
asks a local [Imajev](https://github.com/mohit67890/imajev) server the same
question, with the same state and options, at the same `route`, `backfill` and
`review` decisions Jev is asked about, concurrently with Jev, and logs the
answer as `imajev_*` beside `jev_*` — see
[Imajev-4B shadow comparison](#imajev-4b-shadow-comparison). New:
`scripts/imajev_route.py`, the `FABLE_IMAJEV_*` settings (`off` by default),
the report's `imajev` and `decision_model_comparison` blocks and review-side
Imajev counts. Unchanged: every `jev_*` field and the `jev` report block, Jev's
`off`/`shadow`/`active` behaviour, routes, rules, floors, eligibility, options,
question and state. With `FABLE_IMAJEV_MODE=off` a row is byte-for-byte the
5.5.1 shape.

**Why no policy bump.** Same reason as 5.5.1: no decision is made differently,
so 5.5.0, 5.5.1 and 5.5.2 rows are one body of evidence. Splitting them would
split the Jev shadow data this comparison is measured against.

## 5.5.1

**The ledger records what Jev was shown (policy stays 5.5.0).** A decision row
now carries `jev_input`: the exact whitelisted state handed to Jev (rule-only
flags removed, objective truncated), on `route` and `backfill` decisions in
`shadow` and `active`. It is absent when Jev is skipped, when the mode is `off`,
and when the state never reached a backend (`adapter_missing`,
`executable_missing`, `invalid_backend`, `state_too_large`, `adapter_error`) —
so no row claims an input Jev did not receive, and an unknown key is never
logged because it is never sent. `outcome` copies it from the decision like every other
decision field. Review rows are unchanged. The report adds
`jev.recommendation_by_input`, e.g. whether a lean to `sol_high` on first
attempts follows `multi_component` and `file_count` or ignores them.

**Why no policy bump.** `POLICY_VERSION` marks a change in how routes are
chosen or run, so outcomes on either side of it are not comparable. Here
routes, rules, floors, Jev's options, question and state are all unchanged —
only the record grew. A 5.5.1 row and a 5.5.0 row are the same evidence, so they
stay in one `current_policy` segment instead of splitting the shadow data this
change exists to analyse. Rows written before 5.5.1 simply have no `jev_input`
and drop out of `recommendation_by_input` alone.

## 5.5.0

**Thin control plane: policy as code, goals as prompts (policy 5.5.0).** The
routes, rules, floors and Jev's options are unchanged. What changed is where
policy lives: rules that a script can guarantee moved out of the prompts, and
the prompts now carry goals, constraints and acceptance criteria rather than a
walk-through of the model's reasoning.

- **Prompts.** The orchestration skill holds roles, the five Claude-side
  reasons, the two routing choices left to judgment (`sol_high`, `luna_max`),
  the failure table and the review principles; every rule the router enforces
  is described only in `fable-route.py`. `codex-implementer` loses its codex
  preflight (the lane detects an unusable codex and exits `3`), the spec
  boilerplate (now `scripts/lane-preamble.md`, sent by the lane) and the flag
  reference. No prompt names a model version; models are configuration.
  Measured with `scripts/prompt-budget.py --ref 50fe90c` (the 5.4.0 commit), a normal codex-routed task
  carries about 71% fewer Claude-side instruction tokens (≈10.2k → ≈2.9k), and
  the descriptions loaded every turn 45% fewer.
- **Scope.** Files is the *expected* scope: codex may change an adjacent file
  the objective needs, and it lands when codex's final message names it (an
  unnamed one is reported and left behind). `strict_scope` — set by the router
  for security-sensitive, data-migration and irreversible work, or requested in
  the state — makes Files an allowlist, enforced by `codex-lane-apply.sh`. The
  attempt row's `scope_violations` still counts paths outside Files in both
  modes, so it stays comparable with 5.4.
- **Acceptance.** `codex-lane.sh --verify <cmd>` runs the acceptance command in
  the worktree after codex exits (exit `6` on failure, worktree kept) and
  records `verify` on the attempt row. The supervisor no longer re-runs it, the
  orchestrator re-runs only when other work landed in the main tree meanwhile or
  the worker was Claude-side, and `fable-route.py review --id` takes
  `verification_passed` from the lane when the state omits it. `lane_status`
  keeps its 5.4 meaning (codex's own result); acceptance is a separate field.
- **Apply guards.** `codex-lane-apply.sh` without `--files` lands what the scope
  allows, refuses a lane whose acceptance failed (unless `--force`), and skips
  any file the main tree changed after the lane started (exit `7`, worktree
  kept) — which is what makes an expected scope safe beside other lanes. The
  lane also diffs against its recorded baseline, so a codex that commits in its
  worktree is no longer read as an empty diff, and prints codex's handoff file
  itself on a timeout.
- **Review.** Fresh context stays: the reviewer gets goal, constraints, diff,
  acceptance result and silence gap. The second pass with the implementer's
  claims is now conditional (a contradicted claim, a disputed withdrawal, or
  stakes that justify it) instead of mandatory.
- **Measurement.** Decision rows carry `role`; codex decisions print
  `lane_args`; attempt rows add `verify`, `verify_s` and `strict_scope`;
  `outcome` takes `--verdict` and `--findings`. The Claude-side effort is read
  from the agent's `effort:` pin, so an Opus `medium` vs `high` comparison is a
  one-line change with honest ledger rows. The report adds
  `verify_first_pass`/`verify_eventually_pass` per route, `verify_pass_rate` per
  model/effort, `outcomes_by_model_effort` and `review.results_by_reviewer`.

**Jev.** Unchanged: `off`/`shadow`/`active`, the same options, question and
decision state (`strict_scope` is rule-only and never sent). Because the lane
prompt, scope and acceptance changed, outcomes are not comparable across the
boundary, so 5.5.0 is its own `policy_version` and the report keeps it apart
from 5.4.0 and `pre-5.4`. Judge `active` on 5.5.0 rows only.

**Compatibility.** Route ids, the router's CLI and output fields, the ledger
format, `FABLE_*` variables and every existing `codex-lane.sh` /
`codex-lane-apply.sh` invocation keep working; the new flags are optional.
Callers of `codex-implementer` that send `MODEL:`/`EFFORT:`/`ROUTE_ID:` lines
still work. Behaviour changes to know about: a lane run with `--files` now
treats them as the expected scope (use `--strict-scope`, or the router's
`lane_args`, for the old allowlist), and its report says `OUTSIDE EXPECTED
SCOPE` where it said `SCOPE VIOLATIONS`.

## 5.4.0

**Routing re-tiered for GPT-6 Luna Max and Claude Opus 5.5 (policy 5.4.0).**
This changes routing semantics, so the ledger now says which policy decided
each row.

- **`luna_max`** (GPT-6 Luna, effort `max`) is new, and it is a *narrow retry*,
  not a harder default: eligible only after exactly one failure, with a runnable
  verification, a known file count ≤ 3, no multi-component or interface change,
  and no risk flag (`luna_max_eligible()`). The deterministic first retry stays
  `luna_high`; `luna_max` is chosen by the caller (`--route luna_max`, refused
  when ineligible) or by Jev in `active`. `luna_high` is still the default and
  `FABLE_CODEX_DEFAULT_EFFORT` is still `high`.
- **`sol_high`** is now described by breadth — several interacting components,
  integration, interface-heavy work — as the peer of `luna_max`, not a rung above it.
- **`claude_opus_high`** (`implementer`, `model: opus`, effort pinned `high`)
  replaces `claude_fable`: two failures and judgment-dominated work go to Opus
  5.5. `opus` is Claude Code's alias for the latest Opus (`claude-opus-5-5` in
  Claude Code 2.1.283's model catalog) and a value the Agent tool's per-spawn
  `model` accepts. `--route claude_fable` is refused with a pointer here.
- **Fable is consult and exceptional review only.** Three failures,
  `architectural_deadlock`, `opus_failed` (new flags), or the existing
  schema/API/migration/irreversible triggers return `consult_first:
  fable-advisor` with a `consult_reason`; Fable reframes and a lane implements.
  Fable is never an implementation route and never a Jev option.
- **Reviews:** `none` · `self_review` · `opus_review` (new `opus-reviewer` agent:
  high risk, wide blast radius, two attempts) · `fable_review` (lane/model
  disagreement, `opus_review_inconclusive`, `architectural_deadlock`). Jev may
  choose only `self_review` or `opus_review`.
- **Jev's options follow eligibility:** first attempts `luna_low`/`luna_high`/
  `sol_high`; one failure adds `luna_max` (if eligible) and `claude_opus_high`;
  two failures are a hard rule and skip Jev. Shadow still never changes a route;
  active still needs confidence, floor and now eligibility. `off` is unchanged.

**Measurement.** Decision, review, attempt and outcome rows carry
`policy_version: "5.4.0"` (`POLICY_VERSION`). `routing-report.py` reports
`current_policy`, `by_policy_version` and a labelled `historical_all`, with
`policy_version_distribution`, so v5.3 and v5.4 numbers are never averaged into
one headline; old rows (no version, `claude_fable`, high-risk `fable_review`)
stay readable as `pre-5.4`. New per-section fields: `p50_lane_s`, `p90_lane_s`,
`timeout_rate` and `retry_rate` per route, `by_model_effort` per attempt (the
real model/effort), duration percentiles in outcome stats,
`jev_recommendation_distribution`, `would_accept_in_active` on shadow
counterfactuals, and review-side Jev recommendations. **Backfill fix:** Luna at
`max` was recorded as `luna_high`; it is now `luna_max`, and a pair no route runs
(Luna `xhigh`, Sol `xhigh`) is `unmapped` instead of being folded into High.
Existing ledgers are read as they are — nothing to migrate.

**Breaking for report consumers:** the report's per-policy numbers moved under
`current_policy` / `by_policy_version`; the old top-level keys (`jev`,
`lane_attempts`, `compliance`, …) are now inside each section.

## 5.3.0

**Unrouted lane runs feed shadow mode.** Jev is only asked inside
`fable-route.py route`, so a `codex-lane.sh` call without `--route-id` left
shadow with nothing to measure — in practice most lane runs. Such a run now
backfills a routing decision (`fable-route.py backfill`) from what the spec
states — objective, file count, whether a verification command is named — with
the lane's model/effort as the actual route and Jev's answer logged beside it.
Jev stays log-only there even in `active`, because the lane has already chosen.
The attempt row keeps `unrouted`, so `compliance.routed_lane_run_rate` still
measures the skipped router (backfills no longer count as routed), and the
report adds `backfilled_decisions` and `jev.consulted_on_backfill`. With
`FABLE_LEDGER=off` nothing is backfilled and Jev is not called.

## 5.2.0

**Shadow is the default.** `FABLE_JEV_MODE` now defaults to `shadow`, so every
install starts collecting the data that decides whether `active` is worth
turning on. Shadow never changes a route or a review: Jev is asked only about
the ambiguous middle and its answer is logged next to the route that ran. With
no Jev backend or `TYPESAFE_API_KEY` each such call is logged as
`jev_status: fallback` at no latency cost. `export FABLE_JEV_MODE=off` restores
the previous behaviour.

## 5.1.1

A codex that cannot reach the API does not exit — it logs "Reconnecting...
waiting for network" until the wall clock kills it, which the lane used to
report as a timeout to resume. Seen with real codex 0.157.1 behind a proxy that
refused the API. A timeout that wrote nothing and ends in that state is now
`unavailable` (exit `3`), naming the network cause and keeping the log; a
timeout after work landed is still a resumable timeout.

## 5.1.0

**Permanent (independent of Jev).** GPT-6 Luna is the default codex model, and
`codex-lane.sh` takes `--model` and `--effort` from the caller (defaults in
`fable-config.sh`), so the next model is a config change. Effort values follow
codex 0.157 (`low|medium|high|xhigh|max`); `ultra` is refused because it means
automatic delegation. The routing policy is now code (`fable-route.py`) with a
risk floor, a `sol_high` route, and a review gate; the ledger is written
automatically and joined into outcome rows that `routing-report.py` summarises.
The lane now exits `3` on missing codex, auth, quota or model access (as the agent
doc always claimed), keeps codex's transcript in a log and replays only its tail,
and passes `--add-dir ~/.codex/sol-advisor` only when that directory exists.
`codex-implementer` no longer refers to the removed `tool-bridge` and
`failover-implementer`.

**Measurement without memory.** Every lane run writes its own `attempt` row
(status, duration, model, effort, scope violations) — with `--route-id` joined to
its routing decision, without one as `unrouted` — and `routing-report.py` adds a
`compliance` block that says whether the data is complete enough to judge from.
The only manual step left is recording whether a result was accepted.

**Optional (Jev).** `FABLE_JEV_MODE=shadow|active` adds Jev as a classifier for
the ambiguous middle of implementation routing and review gating. Off by
default; delete `scripts/jev_route.py` and everything else still works.

## 5.0.0

Rebuilt around 1,065 logged routing decisions. Codex stays the default lane — the
quota asymmetry that makes it the right default is not visible in a success-rate
column — but the two failure modes the log actually shows are now handled by
mechanism rather than by instruction.

**Worktree isolation.** The log's costly failures were not model errors: a lane
edited files its spec never listed, and the cleanup (`git checkout -- <path>` on
the shared tree) destroyed another lane's uncommitted work. Lanes now run in
disposable worktrees, so that chain cannot form. Concurrency, incidentally, was
never the cause — lanes overlapping 3+ deep succeeded at 81.3% against 62.4% for
lanes running alone.

**Quota exhaustion no longer fails over silently.** 23% of codex failures were
ChatGPT quota, and the old rule moved those 47 tasks onto Claude — spending the
scarce subscription precisely when the abundant one was unavailable. The lane now
reports the reset time and lets the user decide.

**Breaking.** `fable-implementer`, `failover-implementer` and `claude-committer`
are merged into `implementer` — they differed only by `model:`, and Claude Code
resolves a per-spawn `model` parameter ahead of agent frontmatter. `tool-bridge`
is removed: over five weeks it was used 4 times against 47 cases of the situation
it existed to prevent, so it was doctrine that did not describe reality.

**Also.** The orchestration skill drops from 39.8 KB to ~9.5 KB — the routing
matrix, the five reasons, the failure table, the spec contract, the silence gap
and the two-pass review survive; the cost-discipline preamble, effort-selection
ceremony, context-inheritance grades, mandatory ledger prose and two
self-referential calibration sections do not. The codex preflight no longer uses
`codex --version`, which hangs on some builds and made a healthy install look
unavailable.

## Future work

Routing (decide from 5.4.0 data, not before):

- Whether `terra_medium` should become the *deterministic* first retry for
  eligible tasks — read `jev=terra_medium ran=terra_low` against `terra_low`
  retries, and `terra_medium`'s `p90_lane_s` / `timeout_rate` against the 570 s
  wall clock.
- Whether Opus earns more of the first-retry share than it gets, from
  `jev=claude_opus_high ran=…` counterfactuals.
- Whether Jev is worth `active`, judged on `current_policy` only.

Context management, kept out of 5.1 on purpose, because a context-management mistake has a larger
blast radius than a routing mistake — a discarded tool result silently lowers
quality instead of failing loudly:

- **Jev-driven context compaction** (e.g. fast-jev-compaction). Not a dependency.
- **Tool-output pruning** (e.g. Winnow) as an optional context-filtering layer,
  evaluated separately with its own ledger before it touches any lane.

## License

MIT. See [LICENSE](LICENSE).
