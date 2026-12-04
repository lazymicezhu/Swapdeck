#!/usr/bin/env python3
"""CLI 降智检测：和站点一样分 Ciallo（一句）和 lmfpd 指纹（3 道题）两种，各测各的，但不直接发 API，
而是交给真正的命令行工具去答——Claude 线路用 `claude -p`，Codex 线路用 `codex exec`。

一次只测一条线路，题目依次发送，一道答完再发下一道。线路由切号从 stdin 传入（一个 JSON 对象，含密钥），
密钥只放进临时目录和子进程环境变量，不写进记录：
  .venv/bin/python cli_fingerprint.py --events < target.json

Ciallo 结果追加到 cli_ciallo.jsonl，指纹结果追加到 cli_fingerprint.jsonl。
"""

import datetime
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import ciallo  # noqa: E402  Ciallo 的题目和自动标记和站点共用
import fingerprint  # noqa: E402  升级 lmfpd、加载参考库、模型名比对都和 API 指纹检测共用

HISTORY_PATH = HERE / "cli_fingerprint.jsonl"
CIALLO_PATH = HERE / "cli_ciallo.jsonl"
# 一道题最多等这么久（CLI 自己会重试，给足时间）
QUESTION_TIMEOUT = 420
# 被判「不像模型写的」时重测，最多共测这么多轮
ATTEMPTS = 2


def emit(event):
    sys.stdout.write(json.dumps(event, ensure_ascii=False) + "\n")
    sys.stdout.flush()


def normalized(name):
    """claude-opus-5-5 / claude-opus-5-5-20261101 → claude-opus-5.5，和参考库的写法对齐。"""
    name = (name or "").strip().lower()
    name = re.sub(r"-\d{8}$", "", name)
    name = re.sub(r"\[.*\]$", "", name)
    return re.sub(r"(?<=\d)-(?=\d)", ".", name)


def matches(requested, candidate):
    return fingerprint.matches(normalized(requested), normalized(candidate))


def tail(text, limit=300):
    text = (text or "").strip().replace("\n", " ")
    return text[-limit:]


# MARK: Claude Code

def claude_prepare(target, home):
    cfg = target["claude"]
    env = dict(os.environ)
    for key in list(env):
        if key.startswith(("ANTHROPIC_", "CLAUDE_CODE_")):
            env.pop(key)
    env.update({
        "ANTHROPIC_BASE_URL": cfg["base_url"],
        "ANTHROPIC_AUTH_TOKEN": cfg["token"],
        "CLAUDE_CONFIG_DIR": str(home),
        "DISABLE_TELEMETRY": "1",
        "DISABLE_AUTOUPDATER": "1",
        "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1",
    })
    return env


def claude_ask(target, prompt, env, work):
    cfg = target["claude"]
    cmd = [cfg["bin"], "-p", prompt, "--output-format", "json", "--tools", "", "--no-session-persistence",
           "--strict-mcp-config", "--disable-slash-commands", "--model", cfg.get("model") or "opus"]
    r = subprocess.run(cmd, cwd=work, env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True,
                       timeout=QUESTION_TIMEOUT)
    try:
        out = json.loads(r.stdout)
    except ValueError:
        raise RuntimeError(tail(r.stderr) or tail(r.stdout) or f"claude 退出码 {r.returncode}")
    if out.get("is_error") or out.get("subtype") not in (None, "success"):
        raise RuntimeError(tail(str(out.get("result") or out.get("subtype") or "claude 报错")))
    usage = out.get("modelUsage") or {}
    # 用得最多的那个模型就是这道题实际请求的（可能还有零星的小模型调用）
    model = max(usage, key=lambda m: (usage[m] or {}).get("outputTokens", 0)) if usage else None
    return out.get("result") or "", model, None


# MARK: Codex

def toml_string(value):
    return json.dumps(value, ensure_ascii=False)


