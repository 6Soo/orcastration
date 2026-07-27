# orcastration

[Orca](https://github.com/stablyai/orca) 위에서 여러 코딩 에이전트(Claude Code · Codex · Antigravity)에게
**작업 성격에 따라 토큰을 분배**하고, 그 결과를 측정하기 위한 도구 모음.

Orca 자체는 쿼터를 **보여주기만** 하고 제어하지 않는다 — 모델 폴백도, 작업 중 쿼터 정지 감지도 없다.
(근거: [docs/orca-gotchas.md](docs/orca-gotchas.md)) 이 리포는 그 빈틈을 셸 스크립트로 메운다.

## 무엇을 하나

**고추론은 비싼 모델에, 저추론은 싼 모델에.** 설계·검증처럼 판단이 필요한 단계는 프런티어 모델
두 개가 서로 반박·검증하게 하고, 실제 코드 작성은 별도 쿼터를 쓰는 저가 모델에 넘긴다.

```
T1 설계초안 (Codex sol) ──────────────────────► T2 반박 (Claude Opus) ──► T3 재반론·개정 (sol)
      └─(병렬) 구현자 쿼터 사전 탐색                                              │
                                                                                  ▼
                        T5 검증·판정 (Opus) ◄────────── T4 구현 (저추론 모델)
                              │
                     PASS → 종료 / FAIL → 수정 루프 (최대 2회)
```

사람이 개입하는 지점은 **처음 과제 한 문장**뿐이다. 설계 수용은 자동이고,
최종 판정은 T5 검증이 맡는다. escalation이 오거나 수정 한도를 넘겼을 때만 사람을 부른다.

## 설치

```bash
git clone https://github.com/6soo/orcastration.git
cd orcastration && ./install.sh      # ~/.local/bin 에 심볼릭 링크 + ~/.zshrc 설정 추가
```

`install.sh`는 두 번 이상 실행해도 안전하다(중복 추가하지 않음).

전제: `orca` CLI가 PATH에 있고 런타임이 떠 있을 것(`orca status`),
Orca 설정의 Experimental에서 orchestration이 켜져 있을 것.

## 사용법

```bash
# 사이클 한 번 — 패널이 없으면 2분할을 자동으로 만든다
cycle.sh ~/orca/myproject "결제 웹훅 재시도 로직을 만들어라"

# 구현자를 직접 지정
cycle.sh ~/orca/myproject "과제" codex        # 설계자와 같은 패널 재사용
cycle.sh ~/orca/myproject "과제" terra

# 토큰 비중 조회 — cycle.sh 와 무관하게 아무 작업에나 쓸 수 있다
token_report.py since 30      # 최근 30분
token_report.py snap          # 기준점 기록
token_report.py report        # 기준점 이후 증가분
```

환경변수: `GATE=1`(T3 뒤 사람 수용 게이트 부활) · `REPAIR_MAX=n`(수정 재시도, 기본 2) ·
`WAIT_MS=n`(대기 타임아웃) · `TERRA_CMD` / `IMPL_CHAIN` 재정의.

## 구성

| 경로 | 내용 |
|---|---|
| `bin/cycle.sh` | 설계→반박→구현→검증 사이클 + 쿼터 인지 라우팅 |
| `bin/token_report.py` | Claude·Codex 토큰 소모를 에이전트별 비중으로 |
| `docs/routing-policy.md` | 어떤 작업을 어느 모델에 보낼지의 기준 |
| `docs/orca-gotchas.md` | 실측으로 알아낸 Orca 함정들 — **다시 알아내려면 오래 걸리는 것들** |

## 한계 (알고 쓸 것)

- **Antigravity 토큰은 측정 불가.** 파일 로그를 남기지 않는다. Orca도 못 읽는다.
  비중 계산은 Claude·Codex 둘 사이에서만 정확하다.
- **쿼터 감지는 터미널 텍스트 매칭**이다. CLI가 문구를 바꾸면 깨진다. 커서 기준으로 읽어
  과거 배너 오탐은 막아뒀지만, 근본적으로 취약한 방식이다.
- 구현 중 쿼터가 나면 폴백 모델이 **같은 태스크를 처음부터** 다시 받는다.
  orchestration에 부분 완료를 표현할 방법이 없다.
- 전체 사이클을 실전에서 완주 검증한 적은 아직 없다.
