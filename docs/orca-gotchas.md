# Orca 함정 모음 (2026-07-28 실측)

문서를 믿고 짰다가 틀렸거나, 알아내는 데 오래 걸린 것들. 새 환경에서 다시 헤매지 않기 위한 기록.

## 1. `--direction` 의미가 공식 문서와 반대다

`orca skills get orca-cli` 는 이렇게 적고 있다 —
*"`--direction horizontal` splits left/right. `--direction vertical` splits top/bottom."*

**실제 동작은 정반대다.** `direction`은 배치 방향이 아니라 **분할선의 방향**을 가리킨다.

| 인자 | 실제 결과 |
|---|---|
| `vertical` | 세로 분할선 → **좌우** 배치 |
| `horizontal` | 가로 분할선 → **상하** 배치 |

확인법: `orca terminal list --json` 의 `visualLayouts` 트리를 실제 화면과 대조하면 된다.
문서대로 짜면 2×2 격자에서 열이 뒤바뀐다.

2×2를 만드는 올바른 순서:

```bash
A=$(orca terminal create --worktree path:<경로> --command "claude" --json | ...)
B=$(orca terminal split --terminal $A --direction vertical   --command "codex")  # 좌우로 가름
orca terminal split --terminal $A --direction horizontal --command "agy"        # 왼쪽을 상하로
orca terminal split --terminal $B --direction horizontal --command "agy"        # 오른쪽을 상하로
```

## 2. `terminal rename` 은 패널이 아니라 **탭 전체** 이름을 바꾼다

한 패널만 이름 붙이려다 같은 탭의 4개 패널이 전부 같은 이름표를 달게 된다.
패널별 라벨은 Orca가 실행 중인 CLI를 감지해 자동으로 붙이므로 손대지 않는 편이 낫다.

## 3. Orca가 띄운 Claude 패널은 전사 저장이 꺼진다

Orca 패널은 `CLAUDE_CODE_CHILD_SESSION=1` 을 상속받아 `~/.claude/projects/<...>/<세션>.jsonl` 을
**만들지 않는다.** 화면에 `Transcript saving is off — inherited CLAUDE_CODE_CHILD_SESSION marker` 경고가 뜬다.

영향: (a) 토큰 사용량 집계가 불가능해진다 — 전사 파일이 유일한 데이터원이다.
(b) 다른 에이전트가 대화 내용을 파일로 읽는 것도 불가능하다(읽을 파일 자체가 없음).

해결: `export CLAUDE_CODE_FORCE_SESSION_PERSISTENCE=1`.
Orca 패널은 대화형 셸이라 `~/.zshrc` 에 넣으면 자동 상속된다.

## 4. 쿼터 소진은 **기동 시점에 드러나지 않는다**

CLI를 띄운 직후에는 평범한 배너만 나온다. 쿼터 오류는 **실제로 프롬프트를 처리하려 할 때** 나타난다.
따라서 "띄워보고 정상이면 쓴다"는 방식의 사전 판정은 항상 통과로 나와 무의미하다.

대응: 짧은 프롬프트를 실제로 던져보고 응답을 확인한다.
`bin/cycle.sh` 의 `probe_chain()` 이 이 방식이며, 설계 단계와 병렬로 돌려 대기 시간을 없앤다.

## 5. 스크롤백에 남은 과거 쿼터 배너를 현재 상태로 오인하기 쉽다

터미널 최근 N줄을 읽어 매칭하면, 몇 시간 전 배너가 그대로 남아 오탐이 난다.
Orca 업스트림 PR [#8132](https://github.com/stablyai/orca/pull/8132) 도 외부 크론 방식의 문제로
"stale banner matches"를 지목한다.

대응: 프롬프트를 보내기 **직전 커서 위치**를 기록하고 그 이후 새 출력만 검사한다.

```bash
orca terminal read --terminal <h> --limit 1 | sed -n 's/^latest cursor: *//p'   # 기준점
orca terminal read --terminal <h> --cursor <기준점> --limit 200 | grep -i "quota reached"
```

## 6. Antigravity(agy) 토큰은 어디서도 읽을 수 없다

저장소(`~/Library/Application Support/Antigravity`)는 Electron 캐시·쿠키뿐이고 토큰 로그가 없다.
Orca에도 Antigravity 세션 스캐너가 있지만 `token|usage|cost` 로 grep하면 0건 — 세션 제목만 파싱한다.

또한 Orca의 Antigravity 쿼터 미터 자체가 깨져 있다. 이슈
[#9122](https://github.com/stablyai/orca/issues/9122) 에서 사용자들이 앱 번들을 뜯어 확인한 코드가
`const antigravity = { ...gemini, provider: "antigravity" }` — **Gemini 설정 복사본**이다.
`"Individual quota reached"` 문자열은 Orca 저장소 어디에도 없어 파싱조차 되지 않는다.

## 7. Orca에는 모델 폴백이 없다 (2026-07-28 기준)

소스에서 `autoSwitch|fallbackModel|failover|autoResume` 를 grep하면 쿼터 관련 모듈에서 0건.
공식 문서의 hot-swap도 수동이며 *새* 세션부터 적용된다.

관련 미병합 PR·이슈:

| 항목 | 내용 |
|---|---|
| [#8133](https://github.com/stablyai/orca/issues/8133) | 에이전트가 쿼터로 멈춰도 감지 못 함. 쿼터 정지가 "권한 승인 대기"로 오분류됨 |
| [#5778](https://github.com/stablyai/orca/pull/5778) | 쿼터 시 다른 **계정**으로 자동 전환 (미병합) |
| [#8132](https://github.com/stablyai/orca/pull/8132) | 쿼터 자동 재개 (미병합) |
| [#9616](https://github.com/stablyai/orca/issues/9616) | `Retry-After` 무시하고 재시도해 **스스로 429 루프**를 만듦 |
| [#9705](https://github.com/stablyai/orca/issues/9705) | 브랜치명 생성기가 한 시간에 348 세션을 만들며 한도를 두드림 |

커뮤니티 논의는 전부 **같은 제공자 안에서 계정만 바꾸는** 것이고, 모델 간 라우팅은 아무도 안 만든다.
#8133 의 한 댓글: *"이건 하네스 쪽에서 할 일이라고 본다."* — 이 리포가 그 하네스다.

## 8. 토큰 데이터가 실제로 있는 곳

| 에이전트 | 위치 | 형태 |
|---|---|---|
| Claude Code | `~/.claude/projects/*/*.jsonl` | 메시지마다 `message.usage` (3번 설정 필요) |
| Codex | `~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl` | `token_count` 이벤트의 `total_token_usage` / `last_token_usage` |
| Antigravity | 없음 | 6번 참조 |

Orca 자체도 `orca automations runs --json` 으로 토큰·비용을 노출하지만
**자동화 실행 건에 한하고**(claude·codex만, 완료된 실행만) 대화형 터미널에는 적용되지 않는다.
rate-limit 데이터는 Electron IPC 뒤에만 있어 CLI로 읽을 수 없다(`orca usage` 같은 명령 없음).

## 9. 기타

- `orca terminal create` 는 리포 기본 터미널 설정에 따라 **빈 셸 탭을 함께** 만들 수 있다.
  `terminal list` 로 확인 후 미사용 셸만 닫을 것.
- 탭 그룹이 좌우로 나뉜 워크트리에서는 `terminal split` 이
  `Timed out waiting for split pane handle` 로 실패한다. 패널 분할과 탭 그룹은 다른 계층이다.
- `dispatch --inject` 는 Claude·Codex뿐 아니라 **Antigravity에도 동작한다**(`"injected": true` 확인).
