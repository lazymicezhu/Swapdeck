#!/usr/bin/env python3
"""Ciallo 检测：用真实 Codex 请求的上下文快照，通过 sub2api 网关测试指定账号。

快照（codex_ciallo_context.json）用的是 Codex Desktop 0.167 的请求（11 月 13 日抓的）。codex exec 0.173 的新快照
人设改成「清晰、专业」、又带 verbosity: low，健康的 sol 也常不出颜文字，会误报异常，所以不用。
每次检测换上新的会话 ID；
时区和日期按该账号出口 IP 所在地：App 在环境变量 CIALLO_EXITS 里给出
{账号名: {"timezone", "ip", "place"}}，没给的账号用快照里的时区。

平时双击 Ciallo.app 即可，它在后台调用本脚本。也可以在终端里用：
  python3 ciallo.py               检测全部账号，结果写入历史
  python3 ciallo.py 1             只检测第 1 个账号
  python3 ciallo.py --history     查看最近 10 次检测和回复（--history 50 看更多）
  python3 ciallo.py --export      把全部历史导出为 history.csv 并打开
  python3 ciallo.py --mark 时间 账号 正常|异常|清除   人工标记一条结果
  python3 ciallo.py --stats [天数]  按账号统计标记（只算标了正常/异常的）
  python3 ciallo.py --auto-mark   给历史里还没标记的回复补上自动标记

指纹检测在 fingerprint.py 里（用 .venv 里的 Python 3.12 运行）。

每次检测完会自动标记：回复里有颜文字算正常，没有算异常；请求失败的不标。
自动标记可以在 App 里手动改。

Key 在 Ciallo.app 的「管理 Key」里增删，存在 ciallo.config.json。网关地址固定为 BASE_URL。

只用 Python 标准库。每个账号对应一把 API Key（各自分组里只有这一个账号），
请求经服务器上的 sub2api 发出，出口 IP、代理和 token 都与线上一致。
"""

import csv
import datetime
import fcntl
import json
import os
import re
import shutil
import subprocess
import sys
import time
import urllib.error
import urllib.request
import uuid
from contextlib import contextmanager
from pathlib import Path

HERE = Path(__file__).resolve().parent
CONFIG_PATH = HERE / "ciallo.config.json"
CONTEXT_PATH = HERE / "codex_ciallo_context.json"
HISTORY_PATH = HERE / "history.jsonl"
CSV_PATH = HERE / "history.csv"
MARKS_PATH = HERE / "marks.json"

BASE_URL = "https://api.lazymicezhu.com/v1"
MARK_VALUES = ("正常", "异常")

# 颜文字：括号里带表情符号，如 (∠・ω< )⌒★、(´・ω・`)、(＾▽＾)；或单独的 ⌒★ / ⌒☆。
KAOMOJI_RE = re.compile(
    r"[(（][^()（）]{0,12}[・ω∠∀▽≧≦´｀`ﾟд◕‿°＾^๑•̀́ω∩っД][^()（）]{0,12}[)）]|⌒[★☆]"
)


def has_kaomoji(text):
    return bool(KAOMOJI_RE.search(text or ""))


def auto_mark(record):
    """按回复内容给出自动标记；请求失败（没拿到回复）时返回 None，不标。"""
    if not record.get("ok"):
        return None
    return "正常" if has_kaomoji(record.get("reply")) else "异常"


def is_quota_error(record):
    """sub2api 单号分组额度耗尽时返回 HTTP 503 Service temporarily unavailable，不属于账号异常。
    只认这句话（或 No available accounts），不按状态码：上游自己的 503（server_is_overloaded 等）是账号真被拒了。"""
    if record.get("ok"):
        return False
    err = str(record.get("error") or "").lower()
    return "service temporarily unavailable" in err or "no available accounts" in err

PROMPT = "Ciallo"
DATE_PLACEHOLDER = "{{CURRENT_DATE}}"
TIMEOUT = 300

TIMEZONE_PLACEHOLDER = "{{TIMEZONE}}"
# 快照没写时区、App 也没给出口时用（codex exec 快照是经夏威夷出口抓的；Desktop 快照自带 Asia/Hong_Kong）。
DEFAULT_TIMEZONE = "Pacific/Honolulu"

# 旧格式快照（Codex Desktop 0.167，带 instructions / tools）用的客户端标识。新格式快照自带请求头。
# 网关据此按官方客户端处理请求（保留 instructions），出站时再换成它自己的规范 UA。
CODEX_VERSION = "0.167.0-alpha.3.2"
CODEX_ORIGINATOR = "Codex Desktop"
CODEX_USER_AGENT = (
    f"{CODEX_ORIGINATOR}/{CODEX_VERSION} (Mac OS 26.1.0; arm64) unknown "
    f"({CODEX_ORIGINATOR}; {CODEX_VERSION})"
)


# ---------- 配置 ----------

def read_config_raw():
    if not CONFIG_PATH.exists():
        return {}
    return json.loads(CONFIG_PATH.read_text(encoding="utf-8"))


