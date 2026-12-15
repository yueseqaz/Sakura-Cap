#!/usr/bin/env python3
"""图床回归：本地 mock HTTP 服务验证 MinIO(S3) 与阿里云 OSS 的上传请求和签名。

运行: python3 Scripts/verify_image_host.py [SakuraCap 可执行文件路径]
"""
import base64
import hashlib
import hmac
import http.server
import os
import pathlib
import re
import subprocess
import sys
import threading
import urllib.parse

root = pathlib.Path(__file__).resolve().parent.parent
binary = pathlib.Path(sys.argv[1]) if len(sys.argv) > 1 else root / "build/Sakura-Cap.app/Contents/MacOS/SakuraCap"

failures = []
requests = []
response_status = 200


def check(condition, message):
    print(("✅ " if condition else "❌ ") + message)
    if not condition:
        failures.append(message)


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass

    def do_PUT(self):
        length = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(length)
        requests.append({
            "method": "PUT",
            "path": self.path,
            "headers": {k.lower(): v for k, v in self.headers.items()},
            "body": body,
        })
        payload = b"ok" if response_status == 200 else b"mock-denied"
        self.send_response(response_status)
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
port = server.server_address[1]
thread = threading.Thread(target=server.serve_forever, daemon=True)
thread.start()


def run_probe(env):
    full_env = dict(os.environ)
    full_env.update(env)
    proc = subprocess.run(
        [str(binary), "--image-host-probe"],
        capture_output=True, text=True, env=full_env, timeout=30,
    )
    return proc


def hmac_sha256(key, message):
    return hmac.new(key, message.encode(), hashlib.sha256).digest()


KEY_RE = re.compile(r"sakura-cap/\d{4}-\d{2}-\d{2}/\d{2}\.\d{2}\.\d{2}-\d{5}\.png$")


def verify_s3_request(req, access_key, secret, region):
    headers = req["headers"]
    auth = headers.get("authorization", "")
    match = re.match(
        r"AWS4-HMAC-SHA256 Credential=([^/]+)/(\d{8})/([^/]+)/s3/aws4_request, "
        r"SignedHeaders=([^,]+), Signature=([0-9a-f]{64})$", auth
    )
    check(match is not None, "MinIO 请求带合法 SigV4 Authorization 头")
    if not match:
        return None
    ak, date_short, scope_region, signed_headers, signature = match.groups()
    check(ak == access_key, "MinIO AccessKey 正确")
    check(scope_region == region, f"MinIO Region 使用 {region}（实际 {scope_region}）")
    parsed = urllib.parse.urlsplit(req["path"])
    key = parsed.path[len("/test-bucket/"):] if parsed.path.startswith("/test-bucket/") else ""
    check(bool(KEY_RE.search(key)), f"MinIO 上传路径符合模板：{parsed.path}")
    payload_hash = headers.get("x-amz-content-sha256", "")
    check(payload_hash == hashlib.sha256(req["body"]).hexdigest(), "MinIO payload SHA-256 与请求体一致")
    check(headers.get("content-type") == "image/png", "MinIO Content-Type=image/png")
    canonical_headers = "".join(
        f"{name}:{headers.get(name, '').strip()}\n" for name in signed_headers.split(";")
    )
    canonical_request = (
        f"PUT\n{parsed.path}\n\n{canonical_headers}\n{signed_headers}\n{payload_hash}"
    )
    amz_date = headers.get("x-amz-date", "")
    scope = f"{date_short}/{scope_region}/s3/aws4_request"
    string_to_sign = (
        "AWS4-HMAC-SHA256\n" + amz_date + "\n" + scope + "\n" +
        hashlib.sha256(canonical_request.encode()).hexdigest()
    )
    k_date = hmac_sha256(("AWS4" + secret).encode(), date_short)
    k_region = hmac_sha256(k_date, scope_region)
    k_service = hmac_sha256(k_region, "s3")
    k_signing = hmac_sha256(k_service, "aws4_request")
    expected = hmac.new(k_signing, string_to_sign.encode(), hashlib.sha256).hexdigest()
    check(signature == expected, "MinIO SigV4 签名校验通过")
    return key


