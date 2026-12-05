#!/usr/bin/env python3
"""Smoke test for the Qwen4-35B-A3B-FP8 vLLM server. Python standard library only.

Checks, in order:
  models       /v1/models lists the served name, with the expected max_model_len
  chat         thinking off, exact one-word reply
  reasoning    thinking on (reasoning_effort=high): reasoning tokens produced, correct answer
  efforts      "medium" is rejected with HTTP 400 (why Hermes needs a reasoning override)
  long         one fact hidden in a ~13K-token prompt is found
  tools        a forced tool call comes back as a structured tool_calls entry
  vision       a generated solid-red PNG is described as red
  concurrency  MAX_NUM_SEQS (3) streaming requests at once all finish

Usage: scripts/smoke-test.py [--base URL] [--model NAME] [--context N] [--parallel N] [--skip a,b]
Defaults: --base http://127.0.0.1:8888/v1, --model = first id from /v1/models,
          --context 131072, --parallel 3. Ends with "ALL PASSED: ..." (exit 0) or "FAILED: ..." (exit 1).
"""
import argparse
import base64
import json
import re
import struct
import sys
import threading
import time
import urllib.error
import urllib.request
import zlib

TIMEOUT = 600


def http(base, path, body=None):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(base + path, data=data, headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=TIMEOUT) as r:
        return json.load(r)


def chat(base, model, messages, max_tokens, **extra):
    body = {"model": model, "messages": messages, "max_tokens": max_tokens}
    body.update(extra)
    t0 = time.time()
    j = http(base, "/chat/completions", body)
    j["_secs"] = time.time() - t0
    return j


def msg(j):
    return j["choices"][0]["message"]


def red_png(size=64):
    raw = b"".join(b"\x00" + b"\xff\x00\x00" * size for _ in range(size))
    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", size, size, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))


NO_THINK = {"reasoning_effort": "none", "temperature": 0.7, "top_p": 0.8}


def t_models(a):
    j = http(a.base, "/models")
    ids = [m["id"] for m in j.get("data", [])]
    if a.model not in ids:
        return False, f"{a.model} not in {ids}"
    m = next(m for m in j["data"] if m["id"] == a.model)
    mml = m.get("max_model_len")
    if mml is not None and mml != a.context:
        return False, f"max_model_len {mml}, expected {a.context}"
    return True, f"{a.model}, max_model_len {mml}"


def t_chat(a):
    j = chat(a.base, a.model, [{"role": "user", "content": "Reply with exactly the single word: pong"}], 50, **NO_THINK)
    c = (msg(j).get("content") or "").strip().strip(".").lower()
    return c == "pong", f"reply {c!r} in {j['_secs']:.2f}s"


def t_reasoning(a):
    q = ("A bat and a ball cost $1.10 in total. The bat costs $1.00 more than the ball. "
         "How much does the ball cost in cents? End with the number only.")
    j = chat(a.base, a.model, [{"role": "user", "content": q}], 4096, reasoning_effort="high")
    m = msg(j)
    rt = (j.get("usage", {}).get("completion_tokens_details") or {}).get("reasoning_tokens") or 0
    has_reasoning = rt > 0 or bool(m.get("reasoning_content") or m.get("reasoning"))
    c = m.get("content") or ""
    nums = re.findall(r"\d+(?:\.\d+)?", c)
    ok = has_reasoning and bool(nums) and nums[-1] in ("5", "0.05", ".05")
    return ok, f"reasoning_tokens {rt}, answer {c.strip()[-40:]!r}, {j['_secs']:.1f}s"


def t_efforts(a):
    try:
        chat(a.base, a.model, [{"role": "user", "content": "hi"}], 5, reasoning_effort="medium")
    except urllib.error.HTTPError as e:
        return e.code == 400, f"medium -> HTTP {e.code} (accepted: xhigh, high, low, off/none)"
    return False, "medium was accepted (the server's behaviour changed; re-check client overrides)"


def t_long(a):
    filler = ("The archive describes harbours, tides, ropes, lanterns and ledgers in great detail, "
              "and every page repeats the routine of the port without anything remarkable. ")
    needle = "On one page the harbour master notes that the new lighthouse lamp is catalogue number LX-7731."
    parts = [filler] * 400
    parts.insert(270, needle + " ")
    prompt = ("Here is a long harbour archive.\n\n" + "".join(parts)
              + "\n\nWhat catalogue number does the harbour master give for the new lighthouse lamp? Reply with it only.")
    j = chat(a.base, a.model, [{"role": "user", "content": prompt}], 40, **NO_THINK)
    c = msg(j).get("content") or ""
    pt = j.get("usage", {}).get("prompt_tokens", 0)
    return "LX-7731" in c, f"{pt} prompt tokens, reply {c.strip()!r}, {j['_secs']:.2f}s"


