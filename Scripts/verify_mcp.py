#!/usr/bin/env python3
"""MCP stdio 服务回归：不需要屏幕录制权限，也不需要应用在运行。

运行: python3 Scripts/verify_mcp.py [SakuraCap 可执行文件路径]
"""
import json
import os
import pathlib
import subprocess
import sys
import tempfile

root = pathlib.Path(__file__).resolve().parent.parent
binary = pathlib.Path(sys.argv[1]) if len(sys.argv) > 1 else root / "build/Sakura-Cap.app/Contents/MacOS/SakuraCap"

failures = []


def check(condition, message):
    print(("✅ " if condition else "❌ ") + message)
    if not condition:
        failures.append(message)


# 版本号模式
version = subprocess.run([str(binary), "--mcp", "--version"], capture_output=True, text=True, timeout=30)
check(version.returncode == 0 and "sakura-cap-mcp" in version.stdout, "--mcp --version 输出版本：" + version.stdout.strip())

# 把 socket 指到不存在的目录，验证 app 未开启时的降级行为
env = dict(os.environ)
env["SAKURACAP_MCP_SOCKET"] = os.path.join(tempfile.gettempdir(), "sakuracap-mcp-missing", "screen.sock")

messages = [
    {"jsonrpc": "2.0", "id": 1, "method": "initialize",
     "params": {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "verify", "version": "1"}}},
    {"jsonrpc": "2.0", "method": "notifications/initialized"},
    {"jsonrpc": "2.0", "id": 2, "method": "ping", "params": {}},
    {"jsonrpc": "2.0", "id": 3, "method": "tools/list", "params": {}},
    {"jsonrpc": "2.0", "id": 4, "method": "tools/call",
     "params": {"name": "list_capture_targets", "arguments": {}}},
    {"jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": {"name": "no_such_tool", "arguments": {}}},
    {"jsonrpc": "2.0", "id": 6, "method": "unknown/method"},
]
payload = "\n".join(json.dumps(m) for m in messages) + "\n"
proc = subprocess.run([str(binary), "--mcp"], input=payload, capture_output=True, text=True, env=env, timeout=60)

responses = {}
invalid_lines = 0
for line in proc.stdout.splitlines():
    try:
        obj = json.loads(line)
        responses[obj.get("id")] = obj
    except json.JSONDecodeError:
        invalid_lines += 1

check(invalid_lines == 0, "stdout 每行都是合法 JSON-RPC")
check(set(responses.keys()) == {1, 2, 3, 4, 5, 6}, f"7 条消息回 6 条（通知不回复）：{sorted(responses.keys())}")

init = responses.get(1, {}).get("result", {})
check(init.get("protocolVersion") == "2025-06-18", "initialize 协商协议版本")
check(init.get("serverInfo", {}).get("name") == "sakura-cap", "initialize 返回 serverInfo")
check(init.get("capabilities", {}).get("tools") is not None, "initialize 声明 tools 能力")

check(responses.get(2, {}).get("result") == {}, "ping 返回空对象")

tools = responses.get(3, {}).get("result", {}).get("tools", [])
names = [tool.get("name") for tool in tools]
check(len(tools) == 17, f"tools/list 返回 17 个工具（实际 {len(tools)}）")
check("list_capture_targets" in names and "render_video" in names, "工具清单包含截图与剪辑入口")
check(all(tool.get("inputSchema", {}).get("type") == "object" for tool in tools), "每个工具都有 object 类型的 inputSchema")

call = responses.get(4, {}).get("result", {})
check(call.get("isError") is True, "应用未开启时调用工具返回 isError")
text = "".join(part.get("text", "") for part in call.get("content", []) if part.get("type") == "text")
check("app_unavailable" in text, "应用不可用时给出 app_unavailable 提示")

check(responses.get(5, {}).get("error", {}).get("code") == -32602, "未知工具返回 -32602")
check(responses.get(6, {}).get("error", {}).get("code") == -32601, "未知方法返回 -32601")

if failures:
    print(f"\n{len(failures)} 项失败")
    sys.exit(1)
print("\n全部通过")