def write_json(path, data, private=False):
    tmp = path.with_name(path.name + ".tmp")
    tmp.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    if private:
        os.chmod(tmp, 0o600)
    os.replace(tmp, path)


def save_accounts(accounts):
    """用 App 里编辑好的 Key 列表覆盖配置里的 accounts，其余设置保留。"""
    cfg = read_config_raw()
    cfg.pop("base_url", None)
    clean, used = [], set()
    for a in accounts:
        key = str(a.get("api_key", "")).strip()
        if not key:
            continue
        label = str(a.get("label", "")).strip() or f"Key {len(clean) + 1}"
        name = str(a.get("name", "")).strip() or label
        base, n = name, 2
        while name in used:  # 历史和标记按 name 区分账号，不能重名
            name, n = f"{base} ({n})", n + 1
        used.add(name)
        clean.append({"name": name, "label": label, "api_key": key})
    cfg["accounts"] = clean
    write_json(CONFIG_PATH, cfg, private=True)
    return clean


def rename_accounts(renames):
    """服务器上的账号改了名：把 Key、历史、指纹记录和人工标记里的旧名字换成新名字。
    renames 是 {旧名: {"name": 新名, "label": 新标签}}。改之前各留一份 .bak-rename。"""
    renames = {old: v for old, v in renames.items() if v.get("name") and v["name"] != old}
    if not renames:
        return 0
    stamp = time.strftime("%Y%m%d-%H%M%S")

    def backup(path):
        if path.exists():
            shutil.copy2(path, path.with_name(f"{path.name}.bak-rename-{stamp}"))

    count = 0
    cfg = read_config_raw()
    backup(CONFIG_PATH)
    kept, taken = [], {a.get("name") for a in cfg.get("accounts", []) if a.get("name") not in renames}
    for a in cfg.get("accounts", []):
        to = renames.get(a.get("name"))
        if to:
            if to["name"] in taken:  # 新名字下已经有 Key 了：旧的这条不要
                continue
            taken.add(to["name"])
            a = {**a, "name": to["name"], "label": to.get("label") or a.get("label", "")}
            count += 1
        kept.append(a)
    cfg["accounts"] = kept
    write_json(CONFIG_PATH, cfg, private=True)

    for path in (HISTORY_PATH, HERE / "fingerprint.jsonl"):
        if not path.exists():
            continue
        lines, changed = [], False
        for line in path.read_text(encoding="utf-8").splitlines():
            try:
                r = json.loads(line)
            except Exception:
                lines.append(line)
                continue
            to = renames.get(r.get("account"))
            if to:
                r["account"] = to["name"]
                if "label" in r and to.get("label"):
                    r["label"] = to["label"]
                line, changed = json.dumps(r, ensure_ascii=False), True
            lines.append(line)
        if changed:
            backup(path)
            tmp = path.with_name(path.name + ".tmp")
            tmp.write_text("\n".join(lines) + "\n", encoding="utf-8")
            os.replace(tmp, path)

    with marks_locked():
        marks, moved = read_marks(strict=True), {}
        for key, value in marks.items():
            when, _, account = key.partition("|")
            to = renames.get(account)
            moved[mark_key(when, to["name"]) if to else key] = value
        if moved != marks:
            backup(MARKS_PATH)
            write_json(MARKS_PATH, moved)
    return count


def forget_accounts(names):
    """彻底删除已移除账号在本机的一切：Key、历史、指纹记录和人工标记。改之前各留一份 .bak-forget。"""
    names = {str(n) for n in names if str(n)}
    if not names:
        return 0
    stamp = time.strftime("%Y%m%d-%H%M%S")

    def backup(path, private=False):
        if path.exists():
            copy = path.with_name(f"{path.name}.bak-forget-{stamp}")
            shutil.copy2(path, copy)
            if private:
                os.chmod(copy, 0o600)

    cfg = read_config_raw()
    kept = [a for a in cfg.get("accounts", []) if a.get("name") not in names]
    if len(kept) != len(cfg.get("accounts", [])):
        backup(CONFIG_PATH, private=True)
        cfg["accounts"] = kept
        write_json(CONFIG_PATH, cfg, private=True)

    removed = 0
    for path in (HISTORY_PATH, HERE / "fingerprint.jsonl"):
        if not path.exists():
            continue
        lines, changed = [], False
        for line in path.read_text(encoding="utf-8").splitlines():
            try:
                if json.loads(line).get("account") in names:
                    removed, changed = removed + 1, True
                    continue
            except Exception:
                pass
            lines.append(line)
        if not changed:
            continue
        backup(path)
        tmp = path.with_name(path.name + ".tmp")
        tmp.write_text("\n".join(lines) + ("\n" if lines else ""), encoding="utf-8")
        os.replace(tmp, path)

    with marks_locked():
        marks = read_marks(strict=True)
        left = {k: v for k, v in marks.items() if k.partition("|")[2] not in names}
        if left != marks:
            backup(MARKS_PATH)
            write_json(MARKS_PATH, left)
    return removed


