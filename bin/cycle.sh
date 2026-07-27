#!/usr/bin/env bash
# 설계 → 반박 → 재반론 → 구현 → 검증(판정) 사이클을 한 번에 실행하고
# 끝나면 토큰 소모 비중을 보고한다.
#
#   cycle.sh <워크트리경로> "<과제 설명>" [구현자]
#
#   구현자: auto(기본·쿼터 우선순위 자동 선택) | terra | codex | "임의 명령"
#
# 패널이 없으면 Claude(왼쪽)/Codex(오른쪽) 2분할을 자동으로 만든다.
# 설계 수용은 기본 자동. 최종 판정은 T5 검증 결과로 한다(실패 시 수정 루프).
#   GATE=1        → T3 뒤에 사람 수용 게이트를 다시 켠다
#   REPAIR_MAX=n  → 검증 실패 시 수정 재시도 횟수 (기본 2)
set -uo pipefail

WT="${1:?워크트리 경로를 지정하세요}"
SPEC="${2:?과제 설명을 지정하세요}"
IMPL="${3:-auto}"
WAIT_MS="${WAIT_MS:-1800000}"       # 한 번의 대기 30분, 타임아웃되면 다시 대기
GATE="${GATE:-0}"
REPAIR_MAX="${REPAIR_MAX:-2}"

# 구현 담당 우선순위. 앞에서부터 쿼터를 확인해 처음 통과하는 것을 쓴다.
#   1순위 agy gemini-3.6-flash-high   2순위 agy claude-sonnet-4-6(별도 쿼터)   3순위 codex luna-low
IMPL_CHAIN=(
  "agy --model gemini-3.6-flash-high"
  "agy --model claude-sonnet-4-6"
  "codex --model gpt-5.6-luna -c model_reasoning_effort=\"low\""
)
IMPL_NAMES=("agy gemini-3.6-flash-high" "agy claude-sonnet-4-6" "codex gpt-5.6-luna-low")
TERRA_CMD="${TERRA_CMD:-codex --model gpt-5.6-terra -c model_reasoning_effort=\"low\"}"
PROBE_FILE="${TMPDIR:-/tmp}/cycle-probe.$$"

jqid() { python3 -c "import sys,json;print(json.load(sys.stdin)['result']['task']['id'])"; }

panes() {
  orca terminal list --worktree "path:$WT" --json 2>/dev/null | python3 -c "
import sys,json
try: d=json.load(sys.stdin)['result']
except Exception: sys.exit()
def w(n,p=''):
    if n.get('type')=='terminal': print(p, n['handle'])
    elif n.get('type')=='pane-split':
        c='LR' if n['direction']=='vertical' else 'TB'
        w(n['first'],p+c[0]); w(n['second'],p+c[1])
for vl in d.get('visualLayouts',[]):
    for t in vl['root'].get('tabs',[]): w(t['panes'])
"
}

