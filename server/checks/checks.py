#!/usr/bin/env python3
"""Swapdeck 检测服务：在服务器上跑 Ciallo 检测和指纹检测，Mac 和手机都只是来下指令、看结果。

检测本身还是 ciallo.py / fingerprint.py（和 App 里打包的是同一份），它们的历史、标记和 Key 都在
数据目录的 ciallo/ 里。这个服务只做 App 原来在 Mac 上做的那几件事：

- 没有检测 Key 的账号，先开一把：建只含这个账号的专属分组、把账号放进去、给管理员授权、开 Key。
  用的是来访管理员自己的登录令牌，和 Mac 上一样，服务器上不存任何管理权限。
- Ciallo 检测前，用同一个令牌让 sub2api 测每个账号代理的出口 IP，再按 IP 查出时区。
- 跑脚本，把它逐行输出的事件转给来访者；来访者断开了检测照样跑完，回来还能接着看。

只用 Python 标准库。接口（除 /health 外都要 sub2api 管理员的登录令牌 Authorization: Bearer …）：
  GET  /health                       服务是否在、指纹环境是否装好
  GET  /data                         检测历史、指纹记录、已配 Key 的账号（ciallo.py --app-data-json），和正在跑的检测
  POST /run     {kind, accounts}     开始检测，kind 为 ciallo 或 fingerprint，accounts 为 [{name, id}]；返回 {job}
  GET  /events?job=&from=            某次检测的事件（NDJSON），从第 from 条起，跑完为止
  POST /stop    {job?}               停掉某次或全部检测
  POST /script  {args, input}        ciallo.py 的几个维护命令：--accounts-json --save-accounts --rename-accounts
                                     --forget-accounts --mark
  GET  /export                       全部历史导出的 CSV
  POST /setup-fingerprint            装指纹检测环境（.venv + lmfpd）
"""

import hashlib
import json
import os
import shutil
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from collections import OrderedDict
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse
from zoneinfo import ZoneInfo

BASE = os.environ.get("SUB2API_BASE", "http://127.0.0.1:8080").rstrip("/")
LISTEN = os.environ.get("LISTEN", "127.0.0.1:8092")
SCRIPTS = Path(os.environ.get("SCRIPTS_DIR", "/opt/swapdeck-checks/ciallo"))
DATA = Path(os.environ.get("DATA_DIR") or os.environ.get("STATE_DIRECTORY") or "/var/lib/swapdeck-checks")
WORK = DATA / "ciallo"
VENV_PYTHON = WORK / ".venv" / "bin" / "python"
VENV_READY = WORK / ".venv" / ".ready"   # setup_fingerprint.sh 确认 import lmfpd 成功后才写
CREDENTIALS = os.environ.get("CREDENTIALS_DIRECTORY")

SCRIPT_FILES = ["ciallo.py", "fingerprint.py", "setup_fingerprint.sh", "codex_ciallo_context.json"]
SEED_FILES = ["ciallo.config.json", "history.jsonl", "marks.json", "fingerprint.jsonl"]
PREFIX = "ciallo-"                 # 检测用的分组和 Key 名：ciallo-<账号 ID>
AUTH_TTL = 300                     # 管理员令牌验过一次，记这么久
AUTH_ADMINS = 64                   # 最多记多少个管理员令牌
AUTH_DENIED = 1024                 # 最多记多少个被拒的令牌（乱试的令牌挤不掉管理员的）
AUTH_CHECKS = 4                    # 同时最多向 sub2api 验几个令牌
AUTH_WAIT = 2.0                    # 等不到验证名额的秒数：过了就当暂时验不了
TOKEN_MAX = 4096                   # 比这还长的不是登录令牌，不拿去问 sub2api
EXIT_TTL = 30 * 60                 # 代理出口测过一次，记这么久（轮换代理会换国家）
JOB_KEPT = 30 * 60                 # 跑完的检测留这么久，给晚来的来访者看
PING_EVERY = 10                    # 事件流没新事件时每隔这么久发一条 ping，免得被当成断线
MAINTENANCE = {"--accounts-json", "--save-accounts", "--rename-accounts", "--forget-accounts", "--mark"}
CHANGES_KEYS = {"--save-accounts", "--rename-accounts", "--forget-accounts"}

