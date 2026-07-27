# Linux Orca migration handoff — 2026-07-27

Status: **handoff started / Windows execution frozen**

This document transfers the current Windows Orca orchestrator state to a future
Linux migration session. It does not authorize resuming stopped runs, publishing,
deploying, or overwriting the dirty worktree.

## 1. Freeze point

- Repository: `D:\OneDrive\문서\AX\orcastration`
- Remote: `https://github.com/6Soo/orcastration`
- Branch: `codex/orca-agent-orchestrator`
- HEAD at freeze inspection: `0f9dcde120b5b9ac846836032a341cd67261f4a4`
- Upstream: `origin/codex/orca-agent-orchestrator`
- Branch divergence at inspection: `+0 / -0`
- The worktree already contained uncommitted changes owned by another task.
  Do not discard, reset, auto-format, or silently include them in a migration commit:
  - `skills/orca-agent-orchestrator/SKILL.md`
  - `skills/orca-agent-orchestrator/references/protocol.md`
  - `skills/orca-agent-orchestrator/references/report.schema.json`
  - `skills/orca-agent-orchestrator/scripts/Orchestrator.Core.psm1`
  - `skills/orca-agent-orchestrator/scripts/behaviour-test.ps1`
  - `skills/orca-agent-orchestrator/scripts/coordinator.ps1`
  - `skills/orca-agent-orchestrator/scripts/orchestrate.ps1`
  - `skills/orca-agent-orchestrator/scripts/regression-test.ps1`
  - `skills/orca-agent-orchestrator/scripts/self-test.ps1`
- Untracked repository-local integration:
  - `.mcp.json` exists and currently contains an empty `mcpServers` object.
  - `skills/` is visible as untracked relative to `Master`, but is tracked on the
    current feature branch. Always inspect status from the feature branch before acting.

No migration commit, push, PR, deployment, or Linux host mutation has been performed.

## 2. Run shutdown record

Windows audit root:

`%APPDATA%\Orca\orchestration-runs`

Four non-terminal run records found during the freeze audit were stopped:

| Run | Repository | Previous phase | Frozen state | Frozen at (UTC) |
|---|---|---|---|---|
| `run-20260727-102102-6d1128e8` | `D:\OneDrive\문서\AX\orcastration` | `designing` | `stopped` | `2026-07-27T11:17:36.7275118Z` |
| `run-20260727-082855-203f865b` | `D:\OneDrive\문서\AX\foresttour` | `designing` | `stopped` | `2026-07-27T11:17:37.1526078Z` |
| `run-20260727-052649-5f1f8150` | `D:\OneDrive\문서\AX\cost-desktop-migration` | `queued` | `stopped` | `2026-07-27T11:23:28.9880593Z` |
| `run-20260727-082713-f8ecac34` | `D:\OneDrive\문서\AX\cost-desktop-migration` | `designing` | `stopped` | `2026-07-27T11:23:32.1497066Z` |

All recorded coordinator PIDs (`75592`, `46256`, `26004`) were confirmed
absent afterward. The queued run had no coordinator PID.
No `coordinator.ps1` or `supervisor.ps1` process remained.

The Orca desktop runtime was unavailable while cleanup ran, so terminal/task close
requests were recorded as `runtime_unavailable`. The run states are nevertheless
terminal `stopped`, and the associated Windows audit records must be preserved.
Do not attempt to resume any of these runs on Linux. Treat their task and terminal IDs as
historical audit data only.

## 3. Current policy and routing contract

Source configuration:

`skills/orca-agent-orchestrator/orchestrator.yaml`

Important invariants to preserve:

- simple work: Claude Opus medium, single worker, no adversarial review;
- design: Claude Opus high;
- design validation: Codex `gpt-5.6-sol` high;
- rebuttal: Claude Fable high, fallback to Opus;
- implementation: AGY `gemini-3.6-flash-high` high;
- implementation quota fallback: Codex `gpt-5.6-terra` low;
- last implementation fallback: Codex `gpt-5.6-sol` low;
- independent result review: Opus high plus fresh Sol high;
- liveness supervisor: Sol low;
- final arbiter: Fable high, fallback to fresh Sol high;
- implementation concurrency: 3;
- aggregate design/review concurrency: 4;
- high-risk design passes: 2;
- implementation/review cycles: 3;
- failed, stale, quota, and fallback attempts remain visible in audit and token reports;
- provider usage is never invented; AGY unavailable usage is labelled `미제공`.

