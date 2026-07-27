# orca-agent-orchestrator — 현재 상태

최종 검증: 2026-07-27 14:55 · Windows 11 Pro 26200 · Windows PowerShell 5.1 · ANSI 코드페이지 cp949

## 상태 확인

```bash
powershell -NoProfile -ExecutionPolicy Bypass -File "D:\OneDrive\문서\AX\orcastration\skills\orca-agent-orchestrator\scripts\self-test.ps1"
```

```text
All orchestrator regression tests passed.
All supervisor regression tests passed.
All orchestrator behaviour tests passed.
All orchestrator self-tests passed.
```

`self-test.ps1` 하나가 네 스위트를 전부 실행한다. 핵심은 `behaviour-test.ps1`이다 — 이전에는 정적 검사만 있어서 **테스트가 전부 통과하는데 런타임은 한 줄도 못 도는** 상태였다.

## 라이브 검증 결과

**실패 경로는 실제 Orca CLI로 끝까지 검증했다.** Orca 앱을 끈 상태로 실제 런을 두 번 돌렸다.

`run-20260727-144734-f673c12e` (수정 후):

```text
status  = failed
error   = Orca terminal create failed with native exit code 1: { "ok": false,
          "error": { "code": "runtime_unavailable",
                     "message": "Could not connect to the running Orca app..." } }
audit   = run-created, phase, orca-command-failed, failed
temp    = 없음
summary = 생성됨
```

- 코디네이터가 **진짜 원인**을 보고한다. 이전 실패 로그의 `Could not determine terminal handle for design.primary.`처럼 오해를 부르는 메시지가 아니다.
- supervisor가 독립적으로 코디네이터 사망을 탐지해 `mark-failed`(deterministic, LLM 불필요) 후 정상 종료했다. `supervisor.error.log`는 비어 있다.
- 고아 프로세스도, 고아 임시 파일도 없다.

즉 P0-1(종료 코드) · P0-2(stderr) · RPC `ok` 검증 체인이 **실제 Orca 상대로** 작동한다.

**성공 경로는 여전히 미검증이다.** Orca 앱 런타임이 떠 있지 않으면(`orca.exe` 프로세스 없음 → `runtime_unavailable`) 워커를 만들 수 없다. 확인하려면 Orca 앱을 켜고 런 1건을 끝까지 돌려야 한다. 미확인 항목:

- 실제 Claude/Opus 터미널에 prompt injection이 성공하는지
- `orca orchestration task-list --json`이 하트비트 필드를 내려주는지 — 안 내려주면 `noProgressTimeoutSeconds`(5400)가 유일한 보호 장치다
- Windows `Path`/`PATH` 중복 문제와 injection 실패의 인과 관계

> **publish 주의**: 이 저장소에는 `github.com/6Soo/orcastration` 원격이 연결돼 있고 커밋은 0개다. 성공 경로 끝에는 커밋·푸시·PR 생성이 있다. 시험 런이라면 먼저 `policy.publishAfterApproval`을 `false`로 두라 — 이제 실제로 동작한다(아래 D3).

## 라이브 실행이 찾아낸 결함

정적 분석으로는 찾을 수 없었고, 첫 라이브 런 3초 만에 드러났다.

**`Write-JsonAtomic`이 원자적이지 않았다** (`Orchestrator.Core.psm1`)

```text
Move-Item : Cannot create a file when that file already exists.
  Orchestrator.Core.psm1:25   Move-Item -LiteralPath $temp -Destination $Path -Force
```

`Move-Item -Force`는 원자적 교체가 아니라 **삭제 후 생성**이다. Defender·동기화 클라이언트·다른 리더가 대상 파일을 순간적으로 잡고 있으면 삭제가 실패하고, 이어지는 생성이 "이미 존재한다"고 보고한다. 런 디렉터리에 `.state.json.*.tmp`(2042바이트)가 방치된 것도 확인했다.

결정적 재현(같은 프로세스에서 대상 파일을 배타적으로 잠근 뒤 쓰기 시도):

| | 기존 `Move-Item -Force` | 수정 `File.Replace` + 재시도 |
|---|---|---|
| 잠긴 대상 | **"Cannot create a file when that file already exists."** — 라이브 로그와 동일 | `being used by another process` (진짜 원인) |
| 임시 파일 | **누출 1건**, 잠금 해제 후에도 잔존 | 0건 |
| 잠금 해제 후 | 성공하지만 고아 파일 잔존 | 성공, 고아 없음 |

부수 발견: `[IO.File]::Replace($src,$dst,$null)`은 실패한다("The path is not of a legal form") — PowerShell이 `$null`을 빈 문자열로 변환하기 때문이다. `[NullString]::Value`를 써야 한다.

