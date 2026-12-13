#!/bin/bash
# [INPUT]: 依赖已构建的 build/Sakura-Cap.app。
# [OUTPUT]: 断言录制 HUD 在 ready/准备/倒计时/录制/保存中 各状态下都居中。
# [POS]: 不依赖屏幕录制授权的界面回归，CI 可跑。
# [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
set -euo pipefail

APP="${1:-build/Sakura-Cap.app}"
if [ ! -x "$APP/Contents/MacOS/SakuraCap" ]; then
    echo "缺少已构建的应用：$APP（先运行 ./build.sh）" >&2
    exit 1
fi

OUT="$(mktemp "${TMPDIR:-/tmp}/sakura-hud-probe.XXXXXX")"
trap 'rm -f "$OUT"' EXIT

"$APP/Contents/MacOS/SakuraCap" --hud-probe > "$OUT" 2>&1 || true
cat "$OUT"

if grep -q '偏移' "$OUT"; then
    echo "HUD 居中回归：存在偏移的状态" >&2
    exit 1
fi
if ! grep -q '通过' "$OUT"; then
    echo "HUD 居中回归：没有拿到测量结果" >&2
    exit 1
fi
echo "通过：HUD 在所有状态下居中"
