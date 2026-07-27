> ## ⚠️ 이 문서는 1차 분석(2026-07-27 12:05)이며 이미 반영 완료됐다
>
> P0-1 · P0-2 · P0-3 · P1-1 · P1-2는 Codex가 적용했고, 이후 2·3차 검증에서 추가 결함
> 15건을 더 고쳐 **live 파일에 직접 적용**했다. 현재 상태는 `scripts\self-test.ps1` 하나로
> 확인할 수 있다(정적 + supervisor + 행위 스위트 전부 실행).
>
> **동봉된 `orca-skill.patch`는 더 이상 적용되지 않는다** — 코드가 그 뒤로 여러 번
> 재작성됐다. 삭제해도 된다. `orca-skill-behaviour-test.ps1`도
> `skills\orca-agent-orchestrator\scripts\behaviour-test.ps1`로 대체됐다.
>
> 아래 본문은 결함별 근거 기록으로만 유효하다.

# orca-agent-orchestrator — 결함 분석 및 검증된 패치

작성 2026-07-27 · 환경 Windows 11 Pro 26200, Windows PowerShell 5.1, ANSI 코드페이지 `ks_c_5601-1987` (cp949)

**읽기 전용 분석이다. 스킬 파일은 수정하지 않았다.** 작업 당시 Codex 세션이 같은 파일을 30~60초마다 재작성 중이어서, 스냅샷을 떠서 분석·패치·검증한 뒤 적용 가능한 diff로 전달한다.

## 동봉 파일

| 파일 | 용도 |
|---|---|
| `orca-skill.patch` | 검증된 통합 diff. 5개 파일 수정. `patch -p1`로 적용 |
| `orca-skill-behaviour-test.ps1` | 행위 기반 테스트. `scripts\behaviour-test.ps1`로 추가 |
| 이 문서 | 결함별 근거와 근본 원인 |

적용:

```bash
cd "D:\OneDrive\문서\AX\orcastration\skills\orca-agent-orchestrator" && patch -p1 --dry-run < ../../orca-skill.patch
```

`--dry-run`이 깨끗하면 `--dry-run`을 빼고 다시 실행하라. 검증 완료 사항:

- diff가 스냅샷에 클린 적용되며 결과 트리가 검증본과 **바이트 동일**
- 적용 후 `self-test.ps1` 통과 (`All orchestrator self-tests passed.`)
- 적용 후 `behaviour-test.ps1` 통과, exit 0
- **미적용 트리에서는 behaviour-test가 실패** → 테스트가 실제로 결함을 잡는다

### 드리프트 경고 — 12:05 기준

문서 작성 중 Codex가 계속 수정해서 `coordinator.ps1` · `Orchestrator.Core.psm1` · `supervisor.ps1` · `regression-test.ps1` · `orchestrator.yaml`이 스냅샷과 달라졌고, `supervisor-regression-test.ps1` · `hung-codex.ps1`이 새로 생겼다.

**중요한 것은, 아래 결함이 Codex의 최신 버전에도 전부 그대로 남아 있다는 점이다.**

| 결함 | 최신 live 파일 위치 | 상태 |
|---|---|---|
| P0-1 `$LASTEXITCODE` 섀도잉 | `coordinator.ps1:91` 대입, `:113` 조회 | **미수정** |
| P0-2 네이티브 `2>&1` | `coordinator.ps1:110` | **미수정** |
| P1-1 프롬프트 길이 캐스팅 | `coordinator.ps1:548` | **미수정** |
| P0-3 무하트비트 상한 분리 | `Orchestrator.Core.psm1` (`noProgress` 없음) | **미수정** |
| P1-2 정책 직접 접근 | `supervisor.ps1:71`, `:127`, `:329` | **미수정** (`verdictTimeoutSeconds`로 같은 패턴 1건 추가됨) |

Codex는 `coordinator.ps1:93`에 "Stop preference before LASTEXITCODE is inspected"라는 주석까지 달았지만 **stderr 쪽만 인지하고 섀도잉은 고치지 못했다.** 즉 이 분석은 유효하다.

현재 live 파일에 대한 `patch -p1 --dry-run` 결과:

```
scripts/Orchestrator.Core.psm1   6개 hunk 전부 성공 (offset 52)
scripts/coordinator.ps1          5개 중 1개 실패  <- Invoke-OrcaJson 본문 (Codex가 재작성)
scripts/regression-test.ps1      성공
scripts/supervisor.ps1           4개 중 3개 실패  <- Codex가 대폭 재작성
orchestrator.yaml                성공
```

**실패한 4개 hunk는 §2 P0-1/P0-2와 §3 P1-3/P1-4의 코드 블록을 보고 손으로 반영하라.** 나머지는 자동 적용된다. 라인 번호가 아니라 **패턴**으로 찾아라 — `$LASTEXITCODE = $null`, `2>&1`, `[string]$State.prompt.Length`, `$config.policy.livenessSupervisor`.

---

## 0. 기준 스냅샷

| 파일 | bytes | SHA256(앞 12) | mtime |
|---|---:|---|---|
| `scripts/coordinator.ps1` | 30673 | `620091954A41` | 11:35:09 |
| `scripts/orchestrate.ps1` | 12430 | `FC14FE48DE6C` | 11:33:35 |
| `scripts/Orchestrator.Core.psm1` | 17622 | `AF1956C035F4` | 11:38:28 |
| `scripts/supervisor.ps1` | 12625 | `547CB13825D5` | 11:33:35 |
| `scripts/regression-test.ps1` | 13415 | `FCAAD9383F9A` | 11:40:39 |
| `scripts/self-test.ps1` | 2357 | `D1D9D99CF3FD` | 11:01:36 |
| `orchestrator.yaml` | 2886 | `9BCDF419AB91` | 11:31:03 |