동시 쓰기 160회로는 재현되지 않았다(0/160). 트리거는 외부 프로세스의 순간적 파일 점유이며, 위 잠금 테스트로 기제를 확정했다.

## 수정된 결함

전부 실행으로 확인했고, 미적용 트리에서는 해당 검사가 실패하는 것도 확인했다.

### 스킬이 전혀 동작할 수 없던 것

| 결함 | 원인 |
|---|---|
| 모든 Orca RPC가 항상 실패 | 함수 안 `$LASTEXITCODE = $null`이 지역 변수를 만들어 엔진이 쓰는 전역을 가림 → 종료 코드가 항상 `$null` |
| stderr 한 줄에 즉사 | PS5.1은 네이티브 `2>&1`을 `ErrorRecord`로 감싸므로 EAP=Stop에서 **종료 코드 0에도** 종결 예외. `2> $file`로는 해결되지 않음 |
| 정상 워커가 180초에 강제 종료 | 하트비트 부재를 짧은 heartbeat 예산으로 판정. `noProgressTimeoutSeconds`(5400)로 분리 |
| 공백 포함 경로에서 기동 불가 | `Start-Process -ArgumentList`가 따옴표를 붙이지 않아 `-File`이 공백에서 잘림. `C:\Users\First Last\...`면 코디네이터가 절대 안 뜬다 |
| 상태 파일 쓰기가 비원자적 | 위 라이브 발견 |

### 조용히 잘못 동작하던 것

| 결함 | 원인 |
|---|---|
| 품질 보증 장치 전체 무력화 | `[string]$State.prompt.Length`가 정수를 문자열로 캐스팅해 사전순 비교. `"1200" -gt "700"` = false → 1000자 이상 프롬프트가 전부 simple 모드 |
| 설정 누락 시 정상 런 즉사 | supervisor는 StrictMode 밖이라 `[int]$null` = 0 → `Start-Sleep 0`(타이트 루프) + `requiredConsecutiveStalls=0`(첫 관측에 종결). `config-rollback`이 이 상황을 만든다 |
| 리포트 하나에 런 관측 불가 | `New-Summary`가 `usage`/`summary`/`requirementsRevision` 누락 시 StrictMode 예외. 리포트는 LLM이 쓰므로 필드 누락은 정상 경로다 |
| terminal 런이 계속 워커를 띄움 | `Test-StopRequested`가 `stopRequested`만 확인. supervisor가 `needs-user`로 바꿔도 코디네이터는 진행해 PR까지 만들 수 있었다 |
| 워커 무한 생성 | 리포트에 `requirementsRevision`이 없으면 `[int]$null`=0이 항상 "stale"로 읽혀 `while($true)`가 Orca 터미널을 무한 생성 |
| 스티어링이 사전순 적용 | `Sort-Object Name` → `1, 10, 11, 2, 9`. 리비전 9 넘으면 요구사항 순서가 뒤바뀐다 |
| 실행 실패가 성공으로 보고 | `exit $LASTEXITCODE`는 `$LASTEXITCODE`가 `$null`일 때 0을 반환 |
| cancelled가 성공으로 수용 | `completed/done/failed/cancelled`를 모두 받고 `failed`만 거부 |
| 설정 다수가 장식 | 하드코딩된 값들. `self-test.ps1`이 그 값들을 검증해 **죽은 설정을 인증**하고 있었다 |

### 이번 라운드 (D1–D5)

| # | 결함 | 수정 |
|---|---|---|
| D1 | `reap`이 런만 failed로 바꾸고 워커는 계속 저장소를 고쳤다 | `Invoke-RunCleanup`을 `stop`과 공유. supervisor·코디네이터 종료, 터미널 인터럽트, 태스크 취소를 시도하고 `reapCleanup`에 결과를 기록 |
| D2 | supervisor가 죽으면 아무도 몰랐다 | supervisor가 매 폴링마다 `supervisorHeartbeatAt` 기록. `status`가 `liveness` 블록(coordinatorAlive/supervisorAlive/unsupervised) 노출. `reap`이 감시 없는 런을 `unsupervised`로 보고 |
| D3 | `publishAfterApproval=false`인데도 PR 생성 | `Test-PublishAllowed`로 두 publish 지점을 게이트, 건너뛰면 `publish-skipped` 감사 |
| D4 | stall grace가 워커 나이 기준 | 스톨 **최초 관측 시점**부터 계산. 45분 된 정상 워커의 첫 스톨 관측은 개입하지 않고, 60초 경과 후에만 개입 |
| D5 | workItem 의존성 무시 | 의존성 충족 항목만 릴리스(위상 정렬), 충족 불가 집합은 `workitem-dependency-unsatisfiable` 감사 후 결정적으로 진행(무한 대기 방지) |