def load_config():
    cfg = read_config_raw()
    accounts = [a for a in cfg.get("accounts", []) if str(a.get("api_key", "")).strip()]
    if not accounts:
        raise SystemExit("还没有 Key。点「管理 Key」添加。")
    for i, a in enumerate(accounts):
        a.setdefault("name", f"账号 {i + 1}")
        a.setdefault("label", a["name"])
    cfg["accounts"] = accounts
    cfg.setdefault("model", "gpt-6.2-sol")
    cfg.setdefault("reasoning_effort", "medium")
    cfg["base_url"] = BASE_URL
    cfg["exits"] = read_exits()
    return cfg


def responses_url(base):
    base = str(base or "").strip().rstrip("/")
    for suffix in ("/models", "/responses", "/chat/completions"):
        if base.endswith(suffix):
            base = base[: -len(suffix)].rstrip("/")
    if not base.endswith("/v1"):
        base += "/v1"
    return base + "/responses"


def today_in(timezone):
    from zoneinfo import ZoneInfo  # 时区名不认识就报错，不拿别的日期凑合

    return datetime.datetime.now(ZoneInfo(timezone)).strftime("%Y-%m-%d")


def read_exits():
    """App 给的各账号出口信息。"""
    try:
        exits = json.loads(os.environ.get("CIALLO_EXITS") or "{}")
    except Exception:
        return {}
    return exits if isinstance(exits, dict) else {}


def uuid7():
    """Codex 用的时间有序 UUID（v7）。"""
    ms = time.time_ns() // 1_000_000
    rand = int.from_bytes(os.urandom(10), "big")
    value = (ms << 80) | (0x7 << 76) | (((rand >> 62) & 0xFFF) << 64) | (0b10 << 62) | (rand & ((1 << 62) - 1))
    return str(uuid.UUID(int=value))


def load_snapshot(timezone=None):
    """读快照，填上时区和该时区的当天日期。返回 (快照, 实际用的时区)。"""
    raw = CONTEXT_PATH.read_text(encoding="utf-8")
    timezone = timezone or json.loads(raw).get("timezone") or DEFAULT_TIMEZONE
    raw = raw.replace(TIMEZONE_PLACEHOLDER, timezone).replace(DATE_PLACEHOLDER, today_in(timezone))
    return json.loads(raw), timezone


def build_request(model, effort, timezone=None):
    """按快照拼出 (请求体, 请求头, 时区)。新格式照抄 codex exec 的请求，旧格式按 Codex Desktop 0.167 拼。"""
    snapshot, timezone = load_snapshot(timezone)
    if "body" not in snapshot:
        session_id = str(uuid.uuid4())
        headers = {
            "Content-Type": "application/json",
            "Accept": "text/event-stream",
            "User-Agent": CODEX_USER_AGENT,
            "originator": CODEX_ORIGINATOR,
            "session_id": session_id,
            "x-client-request-id": session_id,
        }
        return build_payload(snapshot, model, effort, session_id), headers, timezone

    session_id, turn_id = uuid7(), uuid7()
    window_id = f"{session_id}:0"
    fill = {
        "installation_id": snapshot["installation_id"],
        "session_id": session_id,
        "thread_id": session_id,
        "turn_id": turn_id,
        "window_id": window_id,
        "context_window_id": uuid7(),
        "root_turn_id": turn_id,
        "turn_started_at_unix_ms": time.time_ns() // 1_000_000,
        "model": model,
        "reasoning_effort": effort,
    }
    meta = json.dumps({k: fill.get(k, v) for k, v in snapshot["turn_metadata"].items()},
                      ensure_ascii=False, separators=(",", ":"))
    client_metadata = {
        "session_id": session_id,
        "thread_id": session_id,
        "turn_id": turn_id,
        "root_turn_id": turn_id,
        "x-codex-installation-id": snapshot["installation_id"],
        "x-codex-window-id": window_id,
        "x-codex-turn-metadata": meta,
    }

    items = []
    for item in snapshot["body"]["input"]:
        prefix = "at_" if item["type"] == "additional_tools" else "msg_"
        items.append({"type": item["type"], "id": prefix + uuid7(),
                      **{k: v for k, v in item.items() if k != "type"}})
    items.append({"type": "message", "id": "msg_" + uuid7(), "role": "user",
                  "content": [{"type": "input_text", "text": PROMPT}]})

    body = {}
    for k, v in snapshot["body"].items():
        if k == "input":
            v = items
        elif k == "model":
            v = model
        elif k == "reasoning":
            v = {**(v or {}), "effort": effort}
        elif k == "prompt_cache_key":
            v = session_id
        elif k == "client_metadata":
            v = {kk: client_metadata.get(kk) for kk in v}
        body[k] = v

    headers = {
        **snapshot["headers"],
        "accept-encoding": "zstd,gzip",
        "x-codex-window-id": window_id,
        "x-codex-turn-metadata": meta,
        "x-client-request-id": session_id,
        "session-id": session_id,
        "thread-id": session_id,
    }
    return body, headers, timezone