new_pane() {  # $1=명령  [$2=분할 기준 핸들]
  if [ $# -ge 2 ]; then
    H=$(orca terminal split --terminal "$2" --direction vertical --command "$1" --json \
        | grep '"handle"' | head -1 | sed 's/.*: "//;s/",*//')
  else
    H=$(orca terminal create --worktree "path:$WT" --title "Agents" --command "$1" --json \
        | grep '"handle"' | head -1 | sed 's/.*: "//;s/",*//')
  fi
  orca terminal wait --terminal "$H" --for tui-idle --timeout-ms 90000 >/dev/null 2>&1
  echo "$H"
}

# --- 패널 확보: 없으면 새 프로젝트라도 여기서 만든다 -------------------------
OPUS=$(panes | awk '$1=="L"{print $2}' | head -1)
SOL=$(panes  | awk '$1=="R"{print $2}' | head -1)
if [ -z "$OPUS" ] || [ -z "$SOL" ]; then
  echo "2분할 패널이 없어 새로 만듭니다…"
  OPUS=$(new_pane "claude")
  SOL=$(new_pane "codex" "$OPUS")
fi
echo "설계자(sol)=$SOL  반박자(opus)=$OPUS"

SPAWNED=""
BUILDER=""

QUOTA_RE="quota reached|quota exceeded|rate limit|usage limit|upgrade your subscription"

cursor_now() {  # 현재 출력 끝 위치. 이후 새로 나온 줄만 보기 위한 기준점.
  orca terminal read --terminal "$1" --limit 1 2>/dev/null \
    | sed -n 's/^latest cursor: *//p' | head -1
}

# 스크롤백에 남아 있는 과거 쿼터 배너를 현재 상태로 오인하지 않도록,
# 반드시 기준 커서 이후에 새로 출력된 내용만 검사한다.
quota_hit() {   # $1=핸들  $2=기준 커서(생략 시 최근 40줄)
  if [ -n "${2:-}" ]; then
    orca terminal read --terminal "$1" --cursor "$2" --limit 200 2>/dev/null \
      | grep -qiE "$QUOTA_RE"
  else
    orca terminal read --terminal "$1" --limit 40 2>/dev/null | grep -qiE "$QUOTA_RE"
  fi
}

# 쿼터 소진은 기동 시점이 아니라 "실제로 무언가를 처리할 때" 드러난다.
# 그래서 우선순위대로 띄워 짧은 프롬프트를 던져보고, 통과하는 첫 후보를 구현자로 확정한다.
# 이 탐색은 T1 설계가 도는 동안 백그라운드로 진행되므로 T4 에서 기다릴 필요가 없다.
probe_chain() {
  local i H C
  for i in "${!IMPL_CHAIN[@]}"; do
    H=$(new_pane "${IMPL_CHAIN[$i]}")
    [ -z "$H" ] && continue
    C=$(cursor_now "$H")
    orca terminal send --terminal "$H" --text "준비되었으면 OK 한 단어만 답하라." --enter >/dev/null 2>&1
    orca terminal wait --terminal "$H" --for tui-idle --timeout-ms 60000 >/dev/null 2>&1
    if quota_hit "$H" "$C"; then
      orca terminal close --terminal "$H" --tab >/dev/null 2>&1
      continue
    fi
    printf '%s\t%s\n' "$H" "${IMPL_NAMES[$i]}" > "$PROBE_FILE"
    return 0
  done
  printf '\t사용 가능한 구현자 없음\n' > "$PROBE_FILE"
}

pick_builder() {
  case "$IMPL" in
    codex) BUILDER="$SOL"; echo "구현자=codex(sol 패널 재사용)"; return ;;
    terra) SPAWNED=$(new_pane "$TERRA_CMD"); BUILDER="$SPAWNED"; echo "구현자=terra-low"; return ;;
    auto)  ;;
    *)     SPAWNED=$(new_pane "$IMPL"); BUILDER="$SPAWNED"; echo "구현자=$IMPL"; return ;;
  esac
  wait "$PROBE_PID" 2>/dev/null       # 설계 단계 동안 이미 끝나 있는 게 정상
  BUILDER=$(cut -f1 "$PROBE_FILE" 2>/dev/null)
  local NAME; NAME=$(cut -f2 "$PROBE_FILE" 2>/dev/null)
  rm -f "$PROBE_FILE"
  if [ -z "$BUILDER" ]; then
    echo "✖ 모든 후보가 쿼터에 걸렸습니다: $NAME"; token_report.py report; exit 3
  fi
  SPAWNED="$BUILDER"
  echo "구현자=$NAME (쿼터 사전 탐색으로 확정)"
}

# 구현 단계 전용 실행기: 대기 중에 쿼터 소진이 감지되면 구현자를 교체하고 재배정한다.
run_impl() {   # $1=task_id  $2=단계 이름
  local BC; BC=$(cursor_now "$BUILDER")
  orca orchestration dispatch --task "$1" --to "$BUILDER" --inject --json >/dev/null
  echo "▶ $2 진행 중… (구현자 $BUILDER)"
  FELL_BACK=0
  while :; do
    R=$(orca orchestration check --wait \
          --types worker_done,escalation --timeout-ms 120000 --json 2>/dev/null)
    if echo "$R" | grep -q '"escalation"'; then
      echo "✖ $2 에스컬레이션 — 사람 판단 필요"; echo "$R"; exit 2
    fi
    if echo "$R" | grep -q '"worker_done"'; then
      LAST_BODY="$R"; echo "✔ $2 완료"; break
    fi
    if [ "$FELL_BACK" -eq 0 ] && [ -n "$SPAWNED" ] && quota_hit "$SPAWNED" "$BC"; then
      echo "⚠ 구현자 쿼터 도달 — gpt-5.6-luna-low 로 교체 후 재배정합니다."
      orca terminal close --terminal "$SPAWNED" --tab >/dev/null 2>&1
      SPAWNED=$(new_pane "${IMPL_CHAIN[2]}"); BUILDER="$SPAWNED"; FELL_BACK=1
      orca orchestration dispatch --task "$1" --to "$BUILDER" --inject --json >/dev/null
      echo "  → luna-low 로 재배정 완료"
    fi
  done
}

token_report.py snap
LAST_BODY=""