### 인코딩 — 근본 원인 해결

모든 `.ps1`/`.psm1`과 `orchestrator.yaml`에 **UTF-8 BOM**을 넣었다. PS5.1은 BOM 없는 스크립트를 cp949로 디코딩하는데, 그게 `run-20260727-100607`을 죽인 원인이다:

```text
"(parallel|architecture|...|硫??蹂묐젹|...)" 구문 분석 - 수량자 {x,y} 앞에 아무 것도 없습니다.
```

하드코딩된 한국어 키워드가 깨져 **정규식 자체가 문법 오류**가 됐다. 검증: BOM 적용 후 스크립트에 한국어 리터럴을 넣어 정규식을 만들면 `match: True`가 나온다.

`self-test.ps1`의 `Get-Content -Raw` 3곳에 `-Encoding UTF8`을 추가했고, `behaviour-test.ps1`에 회귀 가드를 넣었다 — 모든 소스 파일의 BOM 존재와 한국어 설정값의 코드포인트 일치(`미제공` = U+BBF8 U+C81C U+ACF5, `병렬` = U+BCD1 U+B82C)를 검사한다.

`orchestrator.yaml`은 이름만 YAML이고 내용은 JSON이다. BOM으로 실제 실패 모드는 막았지만 이름은 그대로 두었다 — `orchestrator.json`으로 개명하려면 `Get-ConfigPath` 한 줄만 고치면 된다.

## 남은 결함 (미수정)

1. **`Invoke-BoundedCommand`가 호출마다 `powershell.exe`를 띄운다** — orca 프로세스와 합쳐 커밋 압력이 2배다. `task-list` 결과를 폴링 틱 단위로 캐시하면 워커 수에 비례한 spawn을 없앨 수 있다.
2. **supervisor 자동 재시작 없음** — D2로 *가시성*은 확보했지만(`status`의 `unsupervised`, `reap`의 보고), 죽은 supervisor를 되살리지는 않는다. 재시작 정책은 설계 결정이 필요하다.
3. **`autoApprovePermissions`가 미사용** — 남은 장식 설정.
4. **`Invoke-RunCleanup`의 정리 결과가 best-effort** — Orca가 죽어 있으면 터미널 인터럽트가 실패하고 `error`로 기록된다. 워커가 실제로 멈췄는지 확인하지 않는다.

## 환경 주의사항

- **커밋 한도가 빡빡하다.** 작업 중 가상 메모리 여유가 46GB 중 126MB까지 떨어져 `Microsoft.PowerShell.Utility` 자동 로드가 실패하고 짧은 자식 프로세스가 타임아웃 예산을 넘겼다. **코드 결함처럼 보이지만 아니다** — 메모리 회복 후 같은 케이스가 0/6 오탐이었다. 실제 런을 죽인 `Unable to start the Orca CLI: 페이징 파일이 너무 작습니다`가 같은 원인이다. 테스트 실패를 결함으로 판정하기 전에 `Win32_OperatingSystem.FreeVirtualMemory`를 확인하라.
- **codex CLI의 read-only 샌드박스가 이 PC에서 동작하지 않는다** — `codex-windows-sandbox-setup.exe: program not found` (CLI 0.145.0 vs 러너 0.146.0-alpha 불일치). 협동 검증에는 소스를 프롬프트에 인라인으로 넣고 분석만 요청하는 방식이 유효했다.

## 이 저장소에 커밋이 없다

`git log`가 비어 있어 지금까지의 작업 전부가 복구 불가 상태다. 원격(`github.com/6Soo/orcastration`)은 연결돼 있다. 초기 커밋을 권한다.

## 파일

- `skills/orca-agent-orchestrator/` — 스킬 본체 (모든 스크립트 UTF-8 BOM)
- `scripts/behaviour-test.ps1` — 행위 기반 테스트 (`self-test.ps1`이 호출)
- `scripts/fixtures/hung-codex.ps1` — 타임아웃 경로 fixture
- `audit-archive/ORCA_SKILL_PATCH.md` — 1차 결함 분석. 라인 번호와 패치 본문은 낡았고 근거 기록으로만 유효하다
- `audit-archive/ORCA_SKILL_REVIEW.md` — Codex의 수용·반박 기록

`%APPDATA%\Orca\orchestration-runs`에 검증용 런 2건이 남아 있다: `run-20260727-144144-7e75c752`(수정 전, 상태 쓰기 실패), `run-20260727-144734-f673c12e`(수정 후, 정상적인 `runtime_unavailable`). 비교 증거로 남겨두었다.