config_lock = threading.Lock()     # 改 ciallo.config.json 的一次只有一个


def log(message):
    print(message, flush=True)


# ---------- 脚本 ----------

def prepare():
    """脚本换成随服务部署的那份；第一次启动时，把 Mac 上原有的 Key、历史和标记搬进来。"""
    WORK.mkdir(parents=True, exist_ok=True)
    for name in SCRIPT_FILES:
        source, target = SCRIPTS / name, WORK / name
        if source.exists() and (not target.exists() or source.read_bytes() != target.read_bytes()):
            temp = target.with_name(name + ".tmp")
            shutil.copyfile(source, temp)
            os.replace(temp, target)
    marker = WORK / ".seeded"
    if marker.exists():
        return
    if CREDENTIALS:
        for name in SEED_FILES:
            source, target = Path(CREDENTIALS) / ("seed-" + name), WORK / name
            if source.exists() and not target.exists():
                temp = target.with_name(name + ".tmp")
                shutil.copyfile(source, temp)
                os.chmod(temp, 0o600)
                os.replace(temp, target)
                log(f"已从 Mac 的数据导入 {name}")
    marker.touch()


def script_env(extra=None):
    env = dict(os.environ)
    env.update(PYTHONIOENCODING="utf-8", PYTHONUNBUFFERED="1", HOME=str(DATA),
               XDG_CACHE_HOME=str(DATA / "cache"), UV_CACHE_DIR=str(DATA / "cache" / "uv"),
               UV_PYTHON_INSTALL_DIR=str(DATA / "python"))
    env.update(extra or {})
    return env


def command(args, fingerprint=False):
    python = str(VENV_PYTHON) if fingerprint else sys.executable
    return [python, str(WORK / ("fingerprint.py" if fingerprint else "ciallo.py"))] + list(args)


def run_script(args, data=None, timeout=120):
    """跑完 ciallo.py 的一个命令，返回 (stdout, stderr, 退出码)。"""
    try:
        done = subprocess.run(command(args), input=data, capture_output=True, timeout=timeout, cwd=WORK, env=script_env())
    except subprocess.TimeoutExpired:
        return b"", "超时", -1
    return done.stdout, done.stderr.decode("utf-8", "replace").strip(), done.returncode


def app_data():
    out, err, status = run_script(["--app-data-json"])
    if status != 0:
        raise Failure(err or f"ciallo.py 退出码 {status}")
    return json.loads(out)


def key_entries():
    out, err, status = run_script(["--accounts-json"])
    if status != 0:
        raise Failure("读取 Key 配置失败：" + err)
    return json.loads(out).get("accounts", [])


def save_entries(entries):
    _, err, status = run_script(["--save-accounts"], json.dumps(entries, ensure_ascii=False).encode())
    if status != 0:
        raise Failure("保存 Key 配置失败：" + err)


class Setup:
    """指纹检测环境（.venv + lmfpd），由 setup_fingerprint.sh 在后台装。"""

    def __init__(self):
        self.lock = threading.Lock()
        self.running = False
        self.error = None
        self.probed = False       # 没有就绪标记的旧环境试过一次 import lmfpd 了

    @property
    def ready(self):
        if VENV_READY.exists():
            return True
        if self.running or self.probed or not VENV_PYTHON.exists():
            return False
        # 加标记之前装好的环境：能 import lmfpd 就补上标记
        self.probed = True
        try:
            ok = subprocess.run([str(VENV_PYTHON), "-c", "import lmfpd"], capture_output=True, timeout=60,
                                cwd=WORK, env=script_env()).returncode == 0
        except Exception:
            ok = False
        if ok:
            VENV_READY.touch()
        return ok

    def start(self):
        with self.lock:
            if self.running or self.ready:
                return
            self.running, self.error = True, None
        threading.Thread(target=self.install, daemon=True).start()

    def install(self):
        log("正在安装指纹检测环境…")
        try:
            done = subprocess.run(["/bin/sh", str(WORK / "setup_fingerprint.sh")], capture_output=True, text=True,
                                  timeout=900, cwd=WORK, env=script_env())
            output = (done.stdout + done.stderr).strip()
            error = None if self.ready else (output.splitlines() or ["未知错误"])[-1]
        except Exception as exc:
            error = str(exc)
        with self.lock:
            self.running, self.error, self.probed = False, error, False
        log("指纹检测环境就绪" if error is None else f"指纹检测环境安装失败：{error}")