Global Codex policy:

- Windows source: `C:\Users\kkokk\.codex\AGENTS.md`
- SHA-256 at freeze:
  `245F80C7F586466FE4404403CC67BA77B909222E29071F44DA9813F732ECE6F9`
- Linux target: `~/.codex/AGENTS.md`

Global skill registration:

- Windows junction:
  `C:\Users\kkokk\.agents\skills\orca-agent-orchestrator`
- Junction target:
  `D:\OneDrive\문서\AX\orcastration\skills\orca-agent-orchestrator`
- Linux replacement:
  `~/.agents/skills/orca-agent-orchestrator` as a symbolic link to the cloned
  repository skill directory.

## 4. Windows dependencies observed

Available on the source host:

| Command | Windows source |
|---|---|
| `orca` | `C:\Users\kkokk\AppData\Local\Programs\orca\resources\bin\orca.exe` |
| `claude` | `C:\Users\kkokk\.local\bin\claude.exe` |
| `agy` | `C:\Users\kkokk\AppData\Local\agy\bin\agy.exe` |
| `codex` | `C:\Users\kkokk\AppData\Local\Programs\OpenAI\Codex\bin\codex.exe` |
| `git` | `C:\Program Files\Git\cmd\git.exe` |
| `powershell.exe` | Windows PowerShell 5.1 |
| `pwsh` | not installed on the Windows source host |

Do not copy Windows executables to Linux. Install supported Linux builds and
authenticate each provider through its documented flow. Do not transfer plaintext
tokens, browser profiles, credential-manager databases, or environment dumps.

## 5. Primary Linux blockers

### Orca runtime availability

The current `orca` CLI delegates terminal and task operations to a running Orca app.
The freeze cleanup returned `runtime_unavailable` when the desktop app was absent.
Before porting scripts, confirm one of the following on Linux:

1. an officially supported Orca desktop/runtime and CLI exist; or
2. a supported headless Orca service exposes the same terminal/task/worker RPC; or
3. the terminal backend will be replaced behind an explicit adapter without changing
   the run/report contract.

This is a P0 migration gate. Do not claim a working Linux migration from dry-run-only
tests while the real terminal/task backend is unavailable.

### Process lifecycle

The present implementation uses:

- `Start-Process`;
- `powershell.exe`;
- `-WindowStyle Hidden`;
- Windows process IDs;
- Windows command-line quoting;
- Windows `Path`/`PATH` collision workarounds;
- `Local\...` named mutexes;
- `cmd.exe` and `C:\Windows\System32\...` test fixtures.

Linux needs explicit equivalents:

- `pwsh` with platform guards, or a cross-platform entrypoint in Node/Python;
- detached coordinator/supervisor process groups (`systemd --user`, `setsid`, or a
  deliberately managed child process);
- PID plus process-start-time validation to prevent PID reuse mistakes;
- graceful `SIGTERM`, bounded wait, then scoped `SIGKILL`;
- child process-group reaping;
- `flock` or another cross-process lock instead of Windows-only mutex names;
- Bash or portable fixture processes instead of `cmd.exe`;
- POSIX argument arrays without Windows command-line quoting rules.

### State locations

Current Windows state:

`%APPDATA%\Orca\orchestration-runs\<runId>`

Recommended Linux layout:

- configuration: `${XDG_CONFIG_HOME:-~/.config}/orca/orchestrator`
- state/audit: `${XDG_STATE_HOME:-~/.local/state}/orca/orchestration-runs`
- cache only: `${XDG_CACHE_HOME:-~/.cache}/orca`

Keep configuration, durable audit state, and disposable cache separate. Add a
platform-neutral state-root resolver and an explicit override for tests.

## 6. Audit migration rules

