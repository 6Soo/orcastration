# Orca 오케스트레이터 Claude 리포트 반박·수용 검토

검토일: 2026-07-27  
검토 범위: `ORCA_SKILL_PATCH.md`, 현재 `skills/orca-agent-orchestrator` 트리, 제공된 행위 테스트
원칙: 실행 가능한 증거와 공개 가능한 근거만 기록. 내부 추론 과정은 공개하지 않음.

최종 갱신: 2026-07-27. 아래 판정은 리포트 검토 후 적용한 현재 코드와 재실행한 행위 기반 테스트를 기준으로 한다.

## 결론

Claude 리포트의 핵심 지적(네이티브 호출 경계, 프롬프트 길이 비교, 감독자 기본값, 행위 테스트의 필요성)은 타당했다. 지적된 결함을 현재 트리에 반영했고, 행위 기반 테스트·supervisor 회귀·self-test·AST 검사를 재실행해 통과시켰다. 다만 Orca 앱 runtime이 꺼진 환경에서는 실제 Claude/Opus worker 성공 경로를 검증할 수 없으므로, live E2E 성공은 별도 미결로 남긴다.

## 항목별 판정

| 항목 | 판정 | 공개 근거 |
|---|---|---|
| `$LASTEXITCODE` 지역 섀도잉 | 수용·수정 | `Invoke-NativeCapture`에서 전역 exit code를 캡처하고 `Invoke-OrcaJson`이 이를 사용한다. exit 0+stderr 및 non-zero fixture가 통과했다. |
| 네이티브 stderr와 `ErrorActionPreference=Stop` | 수용·수정 | stdout/stderr를 타입별로 분리하고 EAP를 호출 구간에서만 완화한다. RPC 실패와 native 실행 실패를 별도 감사 이벤트로 기록한다. |
| 프롬프트 길이 캐스팅 | 수용·수정 | `([string]$State.prompt).Length`로 수정했고 1,200자 simple-mode 회귀 검사를 통과했다. |
| liveness/no-progress 정책 | 수용·수정 | heartbeat 미지원은 짧은 heartbeat timeout으로 오판하지 않고 `noProgressTimeoutSeconds=5400`을 사용한다. |
| 손상된 state 보고 경로 | 수용·수정 | 없는 `error`/`stopRequested` 속성을 안전하게 추가하고, status/reap 경로를 방어했다. |
| P2 status/reap/무제한 루프/프로세스 누수 | 부분 수용·수정 | `status`의 손상 state 격리, `reap`, supervisor cleanup, bounded snapshot/Sol 호출을 추가했다. |
| UTF-8/BOM 운영 주장 | 부분 수용, 인과 미확정 | 코드가 주요 JSON 읽기에 `-Encoding UTF8`을 사용한다. 그러나 현재 live 파일의 BOM 정책과 배포 경로가 일관적인지, 인코딩 오류가 특정 런 실패의 원인이었는지는 이 검토만으로 재현하지 못했다. |
| 테스트가 소스 정규식 중심이라는 지적 | 수용·수정 | `regression-test.ps1`을 native primitive 중심으로 보강하고 `orca-skill-behaviour-test.ps1` 행위 테스트를 실제 실행해 통과시켰다. |

## 재현한 검증

실행 명령:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\orca-skill-behaviour-test.ps1 -ScriptsPath (Resolve-Path .\skills\orca-agent-orchestrator\scripts).Path
```

결과(초기 검토 시점):

```text
The term 'Invoke-NativeCapture' is not recognized ...
```

이 초기 결과를 반영해 `Invoke-NativeCapture`를 실제 모듈에 추가하고, 테스트가 스크립트 경로를 명시적으로 사용하도록 보강했다.

최종 재실행 결과:

```text
All orchestrator behaviour tests passed.
All supervisor regression tests passed.
All orchestrator regression tests passed.
All orchestrator self-tests passed.
AST_PARSE_PASS
```

정적 확인:

- 현재 `Invoke-OrcaJson`은 `Invoke-NativeCapture`를 통해 exit/stdout/stderr를 분리한다.
- 현재 `Test-SimpleWork`는 문자열 전체의 `.Length`를 사용한다.
- 설정에는 liveness 및 no-progress 값이 존재한다.
- `regression-test.ps1`은 위 문자열의 존재 여부를 검사하지만 네이티브 명령의 실제 종료 코드/오류 스트림은 실행하지 않는다.

## 수정 수용 기준

다음 조건을 만족하기 전에는 패치를 완료로 표시하지 않는다.

1. `Invoke-NativeCapture` 같은 테스트 가능한 네이티브 호출 프리미티브를 실제 모듈에 추가하고 `Invoke-OrcaJson`이 이를 사용한다.
2. `cmd.exe` fixture로 exit 0+stderr, exit non-zero, JSON stdout 세 경우를 실행 검증한다.
3. 동봉 행위 테스트를 `scripts` 경로 없이도 실행 가능하게 하거나 명확한 사용법 오류를 반환한다.
4. supervisor의 정상 작업·무heartbeat·no-progress·coordinator 사망을 fixture로 각각 검증한다.
5. 실제 Orca dry-run과 가능한 경우 최소 live terminal 호출 결과를 별도로 기록한다. dry-run 통과를 live 성공으로 보고하지 않는다.

## 운영상 미결 사항

- 현재 보고서만으로는 Windows 환경에서 `Path/PATH` 중복 문제와 이번 프롬프트 주입 문제의 관계를 확정할 수 없다.
- 실제 Claude/Opus 터미널의 prompt injection 성공 여부를 확인하는 E2E 증거가 없다.
- Orca 앱 runtime이 꺼진 환경에서는 live worker 성공 경로를 실행할 수 없다. `runtime_unavailable` 실패 분류와 supervisor의 deterministic failed 전이는 확인했지만, 실제 worker 수신 완료는 앱 재기동 후 재검증해야 한다.

## 적용된 변경 문서

- 네이티브 호출: `Invoke-NativeCapture`, RPC/native 오류 분리, 다중 실행 파일 선택 방어
- 워커 수명: heartbeat 부재 시 no-progress 상한, polling 10초, acceptance/heartbeat 감사 이벤트
- 감독기: 설정 fail-closed 기본값, snapshot/Sol bounded timeout, 반복 snapshot 실패 감사, terminal 선확인
- 운영: `reap`, 손상 state 격리, supervisor 프로세스 cleanup, PowerShell 자동 변수 충돌 방지
- 테스트: native exit/stderr fixture, prompt 분류, liveness/no-progress, hung process timeout, supervisor 계약