Codex가 그 뒤 또 수정했다면 `patch --dry-run`이 실패하는 hunk만 손으로 반영하라.

```bash
powershell -NoProfile -Command "Get-ChildItem -Recurse 'D:\OneDrive\문서\AX\orcastration\skills\orca-agent-orchestrator' -File | ForEach-Object { '{0,-24} {1,7} {2}' -f $_.Name, $_.Length, (Get-FileHash $_.FullName -Algorithm SHA256).Hash.Substring(0,12) }"
```

---

## 1. 핵심 — 테스트는 전부 통과하는데 런타임은 못 돈다

스냅샷 기준으로 `self-test.ps1`은 **전부 통과한다.**

```
All orchestrator regression tests passed.
All orchestrator self-tests passed.
```

그런데 실제 런은 전부 죽는다. **테스트가 소스 텍스트 정규식 검사이기 때문이다.** `regression-test.ps1`은 AST로 함수 본문을 꺼내 문자열 존재 여부만 본다.

```powershell
$invokeOrca = Get-FunctionText $coordinatorPath 'Invoke-OrcaJson'
Assert ($invokeOrca -match '\$LASTEXITCODE') 'native Orca exit code is checked explicitly'
```

아래 P0-1은 **바로 이 검사를 통과한다.** `$LASTEXITCODE`라는 문자열이 소스에 있기 때문이다 — 그게 정확히 버그를 만드는 그 줄인데도. 즉 지금 상태는 테스트가 결함을 놓친 게 아니라, **결함을 잡을 수 없는 종류의 테스트만 있는 것**이다. §7에서 행위 기반 테스트로 보강했다.

실제 런 실패 증거 (`%APPDATA%\Orca\orchestration-runs`):

| runId | status | error |
|---|---|---|
| `run-20260727-105545-eba4a3eb` | failed | `Could not determine terminal handle for design.primary.` |
| `run-20260727-112811-6f7d61ba` | failed | `Could not determine terminal handle for design.primary.` |
| `run-20260727-102102-6d1128e8` | running(좌초) | `Unable to start the Orca CLI: 이 작업을 완료하기 위한 페이징 파일이 너무 작습니다` |
| `run-20260727-100607-3f0b1eaa` | failed | `"(parallel\|architecture\|...\|硫??蹂묐젹\|...)" 구문 분석 - 수량자 {x,y} 앞에 아무 것도 없습니다.` |

마지막 항목은 §5 인코딩 결함이 이미 런타임을 죽인 실물 증거다.

---

## 2. P0 — 스킬이 전혀 동작할 수 없는 결함 (패치 포함)

### P0-1. `$LASTEXITCODE` 지역 변수 섀도잉 → 모든 Orca RPC가 항상 실패

`scripts/coordinator.ps1:91`

`$LASTEXITCODE`는 엔진이 **전역 스코프**에 기록하는 자동 변수다. 함수 안에서 `$LASTEXITCODE = $null`로 대입하면 **함수 지역 변수가 새로 생겨 전역을 가린다.** 이후 네이티브 명령을 실행해도 엔진은 전역에 쓰고, 함수는 자기 지역 변수(`$null`)를 읽는다.

실측:

```
function T1 { $LASTEXITCODE = $null; & cmd /c "exit 3" | Out-Null; ... }
inside-after-native: LASTEXITCODE=[]  isNull=True     <-- 지역
global LASTEXITCODE=[3]                                <-- 전역
```

따라서 `coordinator.ps1:96`의 `if ($null -eq $nativeExitCode -or ...)`가 **항상 참**이 되어 성공한 호출까지 전부 throw된다.

`Invoke-OrcaJson`은 `terminal create` / `terminal wait` / `terminal read` / `task-create` / `dispatch` / `task-list` 전부가 경유하는 단일 관문이다. **이 한 줄 때문에 스킬의 모든 Orca 상호작용이 실패한다.**

### P0-2. 네이티브 `2>&1` + `$ErrorActionPreference='Stop'` → stderr 한 줄에 즉사

`scripts/coordinator.ps1:92`

PS 5.1은 네이티브 명령의 stderr를 `2>&1`로 병합하면 각 줄을 `ErrorRecord`로 감싼다. `$ErrorActionPreference='Stop'`(파일 10행)이면 **종료 코드가 0이어도** 종결 예외가 난다.

```
$ErrorActionPreference='Stop'; & cmd /c "echo oops 1>&2 & exit 0" 2>&1
THREW: RemoteException :: oops
```

> **오답 주의 — `2> $file`은 해결되지 않는다.** 실측 확인했다.
> ```
> A) 2> file  under EAP=Stop:  THREW: oops
> ```
> 유일하게 검증된 방법은 네이티브 호출 구간에서만 EAP를 낮추고, 캡처 결과를 **객체 타입으로 분리**하는 것이다.

### P0-1 + P0-2 패치 — 테스트 가능한 프리미티브로 분리

두 결함은 같은 지점에 있으므로 함께 고친다. `Invoke-OrcaJson`은 `& orca`를 직접 호출해 스텁을 끼울 수 없으니, 네이티브 호출 부분을 `Orchestrator.Core.psm1`로 추출해 **단위 테스트 가능하게** 만든다.

`Orchestrator.Core.psm1`에 추가 (`Assert-Command` 다음):

