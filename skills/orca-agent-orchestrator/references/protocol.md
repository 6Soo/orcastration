# Orchestration protocol

## Run lifecycle

`queued -> designing -> design-review -> implementing -> result-review -> arbitration -> publishing -> completed`

Terminal alternatives are `needs-user`, `failed`, and `stopped`. Every state transition is written atomically under `%APPDATA%\Orca\orchestration-runs\<runId>`.

The coordinator runs in an external hidden PowerShell process. Worker agents run in Orca-managed terminals. This separation avoids the Windows `Path`/`PATH` collision caused by starting the Orca CLI recursively inside an Orca terminal.

Before the coordinator starts, the launcher checks `orca status --json`. When the desktop runtime is unreachable it calls `orca open --json`, then polls readiness for at most 60 seconds. The preflight, recovery request, and readiness result are audit events. Failure is bounded and transitions the newly created run to `failed`.

`stopped` is a user-requested terminal state, not a failure. The coordinator must preserve it when interruption raises an exception. Failed and stopped run directories remain as audit evidence until an explicit cleanup policy removes them.

Each worker receives the current `requirementsRevision`. A steering event increments that revision. A report from an older revision remains in the audit log but is marked stale and cannot approve or complete the run.

## User-facing terminal notification

The external supervisor detects coordinator death and writes the terminal state, but it cannot directly post into a Codex task. A Codex task supports only one heartbeat, so each task maintains one active `Orca 실행 감시` heartbeat with an explicit list of the run IDs started from that task. Starting another run updates that heartbeat and appends the ID instead of creating a duplicate. It polls `notify-pending -RunId <id>` once per minute for every listed run.

The heartbeat says nothing while no listed run has a pending terminal result. For `completed`, `needs-user`, `failed`, or `stopped`, it reports the run ID, phase, exact error if present, actual downstream model roles, fallback history, and provider token usage. It then calls `notify-ack -RunId <id>` and remains active for later runs. The acknowledgement is stored in `state.json`, making delivery idempotent even if a heartbeat overlaps.

## Workflow

For every run, Claude Opus High creates the architecture. For high-risk work:

1. a fresh Sol High validates the design;
2. Fable High rebuts and revises it (Opus High substitutes when Fable is unavailable);
3. a fresh Sol High revalidates it;
4. if P0/P1 issues remain, repeat the Fable/Sol exchange once;
5. if P0/P1 issues remain after two passes, set `needs-user`.

Implementation uses AGY Gemini 3.6 Flash High. On AGY quota exhaustion, use Terra Low; if unavailable, use Sol Low. Run at most three implementation workers concurrently.

After implementation, Opus High and a separate fresh Sol High review independently, exchange reports, rebut, and revalidate. Repeat implementation/review at most three times. Run at most four design/review workers in aggregate.

Fable High is the final arbiter. Verify that Claude reports the actual model as Fable. If Fable is unavailable or the actual model is Opus, discard that verdict and use a fresh Sol High. Approved, tested work is handed back to the implementation worker to commit, push, and create a PR.

## Worker contract

Workers must call Orca `worker_done` only after writing their report. Reports use:

```json
{
  "schemaVersion": 1,
  "runId": "run-id",
  "taskId": "orca-task-id",
  "dispatchId": "dispatch-id",
  "requirementsRevision": 1,
  "provider": "claude|codex|agy",
  "requestedModel": "model",
  "actualModel": "model-or-unknown",
  "role": "design.primary",
  "status": "success|failed|quota-exhausted",
  "summary": "brief result",
  "rationale": {
    "conclusion": "public conclusion",
    "evidence": ["observable evidence"],
    "alternatives": [{"option": "alternative", "rejectedBecause": "reason"}],
    "objections": ["strong objection"],
    "responses": ["response to objection"],
    "decision": "why this decision follows",
    "confidence": 0.0
  },
  "issues": [{"severity": "P0|P1|P2|P3", "title": "issue", "resolved": false}],
  "tests": [{"command": "command", "passed": true, "evidence": "output summary"}],
  "workItems": [{"id": "unit-1", "objective": "independent implementation unit", "dependencies": []}],
  "usage": {
    "inputTokens": null,
    "outputTokens": null,
    "cacheReadTokens": null,
    "cacheWriteTokens": null,
    "source": "provider-json|codex-jsonl|unavailable"
  },
  "artifacts": ["absolute path"]
}
```

The rationale is an auditable, user-facing decision record. It is not hidden chain-of-thought.

Use IDs from the nested RPC payloads (`result.task.id` and `result.dispatch.id`). The top-level RPC `id` is a request correlation ID and must never be stored as a task or dispatch ID.

## Usage accounting

- Parse Claude JSON or stream-JSON usage when available.
- Parse Codex JSONL token events when available.
- Current AGY output does not reliably expose token usage; record nulls and display `미제공`.
- Count failed, fallback, and stale attempts separately.
- If any usage is missing, call the aggregate `총 확인 가능 토큰`, never “total tokens”.

## Model changes

Configuration changes are versioned. Snapshot the active configuration at the beginning of each stage. A change made during a stage affects the next stage. Preserve the previous file for rollback and record the config revision in the run audit log.