1. Copy the Windows run directory as an immutable archive before transforming paths.
2. Generate and retain a SHA-256 inventory for every copied file.
3. Keep original JSON/JSONL/report content unchanged; Windows absolute paths are
   historical evidence, not paths to rewrite in place.
4. If Linux needs indexed metadata, generate a separate derived index that maps old
   Windows paths to the Linux archive location.
5. Never mark old `running` records resumable. The four non-terminal records listed
   above are explicitly `stopped`.
6. Preserve failed, stale, fallback, quota-exhausted, and missing-usage attempts.
7. Do not call partial usage “total tokens”; retain `총 확인 가능 토큰`.

Suggested archive target:

`${XDG_STATE_HOME:-~/.local/state}/orca/windows-import/2026-07-27/`

## 7. Proposed migration sequence

### Phase A — preserve and reproduce

1. Clone `6Soo/orcastration` on a case-sensitive Linux filesystem.
2. Fetch `codex/orca-agent-orchestrator`.
3. Reconcile the dirty Windows worktree with its owner before creating any migration
   branch. Prefer a reviewed patch or checkpoint commit; never infer ownership.
4. Copy the global `AGENTS.md`, recreate the skill symlink, and add the Linux project
   path to Codex trusted projects.
5. Install Linux `git`, provider CLIs, and either PowerShell 7 or the chosen
   cross-platform runtime.
6. Verify provider authentication without logging credentials.
7. Confirm the real Orca terminal/task backend on Linux.

### Phase B — portability layer

1. Introduce platform-neutral path, process, locking, and command-execution helpers.
2. Keep the existing report schema, run lifecycle, requirements revisions, and role
   routing unchanged.
3. Split Windows-specific tests from cross-platform contract tests.
4. Add Linux tests for process groups, signals, file locking, atomic writes,
   case-sensitive paths, spaces, Unicode, and symlinks.
5. Preserve Windows support unless a separate, explicit deprecation decision is made.

### Phase C — live acceptance

1. Run unit and regression suites on Linux.
2. Run both simple and high-risk `dry-run` DAG assertions.
3. Start a disposable real run in a temporary Git repository.
4. Confirm immediate `runId` return and responsive front conversation.
5. Confirm worker acceptance, heartbeat, progress, report, and `worker_done`.
6. Exercise steering and verify stale reports cannot approve the run.
7. Exercise provider fallback and missing usage reporting.
8. Stop a live disposable run and prove coordinator, supervisor, worker terminal,
   task, and child process group are all gone.
9. Verify summary model/role/result/fallback/token accounting.
10. Only then enable the global Linux policy for substantive work.

## 8. Acceptance criteria

The Linux migration is complete only when all are true:

- no hard dependency on `powershell.exe`, `cmd.exe`, drive letters, `%APPDATA%`,
  `-WindowStyle Hidden`, or `Local\` mutex naming remains in the Linux path;
- the Orca backend is live, not mocked, for at least one end-to-end run;
- start, status, steering, notification, stop, rollback, and reporting work;
- stop is process-tree complete and idempotent;
- simple/full/high-risk routing matches `orchestrator.yaml`;
- actual downstream models and fallbacks are reported;
- missing provider usage stays `미제공`;
- imported Windows audit data is hash-inventoried and immutable;
- global Codex policy and skill discovery work after a fresh Linux session;
- the source Windows worktree changes remain preserved and attributable.

## 9. First command checklist on Linux

Use these as a checklist, not as blindly executable commands:

```text
git clone https://github.com/6Soo/orcastration
git fetch --all --prune
git switch codex/orca-agent-orchestrator
git status --porcelain=v2 --branch
command -v orca claude agy codex git pwsh
sha256sum ~/.codex/AGENTS.md
readlink -f ~/.agents/skills/orca-agent-orchestrator
```

Expected global policy hash:

`245F80C7F586466FE4404403CC67BA77B909222E29071F44DA9813F732ECE6F9`

Stop if the repository is unexpectedly dirty, the policy hash differs without an
intentional revision, the skill symlink resolves outside the clone, or the Orca
runtime cannot service a real terminal/task request.