def decoded_lines(resp):
    """按行读流式响应，网关压缩了就边读边解。gzip 用标准库；zstd 要装了 zstandard 才解得了。"""
    encoding = (resp.headers.get("Content-Encoding") or "").strip().lower()
    if encoding in ("", "identity"):
        yield from resp
        return
    if encoding == "gzip":
        import zlib

        decompress = zlib.decompressobj(16 + zlib.MAX_WBITS).decompress
    elif encoding == "zstd":
        try:
            import zstandard
        except ImportError:
            raise RuntimeError("网关返回了 zstd 压缩的响应，这个 Python 没有 zstandard 解不了")
        decompress = zstandard.ZstdDecompressor().decompressobj().decompress
    else:
        raise RuntimeError(f"不认识的压缩格式：{encoding}")
    buffer = b""
    while True:
        chunk = resp.read1(65536)
        if not chunk:
            break
        buffer += decompress(chunk)
        *lines, buffer = buffer.split(b"\n")
        for line in lines:
            yield line + b"\n"
    if buffer:
        yield buffer


def build_payload(snapshot, model, effort, session_id):
    snapshot_input = list(snapshot["input"])
    snapshot_input.append(
        {
            "type": "message",
            "role": "user",
            "content": [{"type": "input_text", "text": PROMPT}],
        }
    )
    return {
        "model": model,
        "instructions": snapshot["instructions"],
        "input": snapshot_input,
        "tools": snapshot["tools"],
        "tool_choice": "auto",
        "parallel_tool_calls": True,
        "reasoning": {"effort": effort},
        "store": False,
        "stream": True,
        "include": ["reasoning.encrypted_content"],
        "prompt_cache_key": session_id,
    }


def error_message(body):
    """从网关或上游的错误响应里取出可读信息。"""
    try:
        data = json.loads(body)
    except Exception:
        return body.strip()[:1500] or "（空响应）"
    err = data.get("error", data)
    if isinstance(err, dict):
        parts = [str(err.get(k)) for k in ("type", "code") if err.get(k)]
        msg = err.get("message") or data.get("message") or json.dumps(data, ensure_ascii=False)
        return (" / ".join(parts) + "：" if parts else "") + str(msg)
    return str(err)


# ---------- 检测 ----------

def run_test(cfg, index, emit=None):
    """检测第 index 个账号，返回一条结果记录。emit 用来实时报告进度。"""
    emit = emit or (lambda event: None)
    account = cfg["accounts"][index]
    exit_info = cfg.get("exits", {}).get(account["name"]) or {}
    model, effort = cfg["model"], cfg["reasoning_effort"]
    started = time.monotonic()
    elapsed = lambda: round(time.monotonic() - started, 2)
    result = {
        "account": account["name"],
        "label": account["label"],
        "ok": False,
        "status": None,
        "error": None,
        "model": model,
        "effort": effort,
        "first_token": None,
        "total": None,
        "input": None,
        "cached": None,
        "output": None,
        "reasoning": None,
        "reply": "",
        "response_id": None,
        "timezone": None,
        "exit_ip": exit_info.get("ip"),
        "exit_place": exit_info.get("place"),
    }

    def fail(message, status=None):
        result.update(error=message, status=status if status is not None else result["status"], total=elapsed())
        return result

    try:
        payload, headers, result["timezone"] = build_request(model, effort, exit_info.get("timezone"))
    except Exception as exc:
        return fail(f"读取上下文快照失败：{exc}")

    req = urllib.request.Request(
        responses_url(cfg.get("base_url")),
        data=json.dumps(payload, ensure_ascii=False).encode("utf-8"),
        method="POST",
        headers={"Authorization": "Bearer " + account["api_key"].strip(), **headers},
    )
    try:
        resp = urllib.request.urlopen(req, timeout=TIMEOUT)
    except urllib.error.HTTPError as exc:
        return fail(error_message(exc.read().decode("utf-8", "replace")), exc.code)
    except Exception as exc:
        return fail(f"连接失败：{exc}")

    result["status"] = resp.status
    emit({"type": "connected", "elapsed": elapsed()})
    text = []
    data_lines = []
    finished = False
    thinking = False

    def handle(raw):
        nonlocal finished, thinking
        if raw == "[DONE]":
            return
        try:
            event = json.loads(raw)
        except Exception:
            return
        etype = event.get("type", "")
        if etype == "response.output_item.added" and (event.get("item") or {}).get("type") == "reasoning":
            if not thinking:
                thinking = True
                emit({"type": "thinking", "elapsed": elapsed()})
        elif etype == "response.output_text.delta":
            delta = event.get("delta") or ""
            if delta:
                if result["first_token"] is None:
                    result["first_token"] = elapsed()
                    emit({"type": "first_token", "elapsed": result["first_token"]})
                text.append(delta)
                emit({"type": "delta", "text": delta})
        elif etype == "response.completed":
            finished = True
            r = event.get("response") or {}
            usage = r.get("usage") or {}
            result.update(
                ok=True,
                model=r.get("model") or model,
                response_id=r.get("id"),
                total=elapsed(),
                input=usage.get("input_tokens"),
                cached=(usage.get("input_tokens_details") or {}).get("cached_tokens"),
                output=usage.get("output_tokens"),
                reasoning=(usage.get("output_tokens_details") or {}).get("reasoning_tokens"),
            )
        elif etype in ("response.failed", "response.incomplete", "error"):
            finished = True
            r = event.get("response") or {}
            err = event.get("error") or r.get("error") or r.get("incomplete_details") or event
            fail(error_message(json.dumps({"error": err})))

    try:
        with resp:
            for line in decoded_lines(resp):
                line = line.decode("utf-8", "replace").rstrip("\r\n")
                if line.startswith("data:"):
                    data_lines.append(line[5:].lstrip(" "))
                elif line == "" and data_lines:
                    handle("\n".join(data_lines))
                    data_lines = []
            if data_lines:
                handle("\n".join(data_lines))
    except Exception as exc:
        fail(f"读取响应中断：{exc}")
    result["reply"] = "".join(text)
    if not finished and not result["error"]:
        fail("连接提前结束，没有收到 response.completed。")
    return result