```powershell
function Invoke-NativeCapture([string]$FilePath, [string[]]$Arguments) {
    # Isolated so it can be unit-tested against cmd.exe without an Orca install.
    #
    # $LASTEXITCODE must never be assigned locally: a local assignment shadows the
    # global automatic variable the engine writes, so the exit code would always
    # read back as $null. Native stderr must not reach the pipeline while
    # ErrorActionPreference is 'Stop' either - PowerShell 5 wraps each stderr line
    # in an ErrorRecord and terminates even on exit code 0. Redirecting to a file
    # does not help; only lowering the preference across the call does. stdout and
    # stderr are then separated by object type so JSON payloads stay clean.
    $previousPreference = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $global:LASTEXITCODE = $null
        $captured = @(& $FilePath @Arguments 2>&1)
        $exitCode = $global:LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previousPreference
    }
    [pscustomobject]@{
        exitCode = $exitCode
        stdout = (@($captured |
            Where-Object { $_ -isnot [Management.Automation.ErrorRecord] } |
            ForEach-Object { [string]$_ }) -join "`n")
        stderr = (@($captured |
            Where-Object { $_ -is [Management.Automation.ErrorRecord] } |
            ForEach-Object { [string]$_ }) -join "`n").Trim()
    }
}
```

`coordinator.ps1`의 `Invoke-OrcaJson` 앞부분을 교체:

```powershell
function Invoke-OrcaJson([string]$Operation, [string[]]$Arguments) {
    $capture = Invoke-NativeCapture 'orca' $Arguments
    $nativeExitCode = $capture.exitCode
    $text = $capture.stdout
    $stderrText = $capture.stderr
```

첫 실패 감사 블록에 `stderr = $stderrText`를 추가하고 throw 메시지에 stderr를 포함시킨다. supervisor의 `Invoke-OrcaRead`와 `Invoke-SolVerdict`도 같은 프리미티브를 쓰게 바꾼다(P1-3, P1-4). 전부 `orca-skill.patch`에 포함되어 있다.

**검증 실측:**

```
성공 + stderr 노이즈:  exit=0  stderr=[warn]  parsed.ok=True  handle=term_abc
실제 실패:            exit=9  stdout=[]      stderr=[boom]
호출 후 EAP 복원:      Stop
```

stderr가 섞여도 JSON이 정상 파싱되고, 실제 실패는 검출되며, EAP가 복원된다.

> **함께 반드시 고쳐야 하는 것:** `regression-test.ps1:43`의 `Assert ($invokeOrca -match '\$LASTEXITCODE')`는 `$LASTEXITCODE`가 모듈로 이동했으므로 **실패한다.** 새 위치를 겨냥하도록 재작성해야 한다(§7-0). 패치에 포함되어 있다.

### P0-3. 하트비트 미지원 시 정상 워커가 180초에 강제 종료

`scripts/Orchestrator.Core.psm1:225` (`Get-WorkerWatchdogDecision`)

```powershell
} elseif ($accepted -and (($nowUtc - $started).TotalSeconds -ge $HeartbeatTimeoutSeconds)) {
    return ... reason = 'worker-heartbeat-timeout' ...
}
```

`$accepted`는 태스크 상태가 `''|ready|queued|dispatched`를 벗어나는 순간(예: `running`) 참이 된다. 그 뒤 **하트비트 필드가 없으면 `startedAt` 기준 `heartbeatTimeoutSeconds`(설정값 180초)로 판정한다.** 즉 Orca `task-list`가 `lastHeartbeatAt|last_heartbeat_at|heartbeatAt|heartbeat_at` 중 하나를 실제로 내려주지 않으면 **정상 작동 중인 워커가 3분에 죽는다.**

`Wait-Worker`가 이 예외를 throw하고, `Invoke-ImplementationUnit`의 catch는 `/AGY_QUOTA_EXHAUSTED|quota/`만 재시도하므로 **런 전체가 failed로 끝난다.** 설계·구현·리뷰 에이전트가 3분 안에 끝나는 경우는 사실상 없다.

> **적용 전 확인:** 실제 응답에 하트비트 필드가 있는지 보라. 있고 갱신된다면 P0-3은 해당 없음이다.
> ```bash
> orca orchestration task-list --json
> ```

패치는 하트비트 예산과 무진행 상한을 **분리**한다. 하트비트 부재는 워커 사망의 증거가 아니므로, 짧은 하트비트 예산을 재사용하지 않고 훨씬 큰 상한만 적용한다.

`orchestrator.yaml`:

```json
    "workerLifecycle": {
      "acceptanceTimeoutSeconds": 60,
      "heartbeatTimeoutSeconds": 180,
      "noProgressTimeoutSeconds": 5400,
      "pollIntervalSeconds": 10
    },
```

`Get-WorkerWatchdogDecision`에 `[int]$NoProgressTimeoutSeconds = 0`을 `[datetime]$Now` **앞**에 추가하고, 무하트비트 분기를 새 상한으로 바꾼다. `0`은 판정 비활성을 뜻한다.

```powershell
    } elseif ($accepted -and $NoProgressTimeoutSeconds -gt 0 -and
              (($nowUtc - $started).TotalSeconds -ge $NoProgressTimeoutSeconds)) {
        # Orca does not always expose a task heartbeat. Absence of a heartbeat is
        # not evidence of a dead worker, so it must not reuse the short heartbeat
        # budget - only a much larger no-progress ceiling may expire the worker.
        return [pscustomobject]@{
            expired = $true; reason = 'worker-no-progress-timeout'; status = $status; accepted = $true
        }
    }
