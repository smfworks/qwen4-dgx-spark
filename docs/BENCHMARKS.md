# Benchmarks

Everything here was measured on one NVIDIA DGX Spark (GB10, 128 GB unified memory, Ubuntu 24.04.5, driver 580.178.04), with the exact container `scripts/run-server.sh` creates: `vllm/vllm-openai:qwen4` @ `sha256:63a160da…d286`, `Qwen/Qwen4-35B-A3B-FP8` @ `4d35041f…`, FP8 KV cache, MTP with 3 draft tokens, `--max-num-seqs 3`, `--max-model-len 131072`. All requests came from the Spark itself (`127.0.0.1`), so no network time is included. Times are US Eastern.

## Summary

| Metric | 4 Dec 2026 (right after setup) | 5 Dec 2026 (after 25 h uptime) |
|---|---|---|
| Single request, long prose answer (364 tokens) | not run | **34.0 tok/s** decode, 0.15 s to first token |
| Single request, summary after a 13.5K prompt | 38.9 tok/s | **40.3 tok/s** |
| Single request, short reasoning answer (`reasoning_effort: low`) | 47.0 tok/s | **44.8 tok/s** |
| Prefill, 13,560-token prompt | 3,591 tok/s (TTFT 3.78 s) | **3,676 tok/s** (TTFT 3.69 s) |
| 3 concurrent streams, aggregate | 60.2 tok/s | **66.6 tok/s** (24-26 tok/s each) |
| Smoke test, 13,275-token recall | | answered in **3.97 s** |
| GPU temperature | **64 C peak** (warm-up), 49-50 C idle | 46 C idle, 54-58 C right after the test bursts |
| MemAvailable while serving | **20.9 GiB** | **20.7-20.8 GiB** (unchanged by a full 56 GiB hash read: min 20,817 MiB) |

Decode speed depends on what's being written, because MTP's draft acceptance varies with the text. Expect 34-47 tok/s for one request. The "41 tok/s" we quote informally is the middle of that range.

## Startup timeline (from the container's own log, 4 Dec)

| Time (ET) | Event |
|---|---|
| 14:10:10 | container created |
| 14:10:25 | architecture resolved (`Qwen4ExpMTP` drafter), MTP draft length capped to 131,072 |
| 14:11:14 | main weights loaded in 31.2 s |
| 14:11:31 | MTP weights loaded in 5.9 s; model loading took **37.39 GiB** and 59.3 s |
| 14:12:23 | KV cache memory available: 19.13 GiB |
| 14:12:57 | CUDA graphs captured in 6 s (0.22 GiB) |
| 14:12:58 | KV cache **1,208,605 tokens**; maximum concurrency at 131,072 tokens per request: **9.22x** |
| 14:13:14 | engine init (profile, KV cache, warm-up) took 103.3 s |
| about 14:13:40 | API answering |

So it takes about **3.5 minutes** from `docker run` to the first answer with a warm page cache. A start right after a download can be slower, which is why the readiness timeout is 30 minutes.

Memory accounting vLLM printed at startup: 111.82 of 121.69 GiB free before loading; cap at 0.75 = 91.27 GiB; weights plus non-torch 70.66 GiB; peak activations 1.47 GiB; CUDA graphs 0.22 GiB; KV 19.13 GiB.

## The download (4 Dec)

The 33 shards (56.1 GiB) took about 10 minutes (13:52 to 14:02) with `hf`, unauthenticated, while the previous model was still loaded. MemAvailable during the download fell from 19.7 GiB to a low of 12.95 GiB in our 10-second samples (12,411 MiB in the watchdog's 3-second samples), which tripped the old watchdog at 13:56:30. After the old model stopped, MemAvailable jumped to 107 GiB. See `docs/DECISIONS.md` D12.

## Method

`scripts/bench.py` is the benchmark, unchanged in substance from the one we ran by hand on 4 Dec:
- **long:** a ~13.5K-token document (one paragraph repeated 260 times), thinking off, 200 max tokens. TTFT is the time to the first streamed token; prefill = prompt tokens / TTFT; decode = (completion tokens − 1) / (end − first token).
- **think:** the bat-and-ball puzzle with `reasoning_effort: low`. Reasoning tokens count as decode.
- **concurrent:** 3 threads streaming 256-token answers at once, thinking off. Aggregate = total completion tokens / wall time.
- **single:** one ~300-word explanation, thinking off, 400 max tokens.

Sampling for non-thinking runs: temperature 0.7, top_p 0.8. Run it with `python3 scripts/bench.py` (or one mode: `long`, `think`, `concurrent`, `single`).

## Raw output, 5 Dec 2026

```
SINGLE: completion_tokens=364 ttft=0.15s decode 34.0 tok/s
LONG-PROMPT: prompt_tokens=13560 completion_tokens=139 ttft=3.69s total=7.11s finish=stop
  prefill approx 3676 tok/s (prompt_tokens/ttft)
  decode 40.3 tok/s
THINKING: completion_tokens=75 reasoning_tokens=12 ttft=0.22s total=1.87s
  decode 44.8 tok/s
CONCURRENT x3: wall=7.40s total_completion_tokens=493 aggregate=66.6 tok/s
  req0: ct=138 ttft=0.21s per-request decode=26.4 tok/s
  req1: ct=174 ttft=0.21s per-request decode=24.1 tok/s
  req2: ct=181 ttft=0.21s per-request decode=25.3 tok/s
```

Smoke test, same day:

```
PASS  models       Qwen/Qwen4-35B-A3B-FP8, max_model_len 131072
PASS  chat         reply 'pong' in 0.18s
PASS  reasoning    reasoning_tokens 44, answer ', total = 110¢ ✓, difference = 100¢ ✓\n\n5', 3.2s
PASS  efforts      medium -> HTTP 400 (accepted: xhigh, high, low, off/none)
PASS  long         13275 prompt tokens, reply 'LX-7731', 3.97s
PASS  tools        get_weather({"city": "Dublin"})
PASS  vision       reply 'red'
PASS  concurrency  3 streams, 175 tokens in 3.1s (56.9 tok/s aggregate)
ALL PASSED: models, chat, reasoning, efforts, long, tools, vision, concurrency
```

## Raw output, 4 Dec 2026

```
LONG-PROMPT: prompt_tokens=13560 completion_tokens=102 ttft=3.78s total=6.37s finish=stop
  prefill approx 3591 tok/s (prompt_tokens/ttft)
  decode 38.9 tok/s
CONCURRENT x3: wall=7.76s total_completion_tokens=467 aggregate=60.2 tok/s
  req0: ct=178 ttft=0.37s per-request decode=26.9 tok/s
  req1: ct=92 ttft=0.37s per-request decode=25.1 tok/s
  req2: ct=197 ttft=0.30s per-request decode=26.3 tok/s
THINKING: completion_tokens=76 reasoning_tokens=12 ttft=0.22s total=1.81s finish=stop
  decode 47.0 tok/s
```

## Not measured

Context beyond 131K, more than 3 concurrent requests, image-heavy workloads, sustained load longer than a few minutes, the Rust frontend, and FlashInfer autotuning (which the recipe says improves prefill).
