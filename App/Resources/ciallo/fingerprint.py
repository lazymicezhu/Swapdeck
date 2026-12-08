#!/usr/bin/env python3
"""指纹检测：参考 github.com/Ikaleio/lm-detector，用官方 lmfpd SDK 识别 API 背后的模型。

让模型凭第一反应写约 300 个 1–355 的整数（3 道题），和参考库里各模型的分布比对，给出最像的候选。
所有账号同时开始；每个账号内 3 道题依次发送，一道写完再发下一道。

用 Ciallo 文件夹里的独立环境运行（Python 3.12 + lmfpd，由 setup_fingerprint.sh 创建）：
  .venv/bin/python fingerprint.py --events [编号…]   给 Ciallo.app 用，逐行输出 JSON 事件
  .venv/bin/python fingerprint.py                    在终端里检测全部账号

每次检测前：
  - 每天最多一次升级 lmfpd 包（题目模板和评分逻辑在包里），失败就跳过；
  - 同步检查参考库，有新版先下载完再开始，网络不通就用缓存。
结果追加到 fingerprint.jsonl。
"""

import datetime
import json
import os
import subprocess
import sys
import threading
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import ciallo  # noqa: E402  配置、网关地址都和 Ciallo 检测共用

FP_HISTORY_PATH = HERE / "fingerprint.jsonl"
UPGRADE_STAMP = HERE / ".venv" / ".lmfpd-upgraded"
UPGRADE_EVERY = 24 * 3600
# 指纹检测用的模型，和 Ciallo 检测分开。可在 ciallo.config.json 里用 fingerprint_model 覆盖。
DEFAULT_MODEL = "gpt-6.2-sol"
# 被判「不像模型写的」（not_model）时自动重测，最多共测这么多轮，都这样才报错。
NOT_MODEL_ATTEMPTS = 3
# 采样进度（已写出几个数）发给界面的最短间隔，秒。状态变化（写完、失败）不受限。
SAMPLE_EVERY = 1.0
UV_CANDIDATES =[Path.home() / ".local/bin/uv", Path("/opt/homebrew/bin/uv"), Path("/usr/local/bin/uv")]


def upgrade_package(say):
    """每天最多一次：uv pip install -U lmfpd。必须在 import lmfpd 之前做，这次检测就能用上新版。"""
    try:
        if UPGRADE_STAMP.exists() and time.time() - UPGRADE_STAMP.stat().st_mtime < UPGRADE_EVERY:
            return
    except OSError:
        pass
    uv = next((p for p in UV_CANDIDATES if p.exists()), None)
    cmd = ([str(uv), "pip", "install", "-q", "-U", "--python", sys.executable, "lmfpd"] if uv
           else [sys.executable, "-m", "pip", "install", "-q", "-U", "lmfpd"])
    say("正在检查 lmfpd 更新…")
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=120)
        if r.returncode == 0:
            UPGRADE_STAMP.touch()
    except Exception:
        pass


def load_detector(say):
    """同步检查参考库再加载。SDK 自带的更新是后台线程，进程退出得早就会丢，所以这里自己先查一次。"""
    import lmfpd
    from lmfpd import _data

    say("正在检查参考库…")
    warning = None
    path = _data.default_cache()
    cached = _data._read_cache(path)
    try:
        _data._refresh(list(lmfpd.DEFAULT_DATA_URLS), path, cached[1] if cached else None)
    except Exception as exc:
        if cached is None:
            raise SystemExit(f"下载参考库失败：{exc}")
        warning = "参考库更新失败，这次用的是缓存。"
    detector = lmfpd.load(ttl=1e12)  # 上面已经查过，不再起后台线程
    return detector, warning


def matches(configured, candidate):
    """配置的模型名和候选是否一致。候选可能是合并项，如 gpt-6-astra/6.1-sol。"""
    configured = (configured or "").lower()
    for i, part in enumerate(str(candidate or "").lower().split("/")):
        if part == configured:
            return True
        if i > 0 and configured.endswith(part) and configured[-len(part) - 1] in "-.":
            return True
    return False