```

> ### 함정 — 이 파라미터 추가만으로는 모듈이 깨진다
>
> `Orchestrator.Core.psm1:314`의 기존 호출이 **위치 인자 5개**다.
>
> ```powershell
> $watchdog = Get-WorkerWatchdogDecision $worker $task $AcceptanceTimeoutSeconds $HeartbeatTimeoutSeconds $Now
> ```
>
> 5번째에 `[int]` 파라미터를 끼우면 `$Now`(DateTime)가 그 자리로 밀려 캐스팅이 실패한다. 실측:
>
> ```
> THROWS: Cannot process argument transformation on parameter 'N'.
>         Cannot convert value "2026-07-27 오전 11:54:08" to type "System.Int32".
>         Error: "Invalid cast from 'DateTime' to 'Int32'."
> ```
>
> 이 호출을 **명명 인자로 바꿔야 한다.** `Get-RunLivenessDecision`에도 `[int]$NoProgressTimeoutSeconds = 0`을 추가해 전달한다. 안 하면 supervisor 판정이 코디네이터와 어긋난다.
>
> ```powershell
>             $watchdog = Get-WorkerWatchdogDecision `
>                 -Worker $worker -Task $task `
>                 -AcceptanceTimeoutSeconds $AcceptanceTimeoutSeconds `
>                 -HeartbeatTimeoutSeconds $HeartbeatTimeoutSeconds `
>                 -NoProgressTimeoutSeconds $NoProgressTimeoutSeconds `
>                 -Now $Now
> ```

`coordinator.ps1`의 `Wait-Worker`는 설정값을 읽어 전달하고, 감사 이벤트 타입 분기에 새 사유를 반영한다. 전부 패치에 포함.

---

## 3. P1 — 조용히 잘못 동작하는 결함 (패치 포함)

### P1-1. 프롬프트 길이 비교가 문자열 비교로 수행됨

`scripts/coordinator.ps1:507`

```powershell
if ([string]$State.prompt.Length -gt [int]$policy.maxPromptCharacters) { return $false }
```

`[string]`이 `$State.prompt`가 아니라 **`.Length`(정수)에 걸려 있다.** 좌변이 문자열이므로 우변도 문자열로 변환되어 **사전순 비교**가 된다.

```
[string]$p.Length -gt 700    => False    # $p 는 1200자
([string]$p).Length -gt 700  => True
```

`"1200"`은 `"700"`보다 사전순으로 작으므로 **1200자짜리 복잡한 프롬프트가 simple 모드로 분류된다.** 그러면 적대적 설계 검증·이중 리뷰·중재를 모두 건너뛰고 단일 Opus 워커가 커밋·푸시·PR까지 수행한다. **이 스킬의 품질 보증 장치 전체가 무력화되는 경로다.**

`maxPromptCharacters` 700 기준에서 오분류 구간은 `1000`~`6999`, `10000`~`69999` 등 — **실무에서 가장 흔한 1000자 이상 프롬프트가 전부 오분류된다.**

```powershell
    # The cast must wrap the property, not the length. Casting the Int32 length
    # forces a lexicographic comparison, making "1200" -gt "700" evaluate false.
    if (([string]$State.prompt).Length -gt [int]$policy.maxPromptCharacters) { return $false }
```

> **함정 — 주석 문구:** 설명 주석에 `[string]$State.prompt.Length`를 그대로 인용하면 §7-2의 정적 부정 단정이 **정상 코드에서도 실패한다.** 정적 검사는 코드와 주석을 구분하지 못한다. 위 문구처럼 결함 토큰을 인용하지 않게 써라. 실제로 이 함정에 걸려 테스트가 한 번 실패했다.

### P1-2. 설정 키 누락 시 supervisor가 치명적으로 fail-open

`scripts/supervisor.ps1:55`, `:69`, `:70`, `:258`

`supervisor.ps1`은 스크립트라 모듈의 `Set-StrictMode`가 적용되지 않는다. `$config.policy.livenessSupervisor`가 없으면 조용히 `$null`이 되고 `[int]$null`은 `0`이 된다.

```
pollIntervalSeconds       -> [int]$null = 0   => Start-Sleep -Seconds 0 = 타이트 무한 루프
requiredConsecutiveStalls -> [int]$null = 0   => 'stallCount -ge 0' 항상 참
```

결과가 둘 다 심각하다.

1. `Start-Sleep -Seconds 0` → 폴링 루프가 대기 없이 회전하며 `orca task-list` + `orca terminal list`를 무제한 호출한다. CPU를 태우고 §6의 페이징 파일 고갈을 직접 유발한다.
2. `RequiredConsecutiveStalls = 0` → 첫 관측부터 `$stallCount -ge 0`이 참이 되어 **정상 런이 즉시 `needs-user`로 종결된다.** "LLM 판정 하나로는 런을 멈출 수 없다"는 이 설계의 핵심 안전 속성이 설정 누락만으로 무너진다.

가설이 아니다. **`config-rollback`이 정확히 이 상황을 만든다** — `livenessSupervisor` 키가 없던 이전 설정을 복원하면 즉시 발생한다.

`supervisor.ps1`에 명시적 기본값으로 fail-closed하는 해석기를 추가하고, 정책 접근을 전부 경유시킨다.

```powershell
function Get-LivenessPolicy([object]$Config) {
    # This script is not under Set-StrictMode, so a missing policy block silently
    # becomes $null and [int]$null = 0. A zero poll interval spins the loop, and
    # zero required stalls terminates healthy runs on the first observation.
    # Resolve against explicit defaults instead.
    $defaults = [ordered]@{
        pollIntervalSeconds          = 15
        requiredConsecutiveStalls    = 2
        stallGraceSeconds            = 30
        coordinatorStateStaleSeconds = 300
    }
    $policy = $null
    if ($Config.policy.PSObject.Properties['livenessSupervisor']) {
        $policy = $Config.policy.livenessSupervisor
    }
    $resolved = [ordered]@{}
    foreach ($key in $defaults.Keys) {
        $value = 0
        if ($policy -and $policy.PSObject.Properties[$key]) { $value = [int]$policy.$key }
        if ($value -le 0) { $value = $defaults[$key] }
        $resolved[$key] = $value
    }
    [pscustomobject]$resolved
}
```