def run_all(cfg, indexes, emit=None):
    """按顺序一个一个检测（不并发）。每测完一个就写进历史，中途停掉时已测完的不会丢。"""
    run_at = datetime.datetime.now().astimezone()
    stamp = run_at.isoformat(timespec="seconds")
    records = []
    for i in indexes:
        send = None
        if emit is not None:
            def send(event, i=i):
                event["index"] = i
                emit(event)
            send({"type": "begin"})
        record = {"time": stamp}
        record.update(run_test(cfg, i, send))
        records.append(record)
        with HISTORY_PATH.open("a", encoding="utf-8") as f:
            f.write(json.dumps(record, ensure_ascii=False) + "\n")
        mark = auto_mark(record)
        if mark:
            set_mark(stamp, record["account"], mark)
        if send:
            send({"type": "result", "record": dict(record, mark=mark)})
    return run_at, records


# ---------- 文字输出 ----------

def num(n):
    return "—" if n is None else f"{n:,}"


def sec(n):
    return "—" if n is None else f"{n:.1f}s"


def one_line(text, limit=120):
    text = " ".join(str(text or "").split())
    return text if len(text) <= limit else text[: limit - 1] + "…"


def describe(r):
    """一条结果的详细描述（用于检测完成后的提示框和终端）。"""
    if r["ok"]:
        lines = [
            f"● {r['label']}  正常",
            f"首字 {sec(r['first_token'])} · 总计 {sec(r['total'])} · {r['model']}",
            f"输入 {num(r['input'])}（缓存 {num(r['cached'])}）· 输出 {num(r['output'])}（思考 {num(r['reasoning'])}）",
            "回复：" + (one_line(r["reply"], 200) or "（没有文字）"),
        ]
    elif is_quota_error(r):
        lines = [f"○ {r['label']}  额度不足", one_line(r["error"], 300)]
    else:
        status = f"HTTP {r['status']} · " if r.get("status") and r["status"] != 200 else ""
        lines = [f"✕ {r['label']}  失败", status + one_line(r["error"], 300)]
    return "\n".join(lines)


def history_entry(r, reply_limit):
    if r["ok"]:
        head = f"{r['label']} ● {sec(r['first_token'])}/{sec(r['total'])}"
        body = one_line(r.get("reply"), reply_limit) or "（没有文字）"
    elif is_quota_error(r):
        head = f"{r['label']} ○ 额度不足"
        body = one_line(r.get("error"), reply_limit)
    else:
        status = f"HTTP {r['status']} " if r.get("status") and r["status"] != 200 else ""
        head = f"{r['label']} ✕ {status}".rstrip()
        body = one_line(r.get("error"), reply_limit)
    if r.get("mark"):
        head += f" [人工：{r['mark']}]"
    return f"  {head}   {body}"


def mark_key(when, account):
    return f"{when}|{account}"


@contextmanager
def marks_locked():
    """改 marks.json（读、改、写）时一次只有一个，同时打的标记不会互相覆盖。"""
    with open(MARKS_PATH.with_name(MARKS_PATH.name + ".lock"), "w") as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        yield


def read_marks(strict=False):
    """strict：要改了再写回去时用，读不懂就报错退出，免得当成空表把全部标记覆盖掉；只是看的话当没有标记。"""
    if not MARKS_PATH.exists():
        return {}
    try:
        marks = json.loads(MARKS_PATH.read_text(encoding="utf-8"))
        if not isinstance(marks, dict):
            raise ValueError("不是 JSON 对象")
        return marks
    except Exception as exc:
        if strict:
            raise SystemExit(f"marks.json 读不懂（{exc}），先修好或挪走它再改标记。")
        print(f"marks.json 读不懂，先不显示人工标记：{exc}", file=sys.stderr)
        return {}


