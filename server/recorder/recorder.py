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
  TRAFFIC_FILE   按代理统计的流量（server/traffic 的 proxy-traffic 写的），默认 /var/lib/proxy-traffic/state.json

接口（经 Caddy 挂在 https://api.lazymicezhu.com/swapdeck/ 下）：
  GET /health                  不用登录：记录器是否在正常读数
  GET /history?since=<ISO 时间>  要带 sub2api 管理员的登录令牌（Authorization: Bearer …）：
                               since 之后的读数（不带 since 给最近 7 天），以及记录器的状态
  GET /traffic                 同样要管理员令牌：每个代理每天和累计的上传 / 下载字节数（没装统计时 404）

历史文件一直留着、只往后加。内存里只放最近 7 天：要的比这更早时，从文件里读了给。
"""

import bisect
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
from array import array
from collections import OrderedDict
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
TRAFFIC_FILE = os.environ.get("TRAFFIC_FILE", "/var/lib/proxy-traffic/state.json")

HISTORY = os.path.join(DATA_DIR, "server-usage-history.jsonl")
KEPT = timedelta(days=7, hours=1)   # 内存里放多久（文件里一直留着）。多放 1 小时：手机时钟差一点时，要 7 天的不用去翻文件
SERVED = timedelta(days=7)          # 不带 since 时给多久
AUTH_TTL = 300                      # 一个登录令牌验过之后信它多久（秒）
AUTH_ADMINS = 64                    # 最多记多少个管理员令牌
AUTH_DENIED = 1024                  # 最多记多少个被拒的令牌（乱试的令牌挤不掉管理员的）
AUTH_CHECKS = 4                     # 同时最多向 sub2api 验几个令牌
AUTH_WAIT = 2.0                     # 等不到验证名额的秒数：过了就当暂时验不了
TOKEN_MAX = 4096                    # 比这还长的不是登录令牌，不拿去问 sub2api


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
        # 最近 KEPT 的读数，按时间先后。每条只留时间和已经编好的那行 JSON：留成 dict 一条要占 2KB 上下，
        # 是这样留的五倍。
        self.times = array("d")   # 每条的时间（epoch 秒）
        self.lines = []           # 每条的 JSON（bytes，不带换行），和 times 一一对应
        self.last = {}            # 账号 id → 最近一条
        self.floor = float("-inf")  # 这个时刻（epoch 秒）之后的读数内存里是全的，更早的只在文件里
        self._load()

    def _load(self):
        if not os.path.exists(self.path) and os.path.exists(SEED_FILE):
            temp = self.path + ".tmp"
            shutil.copyfile(SEED_FILE, temp)
            os.replace(temp, self.path)
            log("用", SEED_FILE, "作为历史起点")
        if not os.path.exists(self.path):
            return
        with open(self.path, "rb+") as f:
            # 上次追加写到一半被杀，末尾会留半行：补个换行，之后写的不会粘到它后面（半行本身读的时候跳过）
            if f.seek(0, os.SEEK_END):
                f.seek(-1, os.SEEK_END)
                if f.read(1) != b"\n":
                    f.write(b"\n")
                    f.flush()
                    os.fsync(f.fileno())
                    log("历史文件末尾有半行（上次写入被打断），已补换行")
        since = datetime.now(timezone.utc) - KEPT
        self.floor = since.timestamp()
        recent = []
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
                    recent.append((at.timestamp(), json.dumps(record, ensure_ascii=False, separators=(",", ":")).encode()))
        recent.sort(key=lambda pair: pair[0])
        self.times = array("d", (stamp for stamp, _ in recent))
        self.lines = [line for _, line in recent]
        log(f"读入历史 {len(self.lines)} 条（{len(self.last)} 个账号）")

    def add(self, records):
        """写下和上一条不一样的读数，返回写了几条。"""
        fresh = [r for r in records if not (r["id"] in self.last and same(self.last[r["id"]], r))]
        if not fresh:
            return 0
        lines = [json.dumps(r, ensure_ascii=False, sort_keys=True, separators=(",", ":")).encode() for r in fresh]
        with self.lock:
            with open(self.path, "ab") as f:
                f.write(b"".join(line + b"\n" for line in lines))
                f.flush()
                os.fsync(f.fileno())
            for r, line in zip(fresh, lines):
                self.last[r["id"]] = r
                stamp = parse_date(r["time"]).timestamp()
                if not self.times or stamp >= self.times[-1]:
                    self.times.append(stamp)
                    self.lines.append(line)
                else:                 # 系统时间往回调过：插到该在的位置，times 始终有序
                    at = bisect.bisect_right(self.times, stamp)
                    self.times.insert(at, stamp)
                    self.lines.insert(at, line)
            cutoff = (datetime.now(timezone.utc) - KEPT).timestamp()
            old = bisect.bisect_left(self.times, cutoff)
            if old:
                del self.times[:old]
                del self.lines[:old]
                self.floor = max(self.floor, cutoff)
        return len(fresh)

    def since(self, after):
        """after 之后的读数，每条是一行编好的 JSON（bytes）。内存里够不着那么早时是 None：改用 stored。"""
        stamp = after.timestamp()
        with self.lock:
            if stamp < self.floor:
                return None
            return self.lines[bisect.bisect_right(self.times, stamp):]

    def extent(self):
        """文件现在有多少字节。和写入用同一把锁，所以这之前都是完整的行。"""
        with self.lock:
            return os.path.getsize(self.path) if os.path.exists(self.path) else 0

    def stored(self, after, upto):
        """文件前 upto 字节里 after 之后的读数，按写下的先后一行一行给（bytes，不带换行）。不整个读进内存。"""
        if not upto:
            return
        with open(self.path, "rb") as f:
            for line in f:
                upto -= len(line)
                if upto < 0:
                    return
                try:
                    record = json.loads(line)
                    at = parse_date(record["time"])
                    int(record["id"])
                except Exception:
                    continue
                if at and at > after:
                    yield line.rstrip(b"\r\n")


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
        # 令牌的 sha256 → 记到什么时候。两张表各有上限，先记的先到期，满了就丢最早记的。
        self.admins = OrderedDict()
        self.denied = OrderedDict()
        self.checks = threading.BoundedSemaphore(AUTH_CHECKS)

    def cached(self, digest):
        """记着的结论（True / False），没记或过期了是 None。"""
        now = time.monotonic()
        with self.lock:
            for table, verdict in ((self.admins, True), (self.denied, False)):
                until = table.get(digest)
                if until is None:
                    continue
                if until > now:
                    return verdict
                del table[digest]
        return None

    def remember(self, digest, allowed):
        table, other, limit = (self.admins, self.denied, AUTH_ADMINS) if allowed else (self.denied, self.admins, AUTH_DENIED)
        with self.lock:
            other.pop(digest, None)
            table.pop(digest, None)
            table[digest] = time.monotonic() + AUTH_TTL
            while len(table) > limit:
                table.popitem(last=False)

    def admin(self, header):
        if not header or not header.startswith("Bearer "):
            return False
        token = header[7:].strip()
        if not token or len(token) > TOKEN_MAX:
            return False
        digest = hashlib.sha256(token.encode()).hexdigest()
        known = self.cached(digest)
        if known is not None:
            return known
        if not self.checks.acquire(timeout=AUTH_WAIT):
            return False          # 验证的名额都占着（有人在乱试令牌）：这次不放行，也不记
        try:
            known = self.cached(digest)     # 等名额的时候，别的请求可能已经验过这个令牌
            if known is not None:
                return known
            request = urllib.request.Request(BASE + "/api/v1/auth/me", headers={"Authorization": "Bearer " + token,
                                                                               "Accept": "application/json"})
            try:
                with urllib.request.urlopen(request, timeout=15) as response:
                    payload = json.load(response)
                allowed = payload.get("code", 0) == 0 and (payload.get("data") or {}).get("role") == "admin"
            except urllib.error.HTTPError as e:
                if e.code not in (401, 403):
                    return False  # sub2api 自己出错（重启中的 502 之类）：这次不放行，也不记
                allowed = False
            except Exception:
                return False      # sub2api 暂时连不上：这次不放行，也不记
            self.remember(digest, allowed)
            return allowed
        finally:
            self.checks.release()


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
                lines = history.since(after)
                if lines is not None:
                    return self.reply_history(state.snapshot(), lines, sum(map(len, lines)) + max(0, len(lines) - 1))
                upto = history.extent()       # 要的比内存里的早：从文件里读，只读一遍
                return self.reply_history(state.snapshot(), history.stored(after, upto))
            if url.path == "/traffic":
                if not auth.admin(self.headers.get("Authorization")):
                    return self.reply(401, {"error": "需要 sub2api 管理员登录"})
                try:
                    with open(TRAFFIC_FILE, encoding="utf-8") as f:
                        saved = json.load(f)
                except FileNotFoundError:
                    return self.reply(404, {"error": "服务器上没有代理流量统计"})
                except (OSError, ValueError) as e:
                    return self.reply(500, {"error": f"读不了流量统计：{e}"})
                # 只给切号要用的；计数器快照、boot_id 这些内部的不给
                return self.reply(200, {key: saved.get(key) for key in ("since", "savedAt", "proxies", "total", "daily")})
            self.reply(404, {"error": "没有这个接口"})

        def reply_history(self, snap, rows, size=None):
            """状态加上 "records": [...]。rows 是一行行编好的 JSON，一批一批直接写出去，不拼成一整块。
            size 是 records 里面的字节数；不知道时（从文件里边读边给）不带 Content-Length，写完关连接。"""
            head = json.dumps(snap, ensure_ascii=False, separators=(",", ":")).encode()[:-1] + b',"records":['
            tail = b"]}"
            self.send_response(200)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            if size is None:
                self.send_header("Connection", "close")
                self.close_connection = True
            else:
                self.send_header("Content-Length", str(len(head) + size + len(tail)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(head)
            batch, written = [], False

            def flush():
                nonlocal written
                if batch:
                    self.wfile.write((b"," if written else b"") + b",".join(batch))
                    written = True
                    batch.clear()

            for line in rows:
                batch.append(line)
                if len(batch) == 2000:
                    flush()
            flush()
            self.wfile.write(tail)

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