# ---------- sub2api，用来访管理员的令牌 ----------

class Failure(Exception):
    def __init__(self, message, status=None):
        super().__init__(message)
        self.status = status      # sub2api 回的 HTTP 状态码；没连上时是 None


def admin_call(path, token, method=None, body=None, query=None, timeout=60):
    url = f"{BASE}/api/v1/{path}" + ("?" + urllib.parse.urlencode(query) if query else "")
    data = json.dumps(body).encode() if body is not None else None
    request = urllib.request.Request(url, data=data, method=method or ("POST" if data else "GET"))
    request.add_header("Authorization", "Bearer " + token)
    request.add_header("Accept", "application/json")
    request.add_header("Accept-Language", "zh-CN")
    if data is not None:
        request.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(request, timeout=timeout) as response:
            status, raw = response.status, response.read()
    except urllib.error.HTTPError as exc:
        status, raw = exc.code, exc.read()
    except Exception as exc:
        raise Failure(f"连不上 sub2api：{exc}")
    try:
        payload = json.loads(raw)
    except Exception:
        payload = None
    if not 200 <= status < 300 or not isinstance(payload, dict) or payload.get("code", 0) != 0:
        message = payload.get("message") if isinstance(payload, dict) else None
        raise Failure(message or ("登录已失效" if status == 401 else f"HTTP {status}"), status)
    return payload.get("data")


def items(data):
    if isinstance(data, list):
        return data
    if isinstance(data, dict):
        return data.get("items") or []
    return []


def to_int(value):
    try:
        return int(value)
    except (TypeError, ValueError):
        return None


def label_of(name):
    """名字里第一对括号中的字（"GPT(日区)-x@y" → "日区"），和 App 里一样。"""
    for left, right in (("(", ")"), ("（", "）")):
        a = name.find(left)
        b = name.find(right, a + 1) if a >= 0 else -1
        if a >= 0 and b > a + 1:
            return name[a + 1:b]
    return name


def server_accounts(token):
    found = []
    for page in range(1, 21):
        batch = items(admin_call("admin/accounts", token, query={"page": page, "page_size": 100}))
        found += batch
        if len(batch) < 100:
            break
    return found


def own_keys(token):
    found = []
    for page in range(1, 11):
        batch = items(admin_call("keys", token, query={"page": page, "page_size": 100}))
        found += batch
        if len(batch) < 100:
            break
    return found