def codex_prepare(target, home):
    cfg = target["codex"]
    env = dict(os.environ)
    for key in list(env):
        if key.startswith(("OPENAI_", "CODEX_")):
            env.pop(key)
    env["CODEX_HOME"] = str(home)
    lines = [f"model = {toml_string(cfg['model'])}", f"model_reasoning_effort = {toml_string(cfg.get('effort') or 'medium')}"]
    if cfg.get("auth"):
        # 官方账号：用它自己的登录。刷新过的 token 由切号写回，不然原来那份会失效。
        (home / "auth.json").write_text(cfg["auth"], encoding="utf-8")
        os.chmod(home / "auth.json", 0o600)
    else:
        # 中转：自定义 provider，只走 HTTP，不先试 WebSocket（中转常常接了又断，会白白重试五次）
        env["SWAPDECK_FP_KEY"] = cfg["api_key"]
        lines += [
            'model_provider = "swapdeck_fp"',
            "",
            "[model_providers.swapdeck_fp]",
            'name = "swapdeck_fp"',
            f"base_url = {toml_string(cfg['base_url'])}",
            'env_key = "SWAPDECK_FP_KEY"',
            'wire_api = "responses"',
            "supports_websockets = false",
        ]
    (home / "config.toml").write_text("\n".join(lines) + "\n", encoding="utf-8")
    return env


def codex_ask(target, prompt, env, work):
    cfg = target["codex"]
    cmd = [cfg["bin"], "exec", "--json", "--skip-git-repo-check", "--ephemeral", "-s", "read-only", "-C", str(work), prompt]
    r = subprocess.run(cmd, cwd=work, env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True,
                       timeout=QUESTION_TIMEOUT)
    text, error, commands, model = "", None, 0, None
    for line in r.stdout.splitlines():
        try:
            event = json.loads(line)
        except ValueError:
            continue
        kind = event.get("type")
        item = event.get("item") or {}
        if kind == "item.completed" and item.get("type") == "agent_message":
            text = item.get("text") or text
        elif kind == "item.started" and item.get("type") == "command_execution":
            commands += 1
        elif kind == "error":
            error = event.get("message") or error
        elif kind == "turn.failed":
            error = (event.get("error") or {}).get("message") or error
        model = event.get("model") or model
    if not text:
        raise RuntimeError(tail(error or r.stderr) or f"codex 退出码 {r.returncode}")
    warning = f"Codex 答题时跑了 {commands} 条命令" if commands else None
    return text, model or cfg["model"], warning


# MARK: One line

def ask_once(ask, target, prompt, env, work):
    """问一道题：返回 (回复, CLI 报告的模型, 提醒, 出错, 用时)。"""
    began = time.monotonic()
    try:
        text, model, note = ask(target, prompt, env, work)
        error = None
    except subprocess.TimeoutExpired:
        text, model, note, error = "", None, None, f"等了 {QUESTION_TIMEOUT} 秒没有答完"
    except Exception as exc:
        text, model, note, error = "", None, None, str(exc) or type(exc).__name__
    return text, model, note, error, round(time.monotonic() - began, 1)


def run_ciallo(target, requested, ask, env, work):
    """和站点一样发一句 Ciallo，回复里有颜文字算正常，没有算异常；没拿到回复不标。"""
    emit({"type": "ciallo_start"})
    stamp = datetime.datetime.now().astimezone().isoformat(timespec="seconds")
    text, model, note, error, total = ask_once(ask, target, ciallo.PROMPT, env, work)
    record = {
        "time": stamp, "account": target["id"], "label": target["name"], "cli": target["cli"],
        "ok": error is None, "status": None, "error": error, "model": model or requested,
        "effort": (target.get("codex") or {}).get("effort"), "first_token": None, "total": total,
        "reply": text, "warning": note,
    }
    record["mark"] = ciallo.auto_mark(record)
    with CIALLO_PATH.open("a", encoding="utf-8") as f:
        f.write(json.dumps(record, ensure_ascii=False) + "\n")
    emit({"type": "ciallo", "record": record})