def detect_one(detector, cfg, index, send):
    account = cfg["accounts"][index]
    model = cfg["model"]
    rounds = {}
    started = time.monotonic()

    sent = {}  # 第 i 轮上次发给界面的 (状态, 个数, 时刻)

    def on_sample(i, s):
        rounds[i] = s
        # 文字每变一点都会回调。状态变了立刻发；只是个数涨了，每轮最多每 SAMPLE_EVERY 秒发一次，
        # 不然几个账号同时写数字，界面每秒要收上百条进度。
        now = time.monotonic()
        last = sent.get(i)
        if last and last[0] == s["state"]:
            if last[1] == s["count"] or now - last[2] < SAMPLE_EVERY:
                return
        sent[i] = (s["state"], s["count"], now)
        send({
            "type": "sample", "round": i, "state": s["state"], "count": s["count"],
            "expected": s["expected_count"], "first_byte_ms": s["first_byte_ms"], "error": s["error"],
        })

    record = {"account": account["name"], "label": account["label"], "model": model}
    retried = []  # 被判 not_model 而重测掉的那几轮，留着排查
    for attempt in range(1, NOT_MODEL_ATTEMPTS + 1):
        rounds.clear()
        sent.clear()
        try:
            result = detector.detect(ciallo.BASE_URL, account["api_key"], model, api="responses",
                                     parallel=1, count=3, on_sample=on_sample)
        except Exception as exc:
            record.update(error=str(exc) or type(exc).__name__, rounds=[], candidates=[], retried=retried)
            return record
        a = result["analysis"] or {}
        if a.get("decision") != "not_model" or attempt == NOT_MODEL_ATTEMPTS:
            break
        # 序列形状检查对 gpt-6.2-sol 误报不少，重测一轮通常就正常，不当作报错
        retried.append({"sequence": a.get("sequence"), "texts": [s["text"] for s in result["samples"]]})
    candidates = [
        {"name": c["display_name"], "family": c["family_name"], "score": c["score"], "probability": c["probability"]}
        for c in (a.get("results") or [])[:5]
    ]
    prediction = a.get("prediction_name") or None
    record.update(
        prediction=prediction if candidates else None,
        family=a.get("family_prediction_name") or None,
        probability=a.get("probability"),
        decision=a.get("decision"),
        # 序列形状（自相关、相邻差 ≤20 的占比），被判 not_model 时用来排查
        sequence=a.get("sequence"),
        match=matches(model, prediction) if candidates else None,
        candidates=candidates,
        error=result["error"],
        attempts=attempt,
        retried=retried,
        total=round(time.monotonic() - started, 2),
        rounds=[
            {"state": s["state"], "count": s["count"], "expected": s["expected_count"],
             "first_byte_ms": s["first_byte_ms"], "response_model": s["response_model"], "error": s["error"],
             "text": s["text"]}
            for s in result["samples"]
        ],
    )
    return record


def run(indexes_arg, emit):
    try:
        cfg = ciallo.load_config()
        cfg["model"] = cfg.get("fingerprint_model") or DEFAULT_MODEL
        indexes = [int(a) for a in indexes_arg] or list(range(len(cfg["accounts"])))
        if any(i < 0 or i >= len(cfg["accounts"]) for i in indexes):
            raise SystemExit("Key 列表变了，请重新打开指纹检测窗口。")
    except (SystemExit, ValueError) as exc:
        emit({"type": "fatal", "message": str(exc)})
        return
    emit({
        "type": "start", "model": cfg["model"],
        "accounts": [{"index": i, "label": a["label"], "name": a["name"]} for i, a in enumerate(cfg["accounts"])],
        "indexes": indexes,
    })

    def say(message):
        emit({"type": "status", "message": message})

    upgrade_package(say)
    try:
        detector, warning = load_detector(say)
    except SystemExit as exc:
        emit({"type": "fatal", "message": str(exc)})
        return
    emit({"type": "ready", "built_at": detector.built_at, "warning": warning})

    stamp = datetime.datetime.now().astimezone().isoformat(timespec="seconds")
    lock = threading.Lock()
    records = {}

    def work(i):
        def send(event):
            event["index"] = i
            with lock:
                emit(event)

        record = dict(time=stamp, built_at=detector.built_at, **detect_one(detector, cfg, i, send))
        records[i] = record
        send({"type": "result", "record": record})

    threads = [threading.Thread(target=work, args=(i,)) for i in indexes]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    with FP_HISTORY_PATH.open("a", encoding="utf-8") as f:
        for i in indexes:
            f.write(json.dumps(records[i], ensure_ascii=False) + "\n")
    emit({"type": "finished"})


def main(args):
    if args and args[0] == "--events":
        def emit(event):
            sys.stdout.write(json.dumps(event, ensure_ascii=False) + "\n")
            sys.stdout.flush()

        run(args[1:], emit)
        return 0

    def emit(e):
        t = e.get("type")
        if t in ("status", "fatal"):
            print(e["message"])
        elif t == "ready":
            print(f"参考库 {e['built_at'][:10]}" + (f"（{e['warning']}）" if e["warning"] else ""))
        elif t == "result":
            r = e["record"]
            if r.get("prediction"):
                p = r.get("probability")
                conf = f"{p * 100:.0f}%" if p is not None else "—"
                tag = "一致" if r["match"] else "不一致"
                print(f"{r['label']}  最像 {r['prediction']} · 置信度 {conf} · 与 {r['model']} {tag}")
            else:
                print(f"{r['label']}  失败：{r.get('error')}")

    run(args, emit)
    return 0


if __name__ == "__main__":
    os.environ.setdefault("PYTHONIOENCODING", "utf-8")
    sys.exit(main(sys.argv[1:]))