run() {   # $1=task_id  $2=대상 핸들  $3=단계 이름
  orca orchestration dispatch --task "$1" --to "$2" --inject --json >/dev/null
  echo "▶ $3 진행 중…"
  while :; do
    R=$(orca orchestration check --wait \
          --types worker_done,escalation --timeout-ms "$WAIT_MS" --json 2>/dev/null)
    if echo "$R" | grep -q '"escalation"'; then
      echo "✖ $3 에스컬레이션 — 사람 판단 필요"; echo "$R"; exit 2
    fi
    if echo "$R" | grep -q '"worker_done"'; then
      LAST_BODY="$R"; echo "✔ $3 완료"; break
    fi
    echo "  … 대기 계속 (타임아웃은 실패가 아님)"
  done
}

mk() { orca orchestration task-create --json "$@" | jqid; }

T1=$(mk --spec "[설계] 다음 과제의 설계안을 작성하라: $SPEC
대안을 2개 이상 제시하고 각각의 트레이드오프와 실패 모드를 명시하라. 코드는 아직 쓰지 마라.")
orca orchestration dispatch --task "$T1" --to "$SOL" --inject --json >/dev/null

# 설계가 도는 동안 구현자 쿼터를 병렬로 탐색한다 (T4 에서 대기하지 않기 위함)
PROBE_PID=""
if [ "$IMPL" = "auto" ]; then
  echo "⋯ 설계와 병행해 구현자 쿼터 탐색 시작"
  probe_chain & PROBE_PID=$!
fi

echo "▶ T1 설계초안(sol) 진행 중…"
while :; do
  R=$(orca orchestration check --wait --types worker_done,escalation \
        --timeout-ms "$WAIT_MS" --json 2>/dev/null)
  echo "$R" | grep -q '"escalation"' && { echo "✖ T1 에스컬레이션"; echo "$R"; exit 2; }
  echo "$R" | grep -q '"worker_done"' && { LAST_BODY="$R"; echo "✔ T1 완료"; break; }
done

T2=$(mk --deps "[\"$T1\"]" --spec "[반박] 방금 나온 설계안을 적대적으로 검토하라. 동의는 금지한다.
깨지는 구체적 입력·상태·순서를 제시하고, 근거 없는 가정을 지목하라.")
run "$T2" "$OPUS" "T2 반박(opus)"

T3=$(mk --deps "[\"$T2\"]" --spec "[재반론] 반박 항목마다 수용/기각을 명시하고 이유를 대라.
그 결과로 설계를 개정하고, 개정된 최종 설계를 확정 형태로 다시 적어라.")
run "$T3" "$SOL" "T3 재반론·개정(sol)"

if [ "$GATE" = "1" ]; then
  read -r -p "설계를 수용할까? (수용/중단) : " ANS
  case "$ANS" in 수용|y|yes) : ;; *) token_report.py report; exit 0 ;; esac
else
  echo "→ 설계 자동 수용 (판정은 T5 검증에서)"
fi

pick_builder

T4=$(mk --deps "[\"$T3\"]" --spec "[구현] 확정된 설계 그대로 구현만 하라. 설계 재논의 금지.
판단이 필요하면 스스로 정하지 말고 escalation 으로 물어라.")
run_impl "$T4" "T4 구현"

# --- T5 검증이 최종 판정자. 실패하면 수정 루프를 돈다 -------------------------
VERIFY_SPEC="[검증·판정] 구현을 검증하라. 설계와의 일치뿐 아니라 과제를 실제로 해결했는지도 보라.
불일치·누락·미검증 항목을 나열하라.
마지막 줄에 반드시 'VERDICT: PASS' 또는 'VERDICT: FAIL' 을 단독으로 적어라."
ROUND=0
while :; do
  T5=$(mk --deps "[\"$T4\"]" --spec "$VERIFY_SPEC")
  run "$T5" "$OPUS" "T5 검증·판정(opus) R$ROUND"
  if echo "$LAST_BODY" | grep -q "VERDICT: *PASS"; then
    echo "✅ 검증 통과"; break
  fi
  ROUND=$((ROUND+1))
  if [ "$ROUND" -gt "$REPAIR_MAX" ]; then
    echo "⚠ 수정 $REPAIR_MAX 회 후에도 미통과 — 사람 판단이 필요합니다."; break
  fi
  echo "↻ 검증 실패 — 수정 $ROUND 회차"
  T4=$(mk --deps "[\"$T5\"]" --spec "[수정] 직전 검증이 지적한 항목만 고쳐라. 범위를 넓히지 마라.")
  run_impl "$T4" "T4' 수정 R$ROUND"
done

echo
token_report.py report
[ -n "$SPAWNED" ] && orca terminal close --terminal "$SPAWNED" --tab >/dev/null 2>&1
echo "사이클 종료."