def run_fingerprint(target, requested, ask, env, work):
    record = {"account": target["id"], "label": target["name"], "cli": target["cli"], "model": requested}

    def say(message):
        emit({"type": "status", "message": message})

    fingerprint.upgrade_package(say)
    try:
        detector, warning = fingerprint.load_detector(say)
    except SystemExit as exc:
        emit({"type": "fatal", "message": str(exc)})
        return
    emit({"type": "ready", "built_at": detector.built_at, "warning": warning})

    import lmfpd

    started = time.monotonic()
    stamp = datetime.datetime.now().astimezone().isoformat(timespec="seconds")
    warnings, models, rounds, analysis = [], [], [], None
    for attempt in range(1, ATTEMPTS + 1):
        rounds = []
        for i, challenge in enumerate(lmfpd.generate_challenges(3)):
            emit({"type": "sample", "round": i, "state": "waiting", "count": 0, "expected": challenge["expected_count"]})
            text, model, note, error, seconds = ask_once(ask, target, challenge["prompt"], env, work)
            count = len(lmfpd.parse_numbers(text)) if text else 0
            state = "failed" if error else "complete"
            emit({"type": "sample", "round": i, "state": state, "count": count, "expected": challenge["expected_count"],
                  "error": error})
            if model:
                models.append(model)
            if note and note not in warnings:
                warnings.append(note)
            rounds.append({"state": state, "count": count, "expected": challenge["expected_count"], "seconds": seconds,
                           "model": model, "error": error, "text": text})
            if error and i == 0:
                break  # 第一题就失败（Key 错、线路不通），后面的不用再试
        if not any(r["state"] == "complete" for r in rounds):
            errors = [r["error"] for r in rounds if r["error"]]
            record.update(error=errors[0] if errors else "没有拿到回答", rounds=rounds)
            break
        outputs = [{"text": r["text"] if r["state"] == "complete" else "", "expected_count": r["expected"]} for r in rounds]
        try:
            analysis = detector.analyze(outputs)
        except Exception as exc:
            record.update(error=f"打分失败：{exc}", rounds=rounds)
            break
        if analysis.get("decision") != "not_model" or attempt == ATTEMPTS:
            break
        warnings.append("第一轮被判不像模型写的，重测了一轮")
    reported = sorted({normalized(m) for m in models} - {normalized(requested)})
    if reported:
        warnings.append("CLI 报告的模型是 " + "、".join(reported))
    if analysis is not None and "error" not in record:
        candidates = [
            {"name": c["display_name"], "family": c["family_name"], "score": c["score"], "probability": c["probability"]}
            for c in (analysis.get("results") or [])[:5]
        ]
        prediction = analysis.get("prediction_name") or None
        record.update(
            prediction=prediction if candidates else None,
            family=analysis.get("family_prediction_name") or None,
            probability=analysis.get("probability"),
            decision=analysis.get("decision"),
            match=matches(requested, prediction) if candidates else None,
            candidates=candidates,
            error=None if candidates else ((analysis.get("evidence") or {}).get("reason") or "没法打分"),
            rounds=rounds,
        )
    if warnings:
        record["warning"] = "；".join(warnings)
    record = dict(time=stamp, built_at=detector.built_at, total=round(time.monotonic() - started, 1), **record)
    with HISTORY_PATH.open("a", encoding="utf-8") as f:
        f.write(json.dumps(record, ensure_ascii=False) + "\n")
    emit({"type": "result", "record": record})


def run(target):
    cli = target["cli"]
    requested = target[cli]["model"]
    home = Path(tempfile.mkdtemp(prefix="swapdeck-fp-home-"))
    work = Path(tempfile.mkdtemp(prefix="swapdeck-fp-work-"))
    original_auth = (target.get("codex") or {}).get("auth")
    try:
        if cli == "claude":
            env, ask = claude_prepare(target, home), claude_ask
        else:
            env, ask = codex_prepare(target, home), codex_ask
        if target.get("kind") == "ciallo":
            run_ciallo(target, requested, ask, env, work)
        else:
            run_fingerprint(target, requested, ask, env, work)
        if original_auth:
            try:
                now = (home / "auth.json").read_text(encoding="utf-8")
                if json.loads(now) != json.loads(original_auth):
                    emit({"type": "auth", "auth": now})  # Codex 刷新了登录，切号要存回去
            except (OSError, ValueError):
                pass
    finally:
        shutil.rmtree(home, ignore_errors=True)
        shutil.rmtree(work, ignore_errors=True)
    emit({"type": "finished"})


def main(args):
    if not args or args[0] != "--events":
        print("由切号调用：cli_fingerprint.py --events < target.json")
        return 2
    try:
        target = json.loads(sys.stdin.read())
        assert target.get("cli") in ("claude", "codex") and target[target["cli"]].get("model")
    except Exception:
        emit({"type": "fatal", "message": "线路信息不完整"})
        return 1
    run(target)
    return 0


if __name__ == "__main__":
    os.environ.setdefault("PYTHONIOENCODING", "utf-8")
    sys.exit(main(sys.argv[1:]))