`0`이 **명시적으로 들어와도** 기본값으로 치환한다는 점이 중요하다. 패치에 포함.

### P1-3. `Invoke-SolVerdict`의 네이티브 인자 따옴표 중첩

`scripts/supervisor.ps1:117`

```powershell
$rawLines = @(& codex exec --model $route.model -c "model_reasoning_effort=`"$($route.effort)`"" ... 2>&1)
```

PS 5.1의 네이티브 인자 전달은 중첩 따옴표를 신뢰할 수 없게 재조립한다. 값에 공백이 없으므로 따옴표 자체가 불필요하다. 또한 이 호출도 P0-2의 `2>&1` 문제를 안고 있다. 지금은 호출부 try/catch(`:223`)에 삼켜져 `verdict = 'unavailable'`로 강등되므로 즉사하지는 않지만, **판정이 항상 불가로 떨어져 supervisor의 모델 교차검증이 사실상 죽은 코드가 된다.**

```powershell
    # PowerShell 5 re-quotes native arguments unreliably; the value has no spaces
    # so the embedded quotes are unnecessary and actively harmful.
    $capture = Invoke-NativeCapture 'codex' @(
        'exec', '--model', [string]$route.model,
        '-c', "model_reasoning_effort=$($route.effort)",
        '--dangerously-bypass-approvals-and-sandbox', '--json', $prompt
    )
    $rawLines = @(($capture.stdout -split "`n"))
    $exitCode = $capture.exitCode
```

### P1-4. `Invoke-OrcaRead` 실패가 스톨 감지를 조용히 비활성화

`scripts/supervisor.ps1:21`~`:30`

`Invoke-OrcaRead`도 `2>&1`을 쓰며, throw를 catch해 `available = $false`로 강등한다. 그리고 `Get-RunLivenessDecision`은 `$TaskSnapshotAvailable`/`$TerminalSnapshotAvailable`이 false면 판정 분기를 **아예 건너뛴다**(`Orchestrator.Core.psm1:313`, `:323`).

즉 **orca가 stderr에 한 줄만 써도 supervisor는 모든 스톨을 못 보고, `no-deterministic-stall-signal`로 영원히 정상이라고 보고한다.** 좌초 런이 방치되는 조용한 실패다. 패치는 `Invoke-NativeCapture`를 쓰게 바꿔 원인을 없앤다.

추가 권장(패치 미포함): 스냅샷 획득 실패가 연속될 때 감사 로그에 경고를 남겨라. `$signature`에 `taskSnapshotAvailable`을 포함시키면 관측이 강제 기록된다.

---

## 4. P2 — 잠재 결함

### P2-1. 존재하지 않는 속성 대입은 예외를 던진다 (패치 포함)

`scripts/Orchestrator.Core.psm1:124`~`:125`

```
$o = '{"status":"running"}' | ConvertFrom-Json ; $o.error = 'boom'
THROWS: The property 'error' cannot be found on this object. Verify that the property exists and can be set.
```

`Update-RunState`(`:94`~`:103`)는 이미 이 문제를 알고 `Add-Member`로 방어하는데 **`Set-RunTerminalState`만 방어가 빠졌다.** `error`/`stopRequested` 키가 없는 state.json에 `Set-RunTerminalState ... 'failed'`를 호출하면 예외가 난다. **실패를 기록하려다 실패하는** 경로다.

공용 헬퍼를 추가하고 양쪽에서 쓴다.

```powershell
function Set-StateProperty([object]$State, [string]$Name, [AllowNull()][object]$Value) {
    # Direct assignment to an absent property throws on a ConvertFrom-Json object.
    if ($State.PSObject.Properties[$Name]) {
        $State.$Name = $Value
    } else {
        $State | Add-Member -NotePropertyName $Name -NotePropertyValue $Value
    }
}
```

### P2-2. `status` 명령이 손상된 런 디렉터리 하나에 전멸 (패치 미포함)

`scripts/orchestrate.ps1:127`~`:129`

`Read-JsonFile`은 파일이 없으면 throw하고 EAP가 `Stop`이므로 **디렉터리 하나만 state.json이 없거나 JSON이 깨져도 전체 목록 조회가 죽는다.** 현재 18개 전부는 정상이나, 런 생성 중 중단되면 즉시 재현된다.

```powershell
            Get-ChildItem -LiteralPath (Get-OrchestratorRoot) -Directory -ErrorAction SilentlyContinue |
                ForEach-Object {
                    # One unreadable run directory must not destroy the whole listing.
                    try { Read-JsonFile (Join-Path $_.FullName 'state.json') } catch { $null }
                } |
                Where-Object { $_ } |
                Sort-Object updatedAt -Descending | ConvertTo-Json -Depth 10