def check_key(account, token):
    """只通向这个账号的 Key：只含它的专属分组、管理员能用这个分组、分组里的一把 Key。有就找出来，没有就开。"""
    name = PREFIX + str(account["id"])

    def step(what, call):
        try:
            return call()
        except Failure as exc:
            raise Failure(f"{what}失败：{exc}")

    # 1. 分组
    groups = items(step("读取分组", lambda: admin_call("admin/groups/all", token)))
    group = next((to_int(g.get("id")) for g in groups if g.get("name") == name), None)
    if group is None:
        body = {"name": name, "description": f"切号检测专用：只含账号 {account.get('name')}",
                "platform": account.get("platform"), "rate_multiplier": 1, "is_exclusive": True,
                "subscription_type": "standard"}
        group = to_int((step("创建分组", lambda: admin_call("admin/groups", token, body=body)) or {}).get("id"))
    if group is None:
        raise Failure("创建分组的响应无法解析")
    # 2. 账号放进去，原来服务的分组照旧
    detail = step("读取账号", lambda: admin_call(f"admin/accounts/{account['id']}", token)) or {}
    current = [g for g in map(to_int, detail.get("group_ids") or []) if g is not None]
    if group not in current:
        step("把账号加入分组", lambda: admin_call(f"admin/accounts/{account['id']}", token, "PUT",
                                                  {"group_ids": current + [group]}))
    # 3. 管理员能在这个分组里开 Key
    me = step("读取登录信息", lambda: admin_call("user/profile", token)) or {}
    allowed = [g for g in map(to_int, me.get("allowed_groups") or []) if g is not None]
    if group not in allowed and to_int(me.get("id")) is not None:
        step("授权分组", lambda: admin_call(f"admin/users/{to_int(me['id'])}", token, "PUT",
                                            {"allowed_groups": allowed + [group]}))
    # 4. Key
    for item in own_keys(token):
        if item.get("name") == name and to_int(item.get("group_id")) == group and (item.get("status") or "active") == "active":
            key = item.get("key")
            if key and "*" not in key:
                return key
    item = step("创建 Key", lambda: admin_call("keys", token, body={"name": name, "group_id": group})) or {}
    if not item.get("key"):
        raise Failure("创建 Key 的响应无法解析")
    return item["key"]


class Exits:
    """账号请求从哪个 IP 出去（sub2api 测它的代理），和那个 IP 所在的时区，让 Ciallo 检测报的时区、日期和出口一致。"""

    def __init__(self):
        self.lock = threading.Lock()
        self.cache = {}

    def lookup(self, accounts, token):
        """accounts 是服务器上的账号。返回 ({账号名: {ip, place, timezone}}, [问题])。"""
        exits, problems, located = {}, [], {}
        for account in accounts:
            label = label_of(account.get("name") or "")
            proxy = to_int(account.get("proxy_id"))
            if proxy is None:
                problems.append(f"{label}：没有代理，出口是服务器本身")
                continue
            if proxy not in located:
                located[proxy] = self.locate(proxy, token)
            exit_, why = located[proxy]
            if exit_:
                exits[account["name"]] = exit_
            else:
                problems.append(f"{label}：{why}")
        return exits, problems

    def locate(self, proxy, token):
        with self.lock:
            hit = self.cache.get(proxy)
        if hit and time.monotonic() - hit[1] < EXIT_TTL:
            return hit[0], None
        try:
            data = admin_call(f"admin/proxies/{proxy}/test", token, "POST") or {}
        except Failure as exc:
            return None, f"测不了代理出口（{exc}）"
        ip = data.get("ip_address") or None
        if data.get("success") is not True or not ip:
            return None, f"代理不通（{data.get('message') or '没有出口 IP'}）"
        place = []
        for part in (data.get("city"), data.get("region"), data.get("country")):
            if part and part not in place:
                place.append(part)
        zone = self.timezone(ip)
        if not zone:
            return None, f"出口 {ip}（{', '.join(place)}）对不上时区"
        exit_ = {"ip": ip, "place": ", ".join(place), "timezone": zone}
        with self.lock:
            self.cache[proxy] = (exit_, time.monotonic())
        return exit_, None

    @staticmethod
    def timezone(ip):
        """ip-api 按 IP 给出时区（sub2api 测代理时用的也是它）。"""
        try:
            url = f"http://ip-api.com/json/{urllib.parse.quote(ip)}?fields=status,timezone"
            with urllib.request.urlopen(url, timeout=10) as response:
                data = json.load(response)
            zone = data.get("timezone") if data.get("status") == "success" else None
            ZoneInfo(zone)
            return zone
        except Exception:
            return None


# ---------- 检测 ----------

