#!/usr/bin/env bash
# orcastration 설치 — 새 환경에서 한 번만 실행하면 된다. 여러 번 실행해도 안전하다.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
BIN="$HOME/.local/bin"
RC="${ZDOTDIR:-$HOME}/.zshrc"
MARK="# --- orcastration ---"

mkdir -p "$BIN"
for f in "$ROOT"/bin/*; do
  ln -sf "$f" "$BIN/$(basename "$f")"
  echo "링크: $BIN/$(basename "$f") → $f"
done

if grep -q "$MARK" "$RC" 2>/dev/null; then
  echo "설정: 이미 $RC 에 있음 (건너뜀)"
else
  cat >> "$RC" <<'EOF'

# --- orcastration ---
export PATH="$HOME/.local/bin:$PATH"

# Orca 패널은 CLAUDE_CODE_CHILD_SESSION 을 상속해 전사 저장이 꺼진다.
# 토큰 집계가 전사 파일에 의존하므로 강제로 켠다. (docs/orca-gotchas.md §3)
export CLAUDE_CODE_FORCE_SESSION_PERSISTENCE=1

# 모든 패널을 승인 없이 실행. 필요 없으면 이 함수를 지울 것.
claude() { command claude --dangerously-skip-permissions "$@"; }
agy()    { command agy --model gemini-3.6-flash-high --dangerously-skip-permissions "$@"; }
# codex 는 ~/.codex/config.toml 의 approval_policy 로 별도 설정한다.
# --- /orcastration ---
EOF
  echo "설정: $RC 에 추가함"
fi

echo
echo "완료. 새 셸을 열거나 'source $RC' 후 사용하세요."
echo "  cycle.sh <워크트리경로> \"<과제>\""
echo "  token_report.py since 30"
echo
command -v orca >/dev/null || echo "⚠ orca CLI 가 PATH 에 없습니다. Orca 앱 설치 후 다시 확인하세요."
