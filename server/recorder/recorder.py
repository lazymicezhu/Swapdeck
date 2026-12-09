#!/usr/bin/env python3
"""Swapdeck 额度记录器：每分钟读一次 sub2api 每个上游账号的 5 小时 / 7 天窗口，写成和 Mac 版
server-usage-history.jsonl 一样的行（读数和上一条一样就不写），再把记录交给切号。

和 sub2api 完全分开：只用一个只读的限定权限管理 key 调它的管理接口，不碰它的数据库、配置和容器。
只用 Python 标准库。

环境变量（都有默认值）：
  SUB2API_BASE   sub2api 地址，默认 http://127.0.0.1:8080
  KEY_FILE       只读管理 key 所在文件；默认取 systemd 凭据目录下的 sub2api-key
  SEED_FILE      第一次启动、还没有历史时拿来当起点的历史文件；默认取凭据目录下的 seed.jsonl（可以没有）
  DATA_DIR       历史放在哪；默认取 systemd 的 STATE_DIRECTORY
  LISTEN         接口监听地址，默认 127.0.0.1:8091
  INTERVAL       读数间隔秒数，默认 60

接口（经 Caddy 挂在 https://api.lazymicezhu.com/swapdeck/ 下）：
  GET /health                  不用登录：记录器是否在正常读数
  GET /history?since=<ISO 时间>  要带 sub2api 管理员的登录令牌（Authorization: Bearer …）：
                               since 之后的读数（不带 since 给最近 35 天），以及记录器的状态
"""

import hashlib
import json
import os
import re
import shutil
import sys
import threading
import time
import urllib.error
import urllib.request
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

CREDS = os.environ.get("CREDENTIALS_DIRECTORY", "")
BASE = os.environ.get("SUB2API_BASE", "http://127.0.0.1:8080").rstrip("/")
KEY_FILE = os.environ.get("KEY_FILE") or os.path.join(CREDS, "sub2api-key")
SEED_FILE = os.environ.get("SEED_FILE") or os.path.join(CREDS, "seed.jsonl")
DATA_DIR = os.environ.get("DATA_DIR") or os.environ.get("STATE_DIRECTORY") or "."
LISTEN = os.environ.get("LISTEN", "127.0.0.1:8091")
INTERVAL = float(os.environ.get("INTERVAL", "60"))

HISTORY = os.path.join(DATA_DIR, "server-usage-history.jsonl")
KEPT = timedelta(days=40)           # 内存里留多久，够切号要的 35 天
SERVED = timedelta(days=35)         # 不带 since 时给多久
AUTH_TTL = 300                      # 一个登录令牌验过之后信它多久（秒）


def log(*parts):
    print(*parts, file=sys.stderr, flush=True)


# MARK: 时间和数字，和切号的解析一致

_FRACTION = re.compile(r"(\.\d{1,6})\d*")


def parse_date(value):
    if not isinstance(value, str) or not value:
        return None
    text = value.strip().replace("Z", "+00:00")
    text = _FRACTION.sub(r"\1", text, count=1)
    try:
        d = datetime.fromisoformat(text)
    except ValueError:
        return None
    return d if d.tzinfo else d.replace(tzinfo=timezone.utc)


def iso(d):
    return d.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ") if d else None


def as_int(v):
    if isinstance(v, bool):
        return None
    if isinstance(v, int):
        return v
    if isinstance(v, float):
        return int(v)
    if isinstance(v, str):
        try:
            return int(v)
        except ValueError:
            return None
    return None


def as_num(v):
    if isinstance(v, bool):
        return None
    if isinstance(v, (int, float)):
        return float(v)
    if isinstance(v, str):
        try:
            return float(v)
        except ValueError:
            return None
    return None


def text(v):
    return v if isinstance(v, str) and v else None


# MARK: 读 sub2api

class Sub2APIError(Exception):
    pass


