#!/usr/bin/env python3
"""에이전트별 토큰 사용량 보고.

  token_report.py since 30     최근 30분간의 소모를 에이전트별 비중으로 (기준점 불필요)
  token_report.py snap         기준점 기록
  token_report.py report       기준점 이후 증가분

`since` 는 미리 기준점을 잡아두지 않아도 되므로, 어떤 작업이든 끝난 뒤 바로 쓸 수 있다.
"""
import json, glob, os, sys, time, datetime as dt

STATE = os.path.expanduser("~/.orca-token-baseline.json")
CLAUDE_GLOB = os.path.expanduser("~/.claude/projects/*/*.jsonl")
CODEX_GLOB = os.path.expanduser("~/.codex/sessions/*/*/*/rollout-*.jsonl")
EMPTY = {"input": 0, "output": 0, "cache_read": 0, "cache_write": 0}


def _ts(v):
    """ISO 문자열을 epoch 초로. 실패하면 None."""
    if not isinstance(v, str):
        return None
    try:
        return dt.datetime.fromisoformat(v.replace("Z", "+00:00")).timestamp()
    except ValueError:
        return None


def claude_totals(after=None):
    t = dict(EMPTY)
    for f in glob.glob(CLAUDE_GLOB):
        if after and os.path.getmtime(f) < after:
            continue
        for line in open(f, errors="ignore"):
            try:
                d = json.loads(line)
            except Exception:
                continue
            if after is not None:
                ts = _ts(d.get("timestamp"))
                if ts is None or ts < after:
                    continue
            u = (d.get("message") or {}).get("usage")
            if not isinstance(u, dict):
                continue
            t["input"] += u.get("input_tokens", 0)
            t["output"] += u.get("output_tokens", 0)
            t["cache_read"] += u.get("cache_read_input_tokens", 0)
            t["cache_write"] += u.get("cache_creation_input_tokens", 0)
    return t


def codex_totals(after=None):
    """after 가 있으면 구간 내 turn 별 last_token_usage 를 합산하고,
    없으면 세션별 total_token_usage 를 합산한다."""
    t = dict(EMPTY)
    for f in glob.glob(CODEX_GLOB):
        if after and os.path.getmtime(f) < after:
            continue
        last_total = None
        for line in open(f, errors="ignore"):
            try:
                d = json.loads(line)
            except Exception:
                continue
            p = d.get("payload") or {}
            if p.get("type") != "token_count":
                continue
            info = p.get("info") or {}
            if after is None:
                last_total = info.get("total_token_usage")
                continue
            ts = _ts(d.get("timestamp"))
            if ts is None or ts < after:
                continue
            u = info.get("last_token_usage") or {}
            t["input"] += u.get("input_tokens", 0) - u.get("cached_input_tokens", 0)
            t["output"] += u.get("output_tokens", 0)
            t["cache_read"] += u.get("cached_input_tokens", 0)
            t["cache_write"] += u.get("cache_write_input_tokens", 0)
        if after is None and last_total:
            t["input"] += last_total.get("input_tokens", 0) - last_total.get("cached_input_tokens", 0)
            t["output"] += last_total.get("output_tokens", 0)
            t["cache_read"] += last_total.get("cached_input_tokens", 0)
            t["cache_write"] += last_total.get("cache_write_input_tokens", 0)
    return t


def billable(t):
    """캐시 읽기를 뺀 실질 소모량 — 제공자 간 비교는 이 값으로."""
    return t["input"] + t["output"] + t["cache_write"]


def show(delta, label):
    grand = sum(billable(d) for d in delta.values())
    print(f"\n=== 토큰 보고 · {label} ===")
    print(f"{'에이전트':<10}{'실질소모':>12}{'비중':>8}   (출력 / 입력 / 캐시읽기)")
    for agent, d in delta.items():
        b = billable(d)
        pct = (b / grand * 100) if grand else 0
        print(f"{agent:<10}{b:>12,}{pct:>7.1f}%   "
              f"{d['output']:,} / {d['input']:,} / {d['cache_read']:,}")
    print(f"{'합계':<10}{grand:>12,}{100.0:>7.1f}%")
    print("\nagy(Antigravity): 토큰 로그를 파일로 남기지 않아 측정 불가 — CLI 화면에서 확인")


def main():
    mode = sys.argv[1] if len(sys.argv) > 1 else "report"

    if mode == "since":
        mins = float(sys.argv[2]) if len(sys.argv) > 2 else 30
        after = time.time() - mins * 60
        show({"claude": claude_totals(after), "codex": codex_totals(after)},
             f"최근 {mins:g}분")
        return

    now = {"claude": claude_totals(), "codex": codex_totals(), "at": time.time()}

    if mode == "snap":
        json.dump(now, open(STATE, "w"))
        print(f"기준점 기록됨 · {time.strftime('%H:%M:%S')}")
        return

    if not os.path.exists(STATE):
        print("기준점이 없습니다. 'token_report.py snap' 또는 'since <분>' 을 쓰세요.")
        return
    base = json.load(open(STATE))
    delta = {a: {k: now[a][k] - base.get(a, {}).get(k, 0) for k in now[a]}
             for a in ("claude", "codex")}
    show(delta, f"{(now['at'] - base['at']) / 60:.1f}분 경과")


if __name__ == "__main__":
    main()