```

### P2-3. 좌초 런 정리 수단이 없다 — 현재 6건이 거짓 보고 중 (패치 미포함)

`orchestrate.ps1 status`는 지금 아래 6건을 살아있는 런으로 보고한다.

| runId | status | phase | pid | 코디네이터 생존 |
|---|---|---|---|---|
| `run-20260727-052649-5f1f8150` | queued | queued | (없음) | False |
| `run-20260727-053713-f9ec7aa4` | queued | queued | (없음) | False |
| `run-20260727-053735-bc13fb28` | queued | queued | (없음) | False |
| `run-20260727-082713-f8ecac34` | running | designing | 26004 | False |
| `run-20260727-082855-203f865b` | running | designing | 46256 | False |
| `run-20260727-102102-6d1128e8` | running | designing | 75592 | False |

`queued` 3건은 `coordinatorProcessId`가 아예 비어 있다 — 코디네이터 기동이 실패했는데 런이 `failed`로 전이되지 않았다. `orchestrate.ps1:104`의 catch가 실행되지 않은 경로가 존재한다는 뜻이다.

새 supervisor는 **기동 이후 생성된 런에만** 붙고, 코디네이터가 이미 죽어 있으면 `mark-failed` 후 종료하므로, supervisor가 없던 기존 6건은 영구 방치된다. `reap` 서브커맨드를 추가하라. 판정 로직은 이미 있다.

```powershell
    'reap' {
        # The liveness supervisor only attaches to runs it was started with.
        # Runs orphaned before it existed need an explicit sweep.
        $reaped = [Collections.Generic.List[object]]::new()
        foreach ($dir in @(Get-ChildItem -LiteralPath (Get-OrchestratorRoot) -Directory -ErrorAction SilentlyContinue)) {
            $state = try { Read-JsonFile (Join-Path $dir.FullName 'state.json') } catch { $null }
            if (-not $state -or (Test-TerminalRunStatus ([string]$state.status))) { continue }
            $alive = $false
            if ($state.coordinatorProcessId) {
                $process = Get-Process -Id ([int]$state.coordinatorProcessId) -ErrorAction SilentlyContinue
                $alive = [bool]($process -and (Test-CoordinatorProcessIdentity $state $process))
            }
            if ($alive) { continue }
            Set-RunTerminalState $state.runId 'failed' 'coordinator process is not alive (reaped)' | Out-Null
            Add-AuditEvent $state.runId 'reaped' @{ previousStatus = $state.status; previousPhase = $state.phase }
            $reaped.Add([ordered]@{ runId = $state.runId; previousStatus = $state.status; previousPhase = $state.phase })
        }
        [ordered]@{ reaped = @($reaped); count = $reaped.Count } | ConvertTo-Json -Depth 10
    }