class Job:
    def __init__(self, kind, names):
        self.id = uuid.uuid4().hex[:12]
        self.kind = kind
        self.names = names
        self.ended = None
        self.events = []
        self.cond = threading.Condition()
        self.process = None
        self.stopping = False

    @property
    def done(self):
        return self.ended is not None

    def emit(self, event):
        self.emit_line(json.dumps(event, ensure_ascii=False))

    def emit_line(self, line):
        with self.cond:
            self.events.append(line)
            self.cond.notify_all()

    def end(self, status, stderr):
        self.emit({"type": "exit", "status": status, "stderr": stderr, "stopped": self.stopping})
        with self.cond:
            self.ended = time.time()
            self.cond.notify_all()

    def stop(self):
        self.stopping = True
        process = self.process
        if process and process.poll() is None:
            process.terminate()

    def summary(self):
        return {"id": self.id, "kind": self.kind, "names": self.names, "done": self.done}


class Jobs:
    def __init__(self, exits, setup):
        self.lock = threading.Lock()
        self.all = {}
        self.exits = exits
        self.setup = setup
        self.fingerprint_turn = threading.Lock()      # 拿着它的那一个指纹检测在跑
        self.ciallo_turn = threading.Lock()           # 拿着它的那一个 Ciallo 检测在跑

    def get(self, job_id):
        with self.lock:
            return self.all.get(job_id)

    def running(self):
        with self.lock:
            return [job for job in self.all.values() if not job.done]

    def start(self, kind, targets, token):
        job = Job(kind, [t["name"] for t in targets])
        with self.lock:
            now = time.time()
            self.all = {k: j for k, j in self.all.items() if not j.done or now - j.ended < JOB_KEPT}
            self.all[job.id] = job
        threading.Thread(target=self.run, args=(job, targets, token), daemon=True).start()
        return job

    def run(self, job, targets, token):
        status, stderr = 0, ""
        try:
            status, stderr = self.work(job, targets, token)
        except Failure as exc:
            job.emit({"type": "fatal", "message": str(exc)})
        except Exception as exc:
            job.emit({"type": "fatal", "message": f"检测服务出错：{exc}"})
        finally:
            job.end(status, stderr)

    def work(self, job, targets, token):
        fingerprint = job.kind == "fingerprint"
        if fingerprint and not self.setup.ready:
            raise Failure("服务器上还没有装好指纹检测环境。")
        accounts = server_accounts(token)
        by_id = {to_int(a.get("id")): a for a in accounts}
        by_name = {a.get("name"): a for a in accounts}
        # 没有 Key 的账号先开一把，记进 Key 配置
        have = {e.get("name") for e in key_entries()}
        for target in targets:
            if job.stopping:
                return 0, ""
            if target["name"] in have:
                continue
            account = by_id.get(to_int(target.get("id"))) or by_name.get(target["name"])
            if not account:
                job.emit({"type": "problem", "name": target["name"], "message": "服务器上没有这个账号"})
                continue
            job.emit({"type": "preparing", "name": target["name"]})
            try:
                key = check_key(account, token)
            except Failure as exc:
                job.emit({"type": "problem", "name": target["name"], "message": str(exc)})
                continue
            with config_lock:
                entries = key_entries()
                if not any(e.get("name") == account["name"] for e in entries):
                    entries.append({"label": label_of(account["name"]), "name": account["name"], "api_key": key})
                    save_entries(entries)
            job.emit({"type": "key", "name": account["name"]})
        configured = {a["name"]: a["index"] for a in app_data().get("configured_accounts", [])}
        chosen = [t["name"] for t in targets if t["name"] in configured]
        if not chosen:
            raise Failure("没有可以检测的账号。")
        extra = {}
        if not fingerprint:
            # 每个账号报的是它出口 IP 所在地的时区
            exits, problems = self.exits.lookup([by_name[n] for n in chosen if n in by_name], token)
            if problems:
                job.emit({"type": "note", "message": "这些账号用快照默认时区：" + "；".join(problems)})
            extra["CIALLO_EXITS"] = json.dumps(exits, ensure_ascii=False)
        if job.stopping:
            return 0, ""
        args = ["--events"] + [str(configured[n]) for n in chosen]
        # 同一种检测一次只跑一个，后来的排队等。指纹：一次的内存峰值有两百多 MB，同时跑几个会超过服务的内存上限；
        # Ciallo：一起打上游像突发流量，结果也不好比，脚本里每个账号也是一个接一个测。
        turn = self.fingerprint_turn if fingerprint else self.ciallo_turn
        told = False
        while not turn.acquire(timeout=1):
            if job.stopping:
                return 0, ""
            if not told:
                told = True
                job.emit({"type": "queued", "names": chosen})
                job.emit({"type": "note", "message": f"服务器上有别的{'指纹' if fingerprint else ' Ciallo '}检测在跑，这一次排在它后面。"})
        try:
            if job.stopping:
                return 0, ""
            return self.launch(job, args, fingerprint, extra)
        finally:
            turn.release()

    def launch(self, job, args, fingerprint, extra):
        process = subprocess.Popen(command(args, fingerprint),
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE, cwd=WORK, env=script_env(extra))
        job.process = process
        if job.stopping:
            process.terminate()
        errors = []
        reader = threading.Thread(target=lambda: errors.append(process.stderr.read()), daemon=True)
        reader.start()
        for raw in process.stdout:
            line = raw.decode("utf-8", "replace").strip()
            if not line:
                continue
            try:
                json.loads(line)
            except ValueError:
                line = json.dumps({"type": "log", "text": line}, ensure_ascii=False)
            job.emit_line(line)
        status = process.wait()
        reader.join(timeout=5)
        stderr = b"".join(errors).decode("utf-8", "replace").strip()
        return status, stderr[-2000:]