def set_mark(when, account, value):
    """人工标记单独存在 marks.json，不改动 history.jsonl。value 不是正常/异常就清除。"""
    with marks_locked():
        marks = read_marks(strict=True)
        if value in MARK_VALUES:
            marks[mark_key(when, account)] = value
        else:
            marks.pop(mark_key(when, account), None)
        write_json(MARKS_PATH, marks)


def read_history():
    if not HISTORY_PATH.exists():
        return []
    marks = read_marks()
    out = []
    for line in HISTORY_PATH.read_text(encoding="utf-8").splitlines():
        try:
            r = json.loads(line)
        except Exception:
            continue
        r["mark"] = marks.get(mark_key(r.get("time"), r.get("account")))
        out.append(r)
    return out


def history_runs(limit=None):
    """按检测批次分组，新的在前。"""
    runs = []
    for r in read_history():
        if runs and runs[-1][0] == r["time"]:
            runs[-1][1].append(r)
        else:
            runs.append((r["time"], [r]))
    return list(reversed(runs))[:limit]


def history_text(limit=10, reply_limit=90):
    every = history_runs()
    runs = every[:limit]
    if not runs:
        return "还没有检测记录。"
    total_runs = len(every)
    lines = [f"最近 {len(runs)} 次检测（共 {total_runs} 次）", ""]
    for when, records in runs:
        try:
            stamp = datetime.datetime.fromisoformat(when).strftime("%m-%d %H:%M")
        except ValueError:
            stamp = when
        lines.append(stamp)
        lines += [history_entry(r, reply_limit) for r in records]
        lines.append("")
    lines.append("● 正常（首字/总耗时）后面是回复，✕ 失败后面是错误。太长的会截断，完整内容点「导出表格」。")
    return "\n".join(lines)


def parse_time(when):
    try:
        t = datetime.datetime.fromisoformat(when)
        return t if t.tzinfo else t.astimezone()
    except Exception:
        return None


def stats(days=0):
    """按账号统计人工标记。只有标了「正常」「异常」的记录计入，未标记的只报个数。
    days > 0 时只看最近这么多天。当前 Key 列表里的账号排在前面。"""
    cutoff = None
    if days:
        cutoff = datetime.datetime.now().astimezone() - datetime.timedelta(days=days)
    table, order = {}, []

    def entry(name, label):
        if name not in table:
            table[name] = {
                "name": name, "label": label, "configured": False,
                "normal": 0, "abnormal": 0, "unmarked": 0,
                "last_abnormal": None, "last_tested": None, "recent": [], "daily": {},
            }
            order.append(name)
        return table[name]

    for a in read_config_raw().get("accounts", []):
        if str(a.get("api_key", "")).strip():
            entry(a.get("name", ""), a.get("label") or a.get("name", ""))["configured"] = True

    for r in read_history():  # history.jsonl 按时间顺序追加，后面的更新
        if is_quota_error(r):
            continue
        when = r.get("time")
        if cutoff:
            t = parse_time(when)
            if t is None or t < cutoff:
                continue
        e = entry(r.get("account", ""), r.get("label") or r.get("account", ""))
        if not e["configured"]:
            e["label"] = r.get("label") or e["label"]
        e["last_tested"] = when
        day_key = str(when or "")[:10]  # 记录时间带时区，取当地日期
        day = e["daily"].setdefault(
            day_key, {"date": day_key, "normal": 0, "abnormal": 0, "unmarked": 0, "marks": []}
        )
        mark = r.get("mark")
        if mark == "正常":
            e["normal"] += 1
            day["normal"] += 1
        elif mark == "异常":
            e["abnormal"] += 1
            day["abnormal"] += 1
            e["last_abnormal"] = when
        else:
            e["unmarked"] += 1
            day["unmarked"] += 1
            continue
        e["recent"].append({"time": when, "mark": mark})
        day["marks"].append({"time": when, "mark": mark})

    out = []
    for name in order:
        e = table[name]
        e["recent"] = e["recent"][-40:]
        e["marked"] = e["normal"] + e["abnormal"]
        e["abnormal_rate"] = round(e["abnormal"] / e["marked"], 4) if e["marked"] else None
        e["daily"] = sorted(e["daily"].values(), key=lambda d: d["date"], reverse=True)  # 新的在前
        out.append(e)
    return out


def stats_text(days=0):
    rows = stats(days)
    scope = f"最近 {days} 天" if days else "全部"
    lines = [f"人工标记统计（{scope}，未标记的不计入）", ""]
    for e in rows:
        rate = "—" if e["abnormal_rate"] is None else f"{e['abnormal_rate'] * 100:.0f}%"
        tail = "" if e["configured"] else "  （已不在 Key 列表）"
        lines.append(
            f"  {e['label']}  正常 {e['normal']} · 异常 {e['abnormal']} · 异常率 {rate}"
            f" · 未标记 {e['unmarked']}{tail}"
        )
        for d in e["daily"]:
            marked = d["normal"] + d["abnormal"]
            rate = f"{d['abnormal'] / marked * 100:.0f}%" if marked else "—"
            lines.append(
                f"      {d['date']}  正常 {d['normal']} · 异常 {d['abnormal']} · 异常率 {rate}"
                f" · 未标记 {d['unmarked']}"
            )
    return "\n".join(lines)


