#!/bin/bash
# [INPUT]: 依赖已构建的 build/Sakura-Cap.app 与当前登录会话的 TCC。
# [OUTPUT]: 退出运行实例、只保留一份构建产物、重置本应用的系统授权并重新注册。
# [POS]: 本地验证前的环境重置入口；ad-hoc 签名每次重编译都会让授权失效，必须先跑它。
# [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
APP="$ROOT/build/Sakura-Cap.app"
BUNDLE_ID="com.sakura.sakuracap"

echo "==> 退出正在运行的 Sakura-Cap"
osascript -e 'quit app "Sakura-Cap"' >/dev/null 2>&1 || true
sleep 1
pkill -f "Sakura-Cap.app/Contents/MacOS/SakuraCap" >/dev/null 2>&1 || true
sleep 1

echo "==> 清理构建目录，只保留一份 app"
rm -rf "$ROOT/build/AppIcon.iconset" "$ROOT/build/.DS_Store"
find "$ROOT/build" -maxdepth 1 -name '*.app' ! -name 'Sakura-Cap.app' -exec rm -rf {} + 2>/dev/null || true

if [ ! -x "$APP/Contents/MacOS/SakuraCap" ]; then
    echo "缺少已构建的应用：$APP（先运行 ./build.sh）" >&2
    exit 1
fi

echo "==> 重新注册到 LaunchServices"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP"

echo "==> 重置系统授权"
for svc in ScreenCapture ListenEvent Microphone Camera Accessibility AppleEvents; do
    printf '  %-14s ' "$svc"
    tccutil reset "$svc" "$BUNDLE_ID" 2>&1 || true
done

echo
echo "==> 当前状态"
echo "  app 副本：$(find "$ROOT" -maxdepth 4 -name '*.app' -not -path '*/.build/*' | wc -l | tr -d ' ') 份 → $APP"
echo "  运行实例：$(pgrep -f 'Sakura-Cap.app/Contents/MacOS/SakuraCap' | wc -l | tr -d ' ') 个"
echo
echo "下一步：系统设置 → 隐私与安全性 → 屏幕录制 → + → $APP → 打开开关"