# ---------- 接口 ----------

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
        """管理员的令牌，或 None。"""
        if not header or not header.startswith("Bearer "):
            return None
        token = header[7:].strip()
        if not token or len(token) > TOKEN_MAX:
            return None
        digest = hashlib.sha256(token.encode()).hexdigest()
        known = self.cached(digest)
        if known is not None:
            return token if known else None
        if not self.checks.acquire(timeout=AUTH_WAIT):
            return None           # 验证的名额都占着（有人在乱试令牌）：这次不放行，也不记
        try:
            known = self.cached(digest)     # 等名额的时候，别的请求可能已经验过这个令牌
            if known is not None:
                return token if known else None
            try:
                me = admin_call("auth/me", token, timeout=15) or {}
                allowed = me.get("role") == "admin"
            except Failure as exc:
                if exc.status not in (401, 403):
                    return None   # 连不上，或 sub2api 自己出错（重启中的 502、429 之类）：这次不放行，也不记
                allowed = False
            self.remember(digest, allowed)
            return token if allowed else None
        finally:
            self.checks.release()


def make_handler(jobs, setup, auth):
    class Handler(BaseHTTPRequestHandler):
        server_version = "SwapdeckChecks"

        def log_message(self, *args):
            pass

        def reply(self, status, body, kind="application/json; charset=utf-8"):
            data = body if isinstance(body, bytes) else json.dumps(body, ensure_ascii=False, separators=(",", ":")).encode()
            self.send_response(status)
            self.send_header("Content-Type", kind)
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(data)

        def signed_in(self):
            token = auth.admin(self.headers.get("Authorization"))
            if not token:
                self.reply(401, {"error": "需要 sub2api 管理员登录"})
            return token

        def body(self):
            length = int(self.headers.get("Content-Length") or 0)
            if not length:
                return {}
            try:
                value = json.loads(self.rfile.read(min(length, 1 << 20)))
                return value if isinstance(value, dict) else {}
            except ValueError:
                return {}

        def do_GET(self):
            url = urlparse(self.path)
            query = parse_qs(url.query)
            if url.path == "/health":
                return self.reply(200, {"ok": True, "fingerprintReady": setup.ready, "running": len(jobs.running())})
            token = self.signed_in()
            if not token:
                return
            if url.path == "/data":
                try:
                    data = app_data()
                except Exception as exc:
                    return self.reply(500, {"error": f"读取检测数据失败：{exc}"})
                data["fingerprint_ready"] = setup.ready
                data["fingerprint_installing"] = setup.running
                data["fingerprint_setup_error"] = setup.error
                data["jobs"] = [job.summary() for job in jobs.running()]
                return self.reply(200, data)
            if url.path == "/events":
                job = jobs.get((query.get("job") or [""])[0])
                if not job:
                    return self.reply(404, {"error": "没有这次检测（可能已过期）"})
                return self.stream(job, to_int((query.get("from") or ["0"])[0]) or 0)
            if url.path == "/export":
                _, err, status = run_script(["--export", "--no-open"])
                path = WORK / "history.csv"
                if status != 0 or not path.exists():
                    return self.reply(500, {"error": f"导出失败：{err}"})
                return self.reply(200, path.read_bytes(), "text/csv; charset=utf-8")
            self.reply(404, {"error": "没有这个接口"})

        def do_POST(self):
            url = urlparse(self.path)
            token = self.signed_in()
            if not token:
                return
            body = self.body()
            if url.path == "/run":
                kind = body.get("kind")
                targets = [{"name": str(a.get("name")), "id": a.get("id")}
                           for a in body.get("accounts") or [] if isinstance(a, dict) and a.get("name")]
                if kind not in ("ciallo", "fingerprint") or not targets:
                    return self.reply(400, {"error": "要给出 kind 和 accounts"})
                return self.reply(200, {"job": jobs.start(kind, targets, token).id})
            if url.path == "/stop":
                wanted = body.get("job")
                for job in jobs.running():
                    if not wanted or job.id == wanted:
                        job.stop()
                return self.reply(200, {"ok": True})
            if url.path == "/script":
                args = [str(a) for a in body.get("args") or []]
                if not args or args[0] not in MAINTENANCE or len(args) > 4:
                    return self.reply(400, {"error": "不支持这个命令"})
                data = body.get("input")
                with config_lock:
                    if args[0] in CHANGES_KEYS and jobs.running():
                        return self.reply(409, {"error": "检测进行中，稍后再试。"})
                    out, err, status = run_script(args, data.encode() if isinstance(data, str) else None)
                return self.reply(200, {"out": out.decode("utf-8", "replace"), "err": err, "status": status})
            if url.path == "/setup-fingerprint":
                setup.start()
                return self.reply(200, {"ready": setup.ready, "installing": setup.running})
            self.reply(404, {"error": "没有这个接口"})

        def stream(self, job, start):
            """NDJSON：已有的事件先给，再一条条跟到检测结束。"""
            self.send_response(200)
            self.send_header("Content-Type", "application/x-ndjson; charset=utf-8")
            self.send_header("Cache-Control", "no-store")
            self.send_header("X-Accel-Buffering", "no")
            self.end_headers()
            index = max(0, start)
            try:
                while True:
                    with job.cond:
                        if index >= len(job.events) and not job.done:
                            job.cond.wait(timeout=PING_EVERY)
                        batch, finished = job.events[index:], job.done
                    if batch:
                        self.wfile.write("".join(line + "\n" for line in batch).encode())
                        index += len(batch)
                    elif not finished:
                        self.wfile.write(b'{"type":"ping"}\n')
                    self.wfile.flush()
                    if finished and index >= len(job.events):
                        break
            except (BrokenPipeError, ConnectionResetError):
                pass          # 来访者走了，检测照样跑
            self.close_connection = True

    return Handler


def main():
    prepare()
    setup = Setup()
    if not setup.ready:
        setup.start()
    jobs, auth = Jobs(Exits(), setup), Auth()
    host, port = LISTEN.rsplit(":", 1)
    server = ThreadingHTTPServer((host, int(port)), make_handler(jobs, setup, auth))
    server.daemon_threads = True
    log(f"检测服务已启动：脚本在 {WORK}，接口在 {LISTEN}")
    server.serve_forever()


if __name__ == "__main__":
    main()
