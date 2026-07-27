---
name: orca-agent-orchestrator
description: Run software work asynchronously through Orca with Claude, AGY, and Codex role routing, mid-run steering, adversarial design/review, fallbacks, token accounting, and an auditable completion report. Use when the user asks to delegate, parallelize, orchestrate, keep the front conversation responsive, or change agent roles/models during a run.
---

# Orca Agent Orchestrator

Keep the current Codex conversation responsive. Start the coordinator as a hidden external PowerShell process, use Orca terminals only for workers, return the run ID immediately, and never wait for the whole run in the user-facing turn. Keeping the coordinator outside Orca-managed terminals prevents Windows `Path`/`PATH` collisions during nested CLI calls.

## Activation notice

Whenever this skill is applied, the first user-facing commentary message must begin with:

> 이 작업은 Agent Orchestration으로 진행합니다.

Send this notice before reading run state, starting a coordinator, steering a run, or invoking any other tool for the skill. Add one short sentence describing what will be orchestrated when useful. Emit the notice once per user turn; do not repeat it for later steering or status updates in the same turn.

## Start work

1. Send the activation notice above.
2. Read `references/protocol.md`.
3. Classify the prompt's risk as `normal` or `high`.
4. Run:

```powershell
& "<skill-dir>\scripts\orchestrate.ps1" start -Prompt "<prompt>" -Repository "<absolute-repository>" -Risk <normal|high>
```

5. Ensure this Codex task has one active heartbeat automation named `Orca 실행 감시`. A Codex task supports only one heartbeat, so update the existing automation instead of creating another and append the new run ID to its explicit monitored-run list. Once per minute it must call `notify-pending -RunId <id>` for every listed run, remain silent while none are pending, and report a pending terminal result (`completed`, `needs-user`, `failed`, or `stopped`) in this task. After each successful report it must call `notify-ack -RunId <id>`. Keep the heartbeat active so later runs in the same task can be appended.
6. Tell the user the returned `runId`, current phase, and how to steer it.
7. Continue accepting messages while the coordinator works.

Do not claim completion from task creation or dispatch. Completion requires worker reports, required verification, and a terminal run state.

Before coordinator launch, `start` checks the Orca runtime. If the app is unreachable, it invokes `orca open --json` and waits up to 60 seconds for `ready`. If recovery fails, the run must transition to `failed` with the exact error. A user stop must remain `stopped`; never overwrite it as `failed`.

The supervisor is the deterministic liveness authority; the single task heartbeat is only the user-facing delivery path. Never claim that the supervisor itself can post into a Codex task.

## Route a later prompt

Classify a later prompt as:

- **Steering** when it changes requirements, priorities, implementation details, models, or acceptance criteria for an active run.
- **Independent** when it requests a separate deliverable that can progress without the active run.

For steering:

```powershell
& "<skill-dir>\scripts\orchestrate.ps1" steer -RunId <id> -Prompt "<prompt>"
```

For independent work, call `start` and create another run. Never silently merge unrelated work.

## Inspect and control

```powershell
& "<skill-dir>\scripts\orchestrate.ps1" status -RunId <id>
& "<skill-dir>\scripts\orchestrate.ps1" notify-pending -RunId <id>
& "<skill-dir>\scripts\orchestrate.ps1" notify-ack -RunId <id>
& "<skill-dir>\scripts\orchestrate.ps1" stop -RunId <id>
& "<skill-dir>\scripts\orchestrate.ps1" config-show
```

Translate natural-language model changes into `config-set`. Changes affect the next stage and do not interrupt an active worker:

```powershell
& "<skill-dir>\scripts\orchestrate.ps1" config-set -Role implementation.primary -Model gemini-3.6-flash-high -Effort high
& "<skill-dir>\scripts\orchestrate.ps1" config-rollback
```

## Report results

Use the run's `summary.md`. Briefly list each actual model, its assigned work, outcome, fallback history, and token use. Label incomplete totals `총 확인 가능 토큰`; show `미제공` where a provider does not expose reliable usage. Include failed, stale, and fallback attempts rather than hiding their consumption.

Expose structured public rationales only. Never claim to expose hidden chain-of-thought or private reasoning.