```

`param()`의 `ValidateSet`(`:3`)에 `'reap'`을 추가해야 한다. P2-1 패치를 먼저 적용해야 `Set-RunTerminalState`가 구버전 state.json에서 예외를 내지 않는다.

### P2-4. `Invoke-Role`의 무제한 루프 (패치 미포함)

`scripts/coordinator.ps1:450`~`:456`. 스티어링이 워커 완료보다 계속 빠르게 도착하면 워커를 무한 재생성한다. `policy`에 `maxStaleRestartsPerRole`(예: 5)을 추가하고 초과 시 `needs-user`로 전이하라.

### P2-5. `$args` 자동 변수에 대입 (패치 미포함)

`scripts/orchestrate.ps1:53`. 실측으로 예외 없이 동작하지만 `$args`는 자동 변수이므로 이 블록이 나중에 함수로 추출되면 조용히 깨진다. 바로 아래 supervisor 쪽은 이미 `$supervisorArgs`이니 `$coordinatorArgs`로 통일하라.

### P2-6. supervisor 기동 실패 시 프로세스 누수 (패치 미포함)

`scripts/orchestrate.ps1:99`~`:107`. catch는 `$process`(코디네이터)만 정리한다. `Update-RunState`(`:76`)에서 예외가 나면 이미 기동된 `$supervisorProcess`가 고아로 남는다.

---

## 5. 인코딩 — 이미 런타임을 죽인 적 있는 결함

이 스킬의 모든 파일이 **BOM이 없다.** PS 5.1은 BOM 없는 스크립트를 UTF-8이 아니라 **ANSI 코드페이지**로 디코딩한다. 이 환경의 ANSI는 cp949(`ks_c_5601-1987`)다.

`run-20260727-100607-3f0b1eaa`의 실제 실패가 그 결과다.

```
"(parallel|architecture|...|refactor|硫??蹂묐젹|?꾪궎?띿쿂|蹂댁븞|留덉씠洹몃젅?댁뀡|...)"
구문 분석 - 수량자 {x,y} 앞에 아무 것도 없습니다.
```

소스에 하드코딩됐던 한국어 키워드가 cp949로 깨져 **정규식 자체가 문법 오류**가 됐다. 현재는 키워드를 설정으로 옮기고 프롬프트 글리프를 코드포인트로 생성(`coordinator.ps1:142`~`:144`)해 회피한 상태이며 스크립트의 non-ASCII 바이트는 0이다.

**그러나 근본 원인은 그대로다.** 스크립트에 한글 주석이나 메시지를 한 글자 넣는 순간 재발한다.

| 파일 | BOM | non-ASCII 바이트 |
|---|---|---:|
| `coordinator.ps1` / `orchestrate.ps1` / `Orchestrator.Core.psm1` | 없음 | 0 |
| `supervisor.ps1` / `regression-test.ps1` / `self-test.ps1` | 없음 | 0 |
| `orchestrator.yaml` | 없음 | **219** |

**조치 1 — 모든 `.ps1`/`.psm1`에 UTF-8 BOM을 넣어라.** 재발이 원천 차단된다. (`orca-skill.patch`는 BOM 없는 현행 규약을 유지한다. BOM 추가는 diff와 충돌하지 않도록 **패치 적용 후** 별도로 실행하라.)

```bash
powershell -NoProfile -Command "Get-ChildItem 'D:\OneDrive\문서\AX\orcastration\skills\orca-agent-orchestrator\scripts' -File | Where-Object { $_.Extension -in '.ps1','.psm1' } | ForEach-Object { $t=[IO.File]::ReadAllText($_.FullName,[Text.UTF8Encoding]::new($false)); [IO.File]::WriteAllText($_.FullName,$t,[Text.UTF8Encoding]::new($true)) }"
```

**조치 2 — `self-test.ps1:21`, `:24`, `:35`의 `Get-Content -Raw`에 `-Encoding UTF8`을 붙여라.** 현재는 인코딩 미지정이라 cp949로 읽는다. 검사 대상 정규식이 전부 ASCII라 우연히 통과하고 있을 뿐이다.

**조치 3 — `orchestrator.yaml`은 이름만 YAML이고 내용은 JSON이다.** `Read-JsonFile`이 `ConvertFrom-Json`으로 읽는다. non-ASCII 219바이트 + BOM 없음이라, `-Encoding UTF8` 없이 읽는 코드는 **즉시 깨진다**(재현 확인). `Get-ConfigPath`(`Orchestrator.Core.psm1:36`) 한 줄만 고치면 되니 `orchestrator.json`으로 개명하고 BOM을 넣어라.

참고로 `Write-JsonAtomic`의 `Set-Content -Encoding UTF8`은 PS 5.1에서 **BOM을 붙인다**(실측 `0xEF 0xBB 0xBF`). 따라서 `config-set`을 한 번 실행하면 설정 파일이 BOM을 얻어 **배포 파일과 런타임 파일의 바이트가 달라진다.** 처음부터 BOM을 넣어 일치시켜라.

---

## 6. 운영 — 페이징 파일 고갈

`run-20260727-102102-6d1128e8`:

```
Unable to start the Orca CLI: 이 작업을 완료하기 위한 페이징 파일이 너무 작습니다
```

프로세스 생성 시점의 커밋 한도 초과(`ERROR_COMMITMENT_LIMIT`)다. 측정값:

```
물리 메모리 16324 MB (여유 6506 MB) · 가상 총량 29124 MB (여유 13846 MB)
pagefile 할당 12800 MB · 현재 사용 21 MB · 최대 사용 21 MB
```

pagefile이 12.8GB 할당인데 최대 사용이 21MB에 그친 것은 **시스템이 필요 시점에 확장하지 못했다**는 신호다.

구조적 원인은 폴링 설계다. `Invoke-OrcaJson`은 호출마다 **새 `orca` 프로세스를 띄운다.**

- `Wait-Worker`: `pollIntervalSeconds`마다 `orca orchestration task-list` 1회
- `Wait-AgentReady`: 1.5초마다 `orca terminal read` 1회
- `supervisor.ps1`: 15초마다 `task-list` + `terminal list` 2회

코디네이터는 단일 스레드로 워커를 순차 대기하므로 런 하나당 지속 약 0.5~0.7 spawn/s다. 그런데 **동시에 running 상태인 런이 3건**이었고(§P2-3), Claude 데스크톱·Codex 데스크톱·다수 node MCP 서버가 함께 떠 있다. 각 `orca` 기동이 수백 MB를 커밋하면 순간 중첩으로 한도를 넘긴다.

1. **`workerLifecycle.pollIntervalSeconds`를 2 → 10으로 올렸다** (패치 포함). 워커 작업은 분 단위다. 2초 폴링은 얻는 것 없이 프로세스 생성률만 5배로 만든다.
2. **`task-list` 결과를 폴링 틱 단위로 캐시하라** (패치 미포함). 지금은 워커별로 전체 목록을 새로 받는다. 틱마다 1회 조회해 `taskId`로 찾도록 바꾸면 워커 수에 비례한 spawn이 사라진다.
3. **pagefile 초기 크기를 물리 메모리 이상으로 고정하라.** 스킬 결함이 아니라 환경 설정이며 사용자가 시스템 속성에서 직접 변경해야 한다.

`Invoke-OrcaJson`에 재시도 도입도 검토하라 — 커밋 한도 초과는 본질적으로 일시적 실패이므로 `Unable to start the Orca CLI`에 대한 지수 백오프 3회 재시도는 정당하다. 단 P0-1/P0-2를 먼저 고쳐야 재시도가 의미를 갖는다.

---

## 7. 테스트 보강 — `orca-skill-behaviour-test.ps1`

`scripts\behaviour-test.ps1`로 추가하고 `self-test.ps1` 끝에 한 줄 붙이면 기존 흐름에 편입된다.

```powershell
& (Join-Path $PSScriptRoot 'behaviour-test.ps1')
```

포함 내용:

| 검사 | 잡는 결함 |
|---|---|
| `Invoke-NativeCapture`를 `cmd.exe`로 실행해 exit 0 + stderr 노이즈 / exit 9 / EAP 복원 검증 | P0-1, P0-2 |
| 1200자 프롬프트가 simple 예산을 초과함 + 소스에 결함 캐스팅 부재 | P1-1 |
| `livenessSupervisor` 4개 키 존재·양수, 블록 누락 및 명시적 0에서 안전 기본값 복귀 | P1-2 |
| 45분/2시간 워커, 미수락 워커, 오래된 하트비트에 대한 워치독 판정 | P0-3 |
| `Get-RunLivenessDecision`을 새 인자로 호출 (위치 인자 깨짐 회귀) | P0-3 함정 |
| `error` 키 없는 state.json을 failed로 전이 | P2-1 |

검증됨: **패치 적용 트리에서 통과, 미적용 트리에서 실패.**

```
=== portable behaviour test vs PATCHED copy ===
All orchestrator behaviour tests passed.
   exit=0

=== same test vs UNPATCHED snapshot ===
   CAUGHT (expected): BEHAVIOUR ASSERTION FAILED: function Invoke-NativeCapture exists
```

### 7-0. 기존 정적 단정 재조정 (필수)

`regression-test.ps1:43`은 `Invoke-OrcaJson` 본문에서 `$LASTEXITCODE`를 찾는다. 프리미티브를 모듈로 옮기면 **이 단정이 실패한다.** 새 위치를 겨냥하도록 바꿔야 한다. 패치에 포함.

```powershell
$invokeOrca = Get-FunctionText $coordinatorPath 'Invoke-OrcaJson'
Assert ($invokeOrca -match 'Invoke-NativeCapture') 'Orca calls go through the tested native capture primitive'

