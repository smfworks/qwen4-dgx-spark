#!/usr/bin/env python3
"""The benchmark we ran on 2026-12-04 against the live server (standard library only).

  long        ~13.5K-token document, thinking off: time to first token, prefill and decode tok/s
  think       short puzzle with reasoning_effort=low: decode tok/s with thinking on
  concurrent  3 simultaneous streaming requests, thinking off: aggregate and per-request tok/s
  single      one 400-token answer, thinking off: single-request decode tok/s

Usage: scripts/bench.py [long|think|concurrent|single|all] [--base URL] [--model NAME]
Numbers vary run to run by a few tok/s; MTP acceptance depends on the text being written.
"""
import argparse
import json
import threading
import time
import urllib.request


def stream_chat(base, model, messages, max_tokens, extra=None):
    body = {"model": model, "messages": messages, "max_tokens": max_tokens, "temperature": 0.7, "top_p": 0.8,
            "stream": True, "stream_options": {"include_usage": True}}
    if extra:
        body.update(extra)
    req = urllib.request.Request(base + "/chat/completions", data=json.dumps(body).encode(),
                                 headers={"Content-Type": "application/json"})
    t0 = time.time(); first = None; usage = {}; text = []; finish = None
    with urllib.request.urlopen(req, timeout=1800) as resp:
        for line in resp:
            line = line.decode().strip()
            if not line.startswith("data:"):
                continue
            data = line[5:].strip()
            if data == "[DONE]":
                break
            j = json.loads(data)
            if j.get("usage"):
                usage = j["usage"]
            for ch in j.get("choices", []):
                d = ch.get("delta", {})
                c = d.get("content"); rc = d.get("reasoning_content") or d.get("reasoning")
                if (c or rc) and first is None:
                    first = time.time()
                if c:
                    text.append(c)
                if ch.get("finish_reason"):
                    finish = ch["finish_reason"]
    end = time.time()
    return dict(ttft=(first - t0) if first else None, total=end - t0, decode=(end - first) if first else None,
                usage=usage, finish=finish, content="".join(text))


NO_THINK = {"chat_template_kwargs": {"enable_thinking": False}}


def decode_rate(r):
    ct = r["usage"].get("completion_tokens", 0)
    return (ct - 1) / r["decode"] if r["decode"] and ct > 1 else 0.0


def long(base, model):
    para = ("The history of navigation spans thousands of years, from Polynesian wayfinders reading stars and swells "
            "to modern satellite positioning. Each era developed instruments, charts, and methods suited to its vessels "
            "and oceans, and each left ideas that later navigators refined. ")
    prompt = "Read the following document and then summarize its main theme in three bullet points.\n\n" + para * 260
    r = stream_chat(base, model, [{"role": "user", "content": prompt}], 200, NO_THINK)
    pt = r["usage"].get("prompt_tokens", 0); ct = r["usage"].get("completion_tokens", 0)
    print(f"LONG-PROMPT: prompt_tokens={pt} completion_tokens={ct} ttft={r['ttft'] or -1:.2f}s total={r['total']:.2f}s finish={r['finish']}")
    if r["ttft"]:
        print(f"  prefill approx {pt / r['ttft']:.0f} tok/s (prompt_tokens/ttft)")
    print(f"  decode {decode_rate(r):.1f} tok/s")


def think(base, model):
    q = "A bat and a ball cost $1.10 in total. The bat costs $1.00 more than the ball. How much does the ball cost? Answer briefly."
    r = stream_chat(base, model, [{"role": "user", "content": q}], 2048, {"reasoning_effort": "low"})
    u = r["usage"]
    rt = (u.get("completion_tokens_details") or {}).get("reasoning_tokens")
    print(f"THINKING: completion_tokens={u.get('completion_tokens')} reasoning_tokens={rt} ttft={r['ttft'] or -1:.2f}s total={r['total']:.2f}s")
    print(f"  decode {decode_rate(r):.1f} tok/s")
    print("  answer:", r["content"][:200].replace("\n", " | "))


def concurrent(base, model, n=3):
    res = [None] * n
    def run(i):
        res[i] = stream_chat(base, model, [{"role": "user", "content": f"Write a short paragraph about the number {i + 1} and its role in mathematics."}], 256, NO_THINK)
    t = time.time()
    th = [threading.Thread(target=run, args=(i,)) for i in range(n)]
    [x.start() for x in th]; [x.join() for x in th]
    wall = time.time() - t
    tot = sum(r["usage"].get("completion_tokens", 0) for r in res)
    print(f"CONCURRENT x{n}: wall={wall:.2f}s total_completion_tokens={tot} aggregate={tot / wall:.1f} tok/s")
    for i, r in enumerate(res):
        print(f"  req{i}: ct={r['usage'].get('completion_tokens', 0)} ttft={r['ttft'] or -1:.2f}s per-request decode={decode_rate(r):.1f} tok/s")


def single(base, model):
    r = stream_chat(base, model, [{"role": "user", "content": "Explain in about 300 words how a lighthouse lens focuses light."}], 400, NO_THINK)
    print(f"SINGLE: completion_tokens={r['usage'].get('completion_tokens')} ttft={r['ttft'] or -1:.2f}s decode {decode_rate(r):.1f} tok/s")


def main():
    p = argparse.ArgumentParser()
    p.add_argument("mode", nargs="?", default="all", choices=["long", "think", "concurrent", "single", "all"])
    p.add_argument("--base", default="http://127.0.0.1:8888/v1")
    p.add_argument("--model", default="Qwen/Qwen4-35B-A3B-FP8")
    a = p.parse_args()
    base = a.base.rstrip("/")
    for name, fn in [("single", single), ("long", long), ("think", think), ("concurrent", concurrent)]:
        if a.mode in (name, "all"):
            fn(base, a.model)


if __name__ == "__main__":
    main()
