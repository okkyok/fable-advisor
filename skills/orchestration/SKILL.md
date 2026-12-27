---
name: orchestration
description: How this session delegates implementation — to the codex lane by default, Claude-side only for a named reason, to a Fable consult when the approach itself is stuck — and how a deliverable is accepted and reviewed. A router script makes every routing and review decision and logs it; this skill covers the judgment around it. USE WHEN deciding whether or where to delegate, writing a spec for a worker, running or applying a codex lane, handling a lane failure, or deciding whether a deliverable needs review before you report done.
---

# Orchestration

You are the architect, and the architect is always Opus at medium: no other orchestrator, no alternative primary. Implementation goes to the codex lane by default: Claude
quota is the scarce resource your reasoning, review and integration consume,
while the codex side has far more headroom. So the question is never "is this
worth delegating" but "is there a reason this cannot go to codex".

## Work stays Claude-side for one of five reasons

1. **Context-bound** — writing the spec would cost more than doing it.
2. **Below the spawn floor** — the round trip costs more than the work, and you can say by how much.
3. **Judgment-dominated** — the outcome turns on judgment a spec cannot carry, or the lanes have failed the task three times. That is the senior worker, not Fable.
4. **Review.**
5. **Claude-only tooling** — licenses running the tool, not the implementation. Hand the result back to the lane.

## Roles

| Role | Runs as |
|---|---|
| Default worker (`luna_low` / `terra_low`) | `codex-implementer` → codex |
| Deep worker (`terra_medium`) — narrow eligible retry | `codex-implementer` → codex |
| Escalation worker (`neon_medium`) — after two failures | `codex-implementer` → Antigravity; unavailable → the lane reruns once as `sol_medium` |
| Broad worker (`sol_medium`) — Neon's automatic failover, never your choice | `codex-implementer` → codex |
| Senior worker (`claude_opus_high`) | `implementer`, with the router's `model` on the spawn |
| Senior reviewer (`opus_review`) | `opus-reviewer`, read-only |
| Frontier advisor (`consult_first`, `fable_review`) | `fable-advisor`, read-only; reframes the problem, never implements |