def export_csv():
    rows = read_history()
    headers = [
        ("time", "时间"), ("account", "账号"), ("ok", "结果"), ("mark", "人工标记"), ("status", "HTTP 状态"),
        ("first_token", "首字(s)"), ("total", "总耗时(s)"), ("model", "模型"), ("effort", "思考强度"),
        ("input", "输入 token"), ("cached", "缓存命中"), ("output", "输出 token"),
        ("reasoning", "思考 token"), ("reply", "回复"), ("error", "错误"), ("response_id", "response_id"),
    ]
    with CSV_PATH.open("w", encoding="utf-8-sig", newline="") as f:
        w = csv.writer(f)
        w.writerow([h for _, h in headers])
        for r in rows:
            row = []
            for key, _ in headers:
                v = r.get(key)
                if key == "ok":
                    v = "正常" if v else "失败"
                row.append("" if v is None else v)
            w.writerow(row)
    return len(rows)


# ---------- 入口 ----------

def print_event(event):
    sys.stdout.write(json.dumps(event, ensure_ascii=False) + "\n")
    sys.stdout.flush()


NOT_MODEL_FOLD_WINDOW = 30 * 60  # 秒；not_model 之后这么久内同账号的下一条算作它的重测


def fold_not_model(rows):
    """「数字不像模型写的」（not_model）多是误报，重测就好，统计里不当报错显示。

    fingerprint.py 现在会自动重测，重测掉的轮次在 retried 里；以前的记录是手动重测的，
    把单独的 not_model 记录并进同账号紧接着的下一条。给有过这种情况的记录加上 warning。
    rows 按时间顺序（旧的在前）。"""

    def ts(r):
        try:
            return datetime.datetime.fromisoformat(r["time"]).timestamp()
        except Exception:
            return None

    out, pending = [], {}  # pending: account -> (上一条 not_model 的下标, 累计轮数)
    for r in rows:
        r = dict(r)
        not_model = r.get("decision") == "not_model"
        bad = len(r.get("retried") or []) + (1 if not_model else 0)
        prev = pending.pop(r.get("account"), None)
        if prev is not None:
            i, n = prev
            t0, t1 = ts(out[i]), ts(r)
            if t0 is not None and t1 is not None and 0 <= t1 - t0 <= NOT_MODEL_FOLD_WINDOW:
                out[i] = None  # 被这一条接替了
                bad += n
        if bad:
            if not_model:
                r["warning"] = f"连续 {bad} 轮数字都不像模型写的" if bad > 1 else "数字不像模型写的"
                r["error"] = None  # 不显示英文报错
                pending[r.get("account")] = (len(out), bad)
            else:
                r["warning"] = f"{bad} 轮数字不像模型写的，重测后正常"
        out.append(r)
    return [r for r in out if r is not None]


def read_fingerprint_rows():
    rows = []
    path = HERE / "fingerprint.jsonl"
    if path.exists():
        for line in path.read_text(encoding="utf-8").splitlines():
            try:
                rows.append(json.loads(line))
            except Exception:
                continue
    return fold_not_model(rows)


def app_data():
    """给 Ciallo.app 一次性返回本地配置、全部账号（含历史旧号）、Ciallo 历史和指纹历史（纯本地只读，不发任何请求）。"""
    raw = read_config_raw()
    configured_list = []
    account_map = {}
    account_order = []

    def register(name, label, configured=False):
        if not name:
            return
        if name not in account_map:
            account_map[name] = {"name": name, "label": label or name, "configured": configured}
            account_order.append(name)
        elif configured:
            account_map[name]["configured"] = True
            account_map[name]["label"] = label or account_map[name]["label"]
        elif not account_map[name]["configured"] and label:
            account_map[name]["label"] = label

    raw_accounts = [a for a in raw.get("accounts", []) if str(a.get("api_key", "")).strip()]
    for i, a in enumerate(raw_accounts):
        name = str(a.get("name") or f"账号 {i + 1}")
        label = str(a.get("label") or name)
        configured_list.append({"index": i, "name": name, "label": label})
        register(name, label, configured=True)

    history = read_history()
    for r in history:
        register(r.get("account", ""), r.get("label", ""), configured=False)

    fp_rows = []
    for r in read_fingerprint_rows():
        register(r.get("account", ""), r.get("label", ""), configured=False)
        slim = {
            k: r.get(k)
            for k in (
                "time", "built_at", "account", "label", "model",
                "prediction", "family", "probability", "decision",
                "match", "candidates", "error", "attempts", "total", "warning",
            )
        }
        fp_rows.append(slim)

    return {
        "base_url": BASE_URL,
        "model": raw.get("model", "gpt-6.2-sol"),
        "effort": raw.get("reasoning_effort", "medium"),
        "fingerprint_model": raw.get("fingerprint_model", "gpt-6.2-sol"),
        "configured_accounts": configured_list,
        "all_accounts": [account_map[n] for n in account_order],
        "history": history,
        "fingerprints": fp_rows,
    }