# The exit code and stderr handling now live in one auditable primitive. Assigning
# $LASTEXITCODE locally shadows the global the engine writes, and merging native
# stderr while ErrorActionPreference is 'Stop' terminates even on exit code 0.
$nativeCapture = Get-FunctionText $modulePath 'Invoke-NativeCapture'
Assert ($nativeCapture -match '\$global:LASTEXITCODE') 'the exit code is read from the global automatic variable'
Assert (-not ($nativeCapture -match '(?m)^\s*\$LASTEXITCODE\s*=')) 'LASTEXITCODE is never assigned into local scope'
Assert ($nativeCapture -match "ErrorActionPreference = 'Continue'") 'the native call lowers ErrorActionPreference across the invocation'
Assert ($nativeCapture -match 'ErrorRecord') 'stderr is separated from stdout by object type'
```

### 7-1. 하네스 종료 코드 주의

`Invoke-NativeCapture`는 관측한 종료 코드를 `$global:LASTEXITCODE`에 남긴다. 실패 케이스를 테스트한 뒤 스크립트가 끝나면 **통과했는데도 하네스가 비정상 종료 코드를 반환한다.** 동봉 테스트는 마지막에 초기화한다.

```powershell
$global:LASTEXITCODE = 0
exit 0
```

### 7-2. 추가 권장 리팩터링

`Test-SimpleWork`는 `coordinator.ps1` 안에 있어 직접 호출이 어렵고 지금은 소스 텍스트로만 검사한다. 모듈로 옮기고 config를 인자로 받게 하면 진짜 단위 테스트가 된다. 권장한다.

---

## 8. 적용 순서

`orca-skill.patch`가 P0-1 · P0-2 · P0-3 · P1-1 · P1-2 · P1-3 · P1-4 · P2-1 · §6-1 · §7-0을 한 번에 처리한다.

1. `patch -p1 --dry-run` → 깨끗하면 실제 적용
2. `orca-skill-behaviour-test.ps1`을 `scripts\behaviour-test.ps1`로 복사, `self-test.ps1`에 호출 한 줄 추가
3. `self-test.ps1` 실행 → 두 스위트 모두 통과 확인
4. **P0-3 전제 확인**: `orca orchestration task-list --json`에 하트비트 필드가 있는지 확인. 있으면 `noProgressTimeoutSeconds`는 안전망으로만 남는다
5. §5 인코딩 조치 (BOM 추가, `-Encoding UTF8`, 설정 파일 개명)
6. P2-2 · P2-3 · P2-4 · P2-5 · P2-6 수동 적용
7. `reap`으로 좌초 6건 정리
8. 실제 런 1건을 끝까지 돌려 확인

검증:

```bash
powershell -NoProfile -ExecutionPolicy Bypass -File "D:\OneDrive\문서\AX\orcastration\skills\orca-agent-orchestrator\scripts\self-test.ps1"
```

정적·행위 테스트 통과는 필요조건일 뿐이다. 실제 런의 감사 로그에 `orca-command-failed`가 없어야 P0-1/P0-2가 해결된 것이다.

```bash
powershell -NoProfile -Command "Get-Content -LiteralPath \"$env:APPDATA\Orca\orchestration-runs\<runId>\events.jsonl\" -Encoding UTF8 | ForEach-Object { ($_ | ConvertFrom-Json).type } | Group-Object | Sort-Object Count -Descending"
```

---

## 부록. 실측 근거 요약

| # | 주장 | 검증 방법 | 결과 |
|---|---|---|---|
| P0-1 | 함수 내 `$LASTEXITCODE` 대입이 전역을 가린다 | 함수에서 대입 후 `cmd /c "exit 3"` | 지역 `$null`, 전역 `3` |
| P0-2 | EAP=Stop + `2>&1`은 exit 0에도 throw | `cmd /c "echo oops 1>&2 & exit 0" 2>&1` | `RemoteException :: oops` |
| P0-2 | `2> file`도 동일하게 throw (오답 확인) | 같은 명령을 파일로 리다이렉트 | `THREW: oops` |
| P0-2 | EAP 완화 + 타입 분리로 해결 | `ErrorActionPreference='Continue'` + `-is [ErrorRecord]` | exit·stdout·stderr 정상 |
| P0-3 | 위치 인자 5개 호출에 `[int]` 삽입은 캐스팅 실패 | 동일 구조 재현 | `Invalid cast from 'DateTime' to 'Int32'` |
| P1-1 | `[string]$x.Length -gt 700`은 문자열 비교 | 1200자 문자열 양쪽 비교 | 잘못=`False`, 올바름=`True` |
| P1-2 | 설정 키 누락 시 `[int]$null = 0` | `'{"policy":{}}'` 파싱 후 접근 | `0`, `0` |
| P2-1 | 없는 속성 대입은 예외 | `ConvertFrom-Json` 객체에 `$o.error = 'boom'` | `The property 'error' cannot be found` |
| P2-5 | `$args` 대입은 예외 없이 동작 | `[CmdletBinding()]` 스크립트에서 대입 | 정상 (스타일 문제만) |
| §5 | BOM 없는 스크립트를 cp949로 디코딩 | ANSI 코드페이지 + 실패 로그 | `ks_c_5601-1987`, 정규식 문법 오류 |
| §5 | `Set-Content -Encoding UTF8`은 BOM을 붙인다 | 파일 첫 3바이트 확인 | `0xEF 0xBB 0xBF` |
| §6 | 커밋 한도 초과 | `Win32_PageFileUsage`, `Win32_OperatingSystem` | 가상 여유 13846 MB, pagefile 최대사용 21 MB |
| 전체 | 패치가 클린 적용되고 검증본과 동일 | `patch -p1` 후 `diff -r` | `IDENTICAL to validated patched tree` |