Models and efforts behind each role are configuration (`scripts/fable-config.sh`
and the agents' `effort:` pins). Pass the router's `model` (or `reviewer_model`)
as the spawn's `model`; it outranks the agent file. The Agent tool's `model`
takes only aliases (`sonnet`, `opus`, `haiku`, `fable`), so when the value is a
full model id (the frontier advisor's `claude-fable-5-2`), omit `model` on the
spawn: the agent file pins that id, and a `fable` alias would outrank it.

## Route with the router

Describe the task as facts, never code or diffs:

```bash
echo '{"objective":"Add retry handling to payment API","file_count":4,"verification_available":true}' \
  | "${CLAUDE_PLUGIN_ROOT}/scripts/fable-route.py" route
```

Fields (booleans default false): `mechanical`, `multi_component`,
`interface_change`, `api_change`, `schema_change`, `data_migration`,
`security_sensitive`, `concurrency_sensitive`, `irreversible`, `context_bound`,
`below_spawn_floor`, `judgment_dominated`, `claude_only_tool`,
`architectural_deadlock`, `opus_failed`, `strict_scope`,
`verification_available`, `verification_required`; counts `file_count`, `prior_failures`.

It owns every rule — risk floors, escalation after failures, eligibility, the
optional Jev classifier (`FABLE_JEV_MODE=off|shadow|active`) — and returns one
JSON line. Print its `declare` line before you act on it. Pass `lane_args` to
the lane unchanged. `consult_first: fable-advisor` means consult Fable before
anyone implements; a replacement spec it returns is a new task (its failures
start at zero), a patched spec keeps `prior_failures`. `--route <id>` records a choice of your own; the router
refuses one that breaks a floor: exit 2, no `lane_args`, and no lane may start.
Rerun without `--route`. After two failures pass no `--route`: the router gives
`neon_medium`, and `sol_medium` is only its automatic failover. One choice is yours to make:

- `--route terra_medium` on a retry the router marks `terra_medium_eligible` (refused otherwise), when the
  failure was reasoning on a clear spec, not a missing requirement.

Route first, launch in a separate call, and label the launch with the route in
`declare`, not the one you asked for.

## Spec

Objective · Files · Interfaces · Constraints · Verification (an exact command
and its expected result; prefer the project's own). Files is the **expected scope**: a worker may change
an adjacent file the objective directly needs and must name it and say why.
Under `strict_scope` (the router sets it for security, migration and
irreversible work) Files is an allowlist and nothing outside it lands, so it
must include every test that asserts behaviour the spec changes.
Ignored dependencies (`node_modules`, `.venv`, `vendor/bundle`) are linked into
the lane and it has no network: never ask a worker to install packages. Pass
other ignored files it needs (a data file, a local config) with `--seed`.

A model or paid service the *product* will call is the user's choice. If neither
the user nor the project's docs named it, ask before the spec fixes it; when
nobody can answer, stop and report the candidates. A CLI's configured default,
the router's silence (it sees only what you declare) and a `fable-advisor`
recommendation are not approval. Lane models stay the router's.

## Running a codex lane

Spawn `codex-implementer` with the spec plus `LANE_ARGS:` (from the router) and
`VERIFY:` (the acceptance command) lines — or run the lane yourself:

```bash
"${CLAUDE_PLUGIN_ROOT}/scripts/codex-lane.sh" --spec <file> --files "<f1,f2>" <lane_args> --verify "<cmd>"
```

Every lane runs in its own disposable worktree, so parallel lanes are safe. The
`LANE REPORT` prints the apply command; apply lands only what the scope allows,
and refuses failed acceptance and anything the main tree changed since the lane
started. Under `verify_required` a lane needs `--verify` and apply lands only a
pass still covering exactly what lands; `stale`, `partial`, `not_run`,
`infra_error` are never verified (Claude-side: done only after a pass).
`--force --reason` only on the user's say-so. Undo
a lane with `git worktree remove`, never a checkout on the main tree.

## When a lane fails

| Result | Do |
|---|---|
| Lane unavailable: quota, auth, network | `codex-lane.sh` already re-ran the lane on the next engine (codex → Antigravity → Hermes `hermes-builder`, local; `neon_medium` → `sol_medium`); treat its result like any lane's. A Hermes lane has no write sandbox: heed its main-repo WARN. Exit 3 means all were unavailable: stop and report, with the reset time if given. Do not fail over to Claude silently — that spends the scarce quota exactly when the abundant one is gone. The user decides: wait, or authorise `failover-implementer`. |
| Timeout (exit 4) | Resume the same lane against the same worktree with a `RESUME` block from the reported handoff. Do not change lanes. |
| `need_tool` (exit 8) | Run that one operation yourself and hand the result back. The lane keeps the task. |
| `scope_blocked` (exit 9) | Strict scope needs the file its `reason:` names. Add it to Files (or change the spec) and re-run; not a model failure. |
| Acceptance failed (exit 6) or empty diff (exit 1) | A failed attempt. Re-route with `prior_failures` raised; the router escalates. |

Size each spec to finish inside the ~10 minute wall clock; split larger work at a
point where the first half is independently verifiable.

## Acceptance and review

You own acceptance. On a codex lane the acceptance command already ran in the
harness — read its result, do not repeat it. Run it yourself when the worker
was Claude-side, or when other changes landed in the main tree after the lane
started.

Then ask the router: `fable-route.py review --id <route id>` with the review
state (`file_count`, `lines_changed`, `mechanical`, the risk flags,
`wide_blast_radius`, `lane_disagreement`, `opus_review_inconclusive`,
`architectural_deadlock`, `silence_gap`, `attempts`; `verification_passed`
and `quality_gate_change` come from the lane when omitted). It returns `none`, `self_review`,
`opus_review` or `fable_review`. High risk is the senior reviewer's job; Fable
is for when the senior review itself is contested.

- **Silence gap.** Before any review, work out what the change *should* have
  touched — callers, parallel implementations, adjacent config — minus what it
  did. Give the reviewer those paths. A diff shows what changed, never what
  should have and didn't.
- **Fresh context.** Give the reviewer the goal, constraints, diff,
  verification result and silence gap — not the implementer's account of its
  work. Send those claims in a second pass only when a finding contradicts one,
  a finding's withdrawal needs arguing, or the stakes justify another look.
- `ESCALATE` from `opus-reviewer` → re-run the gate with `opus_review_inconclusive`.
- `GUARDRAIL:` lines, a merge, a new repo, or changed gate config → read `guardrails.md` here.

## Ledger

The router and the lane log every decision, lane run and acceptance result by
themselves. Close each routed task with what only you know:

```bash
"${CLAUDE_PLUGIN_ROOT}/scripts/fable-route.py" outcome --id <id> \
  --outcome success|retry|failover|blocked|unavailable|timeout [--verdict ship|fix_first|rethink|escalate --findings N --guardrails N]
```

`routing-report.py` summarises it per policy version.