# 1) MinIO：默认 Region 应为 us-east-1，路径风格，返回公开前缀 + key
requests.clear()
prefix = f"http://cdn.local:9000/test-bucket"
proc = run_probe({
    "IH_PROVIDER": "minio",
    "IH_ENDPOINT": f"http://127.0.0.1:{port}",
    "IH_BUCKET": "test-bucket",
    "IH_ACCESS_KEY": "minioadmin",
    "IH_SECRET_KEY": "miniosecret",
    "IH_PUBLIC_PREFIX": prefix,
})
check(proc.returncode == 0, f"MinIO 探针上传成功：{proc.stdout.strip()} {proc.stderr.strip()}")
check(len(requests) == 1 and requests[0]["method"] == "PUT", "MinIO 发出一次 PUT 请求")
if requests:
    key = verify_s3_request(requests[0], "minioadmin", "miniosecret", "us-east-1")
    out_url = proc.stdout.strip().removeprefix("PROBE IMAGEHOST OK ").strip()
    check(key is not None and out_url == f"{prefix}/{key}", f"MinIO 返回链接正确：{out_url}")

# 2) OSS：虚拟主机风格 + 原生 V1 签名（无 STS）
requests.clear()
oss_prefix = "https://cdn.example.com"
proc = run_probe({
    "IH_PROVIDER": "oss",
    "IH_ENDPOINT": f"http://localhost:{port}",
    "IH_BUCKET": "test-bucket",
    "IH_ACCESS_KEY": "oss-ak",
    "IH_SECRET_KEY": "oss-secret",
    "IH_PUBLIC_PREFIX": oss_prefix,
})
check(proc.returncode == 0, f"OSS 探针上传成功：{proc.stdout.strip()} {proc.stderr.strip()}")
check(len(requests) == 1 and requests[0]["method"] == "PUT", "OSS 发出一次 PUT 请求")
if requests:
    req = requests[0]
    headers = req["headers"]
    host = headers.get("host", "")
    check(host.startswith(f"test-bucket.localhost:"), f"OSS 使用虚拟主机风格：{host}")
    key = req["path"].lstrip("/")
    check(bool(KEY_RE.search(key)), f"OSS 对象路径符合模板：{req['path']}")
    date = headers.get("date", "")
    auth = headers.get("authorization", "")
    check(auth.startswith("OSS oss-ak:"), "OSS Authorization 头格式正确")
    check(headers.get("content-type") == "image/png", "OSS Content-Type=image/png")
    check("x-oss-security-token" not in headers, "OSS 未填 STS 时不发送安全令牌头")
    canonical = f"/test-bucket/{key}"
    string_to_sign = f"PUT\n\nimage/png\n{date}\n{canonical}"
    expected = base64.b64encode(hmac.new(b"oss-secret", string_to_sign.encode(), hashlib.sha1).digest()).decode()
    check(auth == f"OSS oss-ak:{expected}", "OSS V1 签名校验通过")
    out_url = proc.stdout.strip().removeprefix("PROBE IMAGEHOST OK ").strip()
    check(out_url == f"{oss_prefix}/{key}", f"OSS 返回链接正确：{out_url}")

# 3) OSS + STS：安全令牌头参与签名
requests.clear()
proc = run_probe({
    "IH_PROVIDER": "oss",
    "IH_ENDPOINT": f"http://localhost:{port}",
    "IH_BUCKET": "test-bucket",
    "IH_ACCESS_KEY": "oss-ak",
    "IH_SECRET_KEY": "oss-secret",
    "IH_TOKEN": "sts-token-123",
    "IH_PUBLIC_PREFIX": "https://cdn.example.com",
})
check(proc.returncode == 0, "OSS STS 探针上传成功")
if requests:
    req = requests[0]
    headers = req["headers"]
    key = req["path"].lstrip("/")
    date = headers.get("date", "")
    auth = headers.get("authorization", "")
    check(headers.get("x-oss-security-token") == "sts-token-123", "OSS STS 发送 x-oss-security-token 头")
    string_to_sign = f"PUT\n\nimage/png\n{date}\nx-oss-security-token:sts-token-123\n/test-bucket/{key}"
    expected = base64.b64encode(hmac.new(b"oss-secret", string_to_sign.encode(), hashlib.sha1).digest()).decode()
    check(auth == f"OSS oss-ak:{expected}", "OSS STS 签名包含安全令牌")

# 4) 错误状态码透传
requests.clear()
response_status = 403
proc = run_probe({
    "IH_PROVIDER": "minio",
    "IH_ENDPOINT": f"http://127.0.0.1:{port}",
    "IH_BUCKET": "test-bucket",
    "IH_ACCESS_KEY": "minioadmin",
    "IH_SECRET_KEY": "miniosecret",
    "IH_PUBLIC_PREFIX": "http://cdn.local/test-bucket",
})
check(proc.returncode != 0 and "403" in proc.stdout, "服务端 403 时探针失败并报告状态码")
response_status = 200

server.shutdown()
print("全部通过" if not failures else f"{len(failures)} 项失败")
sys.exit(0 if not failures else 1)
