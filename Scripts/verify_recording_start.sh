#!/bin/bash
# [INPUT]: 依赖已构建的 build/Sakura-Cap.app 与系统的屏幕录制授权。
# [OUTPUT]: 录 6 秒并断言视频第一帧不是空白黑帧。
# [POS]: 录制首帧回归脚本；需要 TCC 授权，因此不进 CI。
# [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
APP="${1:-$ROOT/build/Sakura-Cap.app}"
RECORD_SECONDS="${2:-6}"
WARMUP_SECONDS="${3:-3}"

if [ ! -x "$APP/Contents/MacOS/SakuraCap" ]; then
    echo "缺少已构建的应用：$APP（先运行 ./build.sh）" >&2
    exit 1
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/sakura-record-probe.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
LOG="$WORK/probe.log"

# 探针必须走 LaunchServices（open）启动：裸二进制没有 Info.plist，TCC 身份不成立。
open -W -n -a "$APP" --stdout "$LOG" --stderr "$WORK/probe.err" \
    --args --record-probe "$WORK" "$RECORD_SECONDS" "$WARMUP_SECONDS"

if grep -q 'PROBE 需要屏幕录制权限\|PROBE 仍未授权' "$LOG" 2>/dev/null; then
    echo "没有屏幕录制权限：请到 系统设置 → 隐私与安全性 → 屏幕录制 授权 $APP" >&2
    cat "$LOG" >&2
    exit 1
fi

FIRST="$(grep -m1 'PROBE FRAME' "$LOG" || true)"
if [ -z "$FIRST" ]; then
    echo "探针没有产出帧数据：" >&2
    cat "$LOG" >&2
    exit 1
fi

BLACK="$(printf '%s' "$FIRST" | sed -nE 's/.*black= *([0-9.]+)%.*/\1/p')"
echo "首帧：$FIRST"
if [ -z "$BLACK" ]; then
    echo "无法从探针输出解析首帧黑色占比" >&2
    exit 1
fi

awk -v b="$BLACK" 'BEGIN {
    if (b + 0 >= 99.5) { printf "首帧仍然几乎是纯黑（%.1f%%）：开头黑屏回归\n", b; exit 1 }
    exit 0
}'

echo "通过：视频第一帧是真实画面"