def t_tools(a):
    tools = [{"type": "function", "function": {
        "name": "get_weather", "description": "Get the current weather for a city",
        "parameters": {"type": "object", "properties": {"city": {"type": "string"}}, "required": ["city"]}}}]
    j = chat(a.base, a.model, [{"role": "user", "content": "What's the weather in Dublin right now?"}], 1024,
             tools=tools, tool_choice="auto", reasoning_effort="low")
    calls = msg(j).get("tool_calls") or []
    if not calls:
        return False, f"no tool_calls; content {str(msg(j).get('content'))[:80]!r}"
    fn = calls[0]["function"]
    args = json.loads(fn.get("arguments") or "{}")
    ok = fn.get("name") == "get_weather" and "dublin" in str(args.get("city", "")).lower()
    return ok, f"{fn.get('name')}({json.dumps(args)})"


def t_vision(a):
    url = "data:image/png;base64," + base64.b64encode(red_png()).decode()
    content = [{"type": "image_url", "image_url": {"url": url}},
               {"type": "text", "text": "What single colour fills this image? One word."}]
    j = chat(a.base, a.model, [{"role": "user", "content": content}], 20, **NO_THINK)
    c = (msg(j).get("content") or "").strip()
    return "red" in c.lower(), f"reply {c!r}"


def t_concurrency(a):
    res = [None] * a.parallel
    def run(i):
        try:
            body = {"model": a.model, "max_tokens": 160, "stream": True, "stream_options": {"include_usage": True},
                    "messages": [{"role": "user", "content": f"Write two sentences about the number {i + 1}."}]}
            body.update(NO_THINK)
            req = urllib.request.Request(a.base + "/chat/completions", data=json.dumps(body).encode(),
                                         headers={"Content-Type": "application/json"})
            toks = 0
            with urllib.request.urlopen(req, timeout=TIMEOUT) as r:
                for line in r:
                    line = line.decode().strip()
                    if not line.startswith("data:") or line[5:].strip() == "[DONE]":
                        continue
                    d = json.loads(line[5:])
                    if d.get("usage"):
                        toks = d["usage"].get("completion_tokens", 0)
            res[i] = toks
        except Exception as e:  # noqa: BLE001 - report any failure of a worker
            res[i] = e
    t0 = time.time()
    th = [threading.Thread(target=run, args=(i,)) for i in range(a.parallel)]
    for t in th:
        t.start()
    for t in th:
        t.join()
    wall = time.time() - t0
    bad = [r for r in res if not isinstance(r, int) or r == 0]
    total = sum(r for r in res if isinstance(r, int))
    return not bad, f"{a.parallel} streams, {total} tokens in {wall:.1f}s ({total / wall:.1f} tok/s aggregate)"


TESTS = [("models", t_models), ("chat", t_chat), ("reasoning", t_reasoning), ("efforts", t_efforts),
         ("long", t_long), ("tools", t_tools), ("vision", t_vision), ("concurrency", t_concurrency)]


def main():
    p = argparse.ArgumentParser(description="Smoke test for the Qwen4 vLLM server")
    p.add_argument("--base", default="http://127.0.0.1:8888/v1")
    p.add_argument("--model", default=None)
    p.add_argument("--context", type=int, default=131072)
    p.add_argument("--parallel", type=int, default=3)
    p.add_argument("--skip", default="", help="comma-separated test names to skip")
    a = p.parse_args()
    a.base = a.base.rstrip("/")
    skip = {s for s in a.skip.split(",") if s}
    unknown = skip - {n for n, _ in TESTS}
    if unknown:
        p.error(f"unknown test(s) in --skip: {', '.join(sorted(unknown))}")
    try:
        if a.model is None:
            a.model = http(a.base, "/models")["data"][0]["id"]
    except Exception as e:  # noqa: BLE001
        print(f"FAILED: cannot reach {a.base}/models ({e})")
        return 1
    passed, failed = [], []
    for name, fn in TESTS:
        if name in skip:
            print(f"SKIP  {name}")
            continue
        try:
            ok, detail = fn(a)
        except Exception as e:  # noqa: BLE001
            ok, detail = False, f"error: {e}"
        print(f"{'PASS' if ok else 'FAIL'}  {name:<12} {detail}")
        (passed if ok else failed).append(name)
    if failed:
        print("FAILED: " + ", ".join(failed))
        return 1
    print("ALL PASSED: " + ", ".join(passed))
    return 0


if __name__ == "__main__":
    sys.exit(main())