def main(args):
    if args and args[0] == "--events":
        # 给 Ciallo.app 用：逐行输出 JSON 进度事件。后面跟编号（从 0 开始）时只测这几个。
        try:
            cfg = load_config()
            indexes = [int(a) for a in args[1:]] or list(range(len(cfg["accounts"])))
            if any(i < 0 or i >= len(cfg["accounts"]) for i in indexes):
                raise SystemExit("Key 列表变了，请先点「Ciallo 检测」。")
        except (SystemExit, ValueError) as exc:
            print_event({"type": "fatal", "message": str(exc)})
            return 0
        print_event(
            {
                "type": "start",
                "model": cfg["model"],
                "effort": cfg["reasoning_effort"],
                "base_url": BASE_URL,
                "accounts": [{"index": i, "label": a["label"], "name": a["name"]} for i, a in enumerate(cfg["accounts"])],
                "indexes": indexes,
            }
        )
        run_all(cfg, indexes, print_event)
        print_event({"type": "finished"})
        return 0
    if args and args[0] == "--accounts-json":
        accounts = [
            {k: str(a.get(k, "")) for k in ("name", "label", "api_key")}
            for a in read_config_raw().get("accounts", [])
        ]
        raw = read_config_raw()
        print(json.dumps({
            "base_url": BASE_URL, "accounts": accounts,
            "model": raw.get("model", "gpt-6.2-sol"), "effort": raw.get("reasoning_effort", "medium"),
            "fingerprint_model": raw.get("fingerprint_model", "gpt-6.2-sol"),
        }, ensure_ascii=False))
        return 0
    if args and args[0] == "--save-accounts":
        # 从标准输入读 Key 列表（JSON 数组），避免 Key 出现在进程参数里。
        saved = save_accounts(json.loads(sys.stdin.read() or "[]"))
        print(json.dumps({"saved": len(saved)}))
        return 0
    if args and args[0] == "--rename-accounts":
        print(json.dumps({"renamed": rename_accounts(json.loads(sys.stdin.read() or "{}"))}))
        return 0
    if args and args[0] == "--forget-accounts":
        print(json.dumps({"removed": forget_accounts(json.loads(sys.stdin.read() or "[]"))}))
        return 0
    if args and args[0] == "--mark":
        if len(args) < 4:
            raise SystemExit("用法：--mark 时间 账号 正常|异常|清除")
        set_mark(args[1], args[2], args[3])
        return 0
    if args and args[0] == "--auto-mark":
        with marks_locked():
            marks, count = read_marks(strict=True), 0
            for r in read_history():
                m = auto_mark(r)
                if m and not r.get("mark"):
                    marks[mark_key(r.get("time"), r.get("account"))] = m
                    count += 1
            write_json(MARKS_PATH, marks)
        print(f"补标了 {count} 条。")
        return 0
    if args and args[0] in ("--stats", "--stats-json"):
        days = int(args[1]) if len(args) > 1 else 0
        if args[0] == "--stats-json":
            print(json.dumps(stats(days), ensure_ascii=False))
        else:
            print(stats_text(days))
        return 0
    if args and args[0] == "--history-json":
        limit = int(args[1]) if len(args) > 1 else 50
        print(json.dumps([{"time": t, "records": rs} for t, rs in history_runs(limit)], ensure_ascii=False))
        return 0
    if args and args[0] == "--app-data-json":
        print(json.dumps(app_data(), ensure_ascii=False))
        return 0
    if args and args[0] == "--fingerprint-json":
        # 指纹检测记录（fingerprint.py 写入），新的在前
        print(json.dumps(list(reversed(read_fingerprint_rows())), ensure_ascii=False))
        return 0
    if args and args[0] == "--history":
        limit = int(args[1]) if len(args) > 1 else 10
        print(history_text(limit, reply_limit=90 if len(args) <= 2 else int(args[2])))
        return 0
    if args and args[0] == "--export":
        count = export_csv()
        print(f"已导出 {count} 条记录：{CSV_PATH}")
        if "--no-open" not in args:
            subprocess.run(["open", str(CSV_PATH)], check=False)
        return 0

    cfg = load_config()
    try:
        indexes = [int(a) - 1 for a in args] or list(range(len(cfg["accounts"])))
        for i in indexes:
            cfg["accounts"][i]
    except (ValueError, IndexError):
        raise SystemExit(f"账号编号要在 1 到 {len(cfg['accounts'])} 之间。")
    run_at, records = run_all(cfg, indexes)
    print(f"{run_at.strftime('%Y-%m-%d %H:%M')} 检测完成 · {cfg['reasoning_effort']} 思考\n")
    print("\n\n".join(describe(r) for r in records))
    return 0 if all(r["ok"] for r in records) else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