def call(path, key, body=None):
    request = urllib.request.Request(BASE + "/api/v1/" + path, method="POST" if body is not None else "GET",
                                     data=json.dumps(body).encode() if body is not None else None,
                                     headers={"x-api-key": key, "Accept": "application/json",
                                              "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            payload = json.load(response)
    except urllib.error.HTTPError as e:
        try:
            message = json.load(e).get("message")
        except Exception:
            message = None
        raise Sub2APIError(f"{path}: HTTP {e.code} {message or ''}".strip())
    except (urllib.error.URLError, TimeoutError, OSError) as e:
        raise Sub2APIError(f"{path}: 连不上 sub2api（{e}）")
    if not isinstance(payload, dict) or payload.get("code", 0) != 0:
        raise Sub2APIError(f"{path}: {payload.get('message') if isinstance(payload, dict) else '响应无法解析'}")
    return payload.get("data")


def window(value):
    if not isinstance(value, dict):
        return None
    stats = value.get("window_stats") if isinstance(value.get("window_stats"), dict) else {}
    return {"pct": as_num(value.get("utilization")) or 0, "reset": iso(parse_date(value.get("resets_at"))),
            "requests": as_int(stats.get("requests")) or 0, "tokens": as_int(stats.get("tokens")) or 0,
            "cost": as_num(stats.get("cost")) or 0}


def read_accounts(key):
    rows = []
    for page in range(1, 11):
        data = call(f"admin/accounts?page={page}&page_size=100", key) or {}
        items = data.get("items") if isinstance(data, dict) else data
        items = items if isinstance(items, list) else []
        rows += items
        if len(items) < 100:
            break
    accounts = [r for r in rows if as_int(r.get("id")) is not None]
    ids = [as_int(r["id"]) for r in accounts]
    if not ids:
        return []
    usage, today = {}, {}
    for start in range(0, len(ids), 100):
        chunk = ids[start:start + 100]
        usage.update((call("admin/accounts/usage/batch", key, {"account_ids": chunk}) or {}).get("usage") or {})
        today.update((call("admin/accounts/today-stats/batch", key, {"account_ids": chunk}) or {}).get("stats") or {})
    now = datetime.now(timezone.utc).replace(microsecond=0)
    records = []
    for row in accounts:
        account_id = as_int(row["id"])
        info = usage.get(str(account_id)) or {}
        five, seven = window(info.get("five_hour")), window(info.get("seven_day"))
        if five is None and seven is None:
            continue
        credentials = row.get("credentials") if isinstance(row.get("credentials"), dict) else {}
        record = {"time": iso(now), "id": account_id, "name": row.get("name") or f"#{account_id}",
                  "email": text(credentials.get("email")) or text(row.get("parent_email")),
                  "plan": text(credentials.get("plan_type")) or text(row.get("parent_plan_type")),
                  "status": row.get("status") or "", "fiveHour": five, "sevenDay": seven}
        stats = today.get(str(account_id))
        if isinstance(stats, dict):
            record["todayRequests"] = as_int(stats.get("requests"))
            record["todayCost"] = as_num(stats.get("cost"))
        records.append({k: v for k, v in record.items() if v is not None})
    return records


# MARK: 历史

def window_alike(a, b):
    if a is None or b is None:
        return a is None and b is None
    ra, rb = parse_date(a.get("reset")), parse_date(b.get("reset"))
    if ra and rb:
        reset_alike = abs((ra - rb).total_seconds()) < 60
    else:
        reset_alike = ra is None and rb is None
    return (reset_alike and a.get("pct") == b.get("pct") and a.get("requests") == b.get("requests")
            and a.get("tokens") == b.get("tokens") and a.get("cost") == b.get("cost"))


def same(a, b):
    """和切号 UsageHistory.Record.same 一样：除了时间都一样。"""
    return (a.get("name") == b.get("name") and a.get("plan") == b.get("plan") and a.get("status") == b.get("status")
            and window_alike(a.get("fiveHour"), b.get("fiveHour")) and window_alike(a.get("sevenDay"), b.get("sevenDay"))
            and a.get("todayRequests") == b.get("todayRequests") and a.get("todayCost") == b.get("todayCost"))


class History:
    def __init__(self, path):
        self.path = path
        self.lock = threading.Lock()
        self.recent = []          # (时间, 那一行原样的 dict)，按时间先后
        self.last = {}            # 账号 id → 最近一条
        self._load()

    def _load(self):
        if not os.path.exists(self.path) and os.path.exists(SEED_FILE):
            shutil.copyfile(SEED_FILE, self.path)
            log("用", SEED_FILE, "作为历史起点")
        if not os.path.exists(self.path):
            return
        since = datetime.now(timezone.utc) - KEPT
        with open(self.path, encoding="utf-8") as f:
            for line in f:
                try:
                    record = json.loads(line)
                    at = parse_date(record["time"])
                    account_id = int(record["id"])
                except Exception:
                    continue
                self.last[account_id] = record
                if at and at > since:
                    self.recent.append((at, record))
        self.recent.sort(key=lambda pair: pair[0])
        log(f"读入历史 {len(self.recent)} 条（{len(self.last)} 个账号）")

    def add(self, records):
        """写下和上一条不一样的读数，返回写了几条。"""
        fresh = [r for r in records if not (r["id"] in self.last and same(self.last[r["id"]], r))]
        if not fresh:
            return 0
        lines = "".join(json.dumps(r, ensure_ascii=False, sort_keys=True, separators=(",", ":")) + "\n" for r in fresh)
        with self.lock:
            with open(self.path, "a", encoding="utf-8") as f:
                f.write(lines)
                f.flush()
                os.fsync(f.fileno())
            for r in fresh:
                self.last[r["id"]] = r
                self.recent.append((parse_date(r["time"]), r))
            cutoff = datetime.now(timezone.utc) - KEPT
            if self.recent and self.recent[0][0] < cutoff:
                self.recent = [pair for pair in self.recent if pair[0] >= cutoff]
        return len(fresh)

    def since(self, after):
        with self.lock:
            return [r for at, r in self.recent if at > after]


# MARK: 状态

class State:
    def __init__(self):
        self.lock = threading.Lock()
        self.polled_at = None      # 最近一次读成功
        self.failures = 0          # 连着失败了几次
        self.error = None

    def ok(self):
        with self.lock:
            if self.failures:
                log(f"恢复正常（之前连续失败 {self.failures} 次）")
            self.polled_at, self.failures, self.error = datetime.now(timezone.utc), 0, None

    def fail(self, message):
        with self.lock:
            self.failures += 1
            self.error = message
            if self.failures in (1, 3) or self.failures % 60 == 0:
                log(f"读数失败（连续 {self.failures} 次）：{message}")

    def snapshot(self):
        with self.lock:
            return {"polledAt": iso(self.polled_at), "failures": self.failures, "error": self.error}


def poll_forever(history, state):
    while True:
        started = time.monotonic()
        try:
            with open(KEY_FILE, encoding="utf-8") as f:
                key = f.read().strip()
            records = read_accounts(key)
            history.add(records)
            state.ok()
        except Exception as e:
            state.fail(str(e))
        time.sleep(max(1.0, INTERVAL - (time.monotonic() - started)))


# MARK: 接口

class Auth:
    """只认 sub2api 管理员：拿来访的登录令牌问 sub2api 这是谁，结果记 5 分钟。"""

    def __init__(self):
        self.lock = threading.Lock()
        self.known = {}

    def admin(self, header):
        if not header or not header.startswith("Bearer "):
            return False
        token = header[7:].strip()
        digest = hashlib.sha256(token.encode()).hexdigest()
        now = time.monotonic()
        with self.lock:
            hit = self.known.get(digest)
            if hit and hit[1] > now:
                return hit[0]
        request = urllib.request.Request(BASE + "/api/v1/auth/me", headers={"Authorization": "Bearer " + token,
                                                                           "Accept": "application/json"})
        try:
            with urllib.request.urlopen(request, timeout=15) as response:
                payload = json.load(response)
            allowed = payload.get("code", 0) == 0 and (payload.get("data") or {}).get("role") == "admin"
        except urllib.error.HTTPError:
            allowed = False
        except Exception:
            return False          # sub2api 暂时连不上：这次不放行，也不记
        with self.lock:
            self.known = {k: v for k, v in self.known.items() if v[1] > now}
            self.known[digest] = (allowed, now + AUTH_TTL)
        return allowed


def make_handler(history, state, auth):
    class Handler(BaseHTTPRequestHandler):
        server_version = "SwapdeckRecorder"

        def log_message(self, *args):
            pass

        def reply(self, status, body):
            data = json.dumps(body, ensure_ascii=False, separators=(",", ":")).encode()
            self.send_response(status)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self):
            url = urlparse(self.path)
            if url.path == "/health":
                snap = state.snapshot()
                polled = parse_date(snap["polledAt"])
                healthy = polled is not None and (datetime.now(timezone.utc) - polled).total_seconds() < INTERVAL * 5
                return self.reply(200 if healthy else 503, {"ok": healthy, "polledAt": snap["polledAt"],
                                                            "failures": snap["failures"]})
            if url.path == "/history":
                if not auth.admin(self.headers.get("Authorization")):
                    return self.reply(401, {"error": "需要 sub2api 管理员登录"})
                query = parse_qs(url.query)
                after = parse_date((query.get("since") or [""])[0]) or datetime.now(timezone.utc) - SERVED
                body = state.snapshot()
                body["records"] = history.since(after)
                return self.reply(200, body)
            self.reply(404, {"error": "没有这个接口"})

    return Handler


def main():
    os.makedirs(DATA_DIR, exist_ok=True)
    history, state, auth = History(HISTORY), State(), Auth()
    threading.Thread(target=poll_forever, args=(history, state), daemon=True).start()
    host, port = LISTEN.rsplit(":", 1)
    server = ThreadingHTTPServer((host, int(port)), make_handler(history, state, auth))
    server.daemon_threads = True
    log(f"记录器已启动：每 {INTERVAL:g} 秒读一次 {BASE}，接口在 {LISTEN}")
    server.serve_forever()


if __name__ == "__main__":
    main()
