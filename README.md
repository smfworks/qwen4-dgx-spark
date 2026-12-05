<p align="center">
  <img src="assets/hero.png" alt="QWEN4 35B-A3B on a DGX Spark: a compact gold compute box streaming neon data into a cyberpunk city" width="100%">
</p>

# Qwen4-35B-A3B on an NVIDIA DGX Spark

**A complete, tested recipe for running Qwen's official FP8 build of Qwen4-35B-A3B on an NVIDIA DGX Spark (GB10, 128 GB unified memory) with vLLM's `qwen4` container: 131K context, 3 concurrent requests, MTP speculative decoding, tool calling, reasoning, vision, an 85 C / 12.4 GiB watchdog, a collision-proof boot unit, and a drop-in provider config for [Hermes Agent](https://github.com/NousResearch/hermes-agent) and any OpenAI-compatible client.**

This is exactly how we replaced the previous model on our own Spark on 4 December 2026. The `docker run` the scripts produce is byte-for-byte the one serving our clients (a test checks it against a golden copy of the live container's arguments). The numbers were measured on that box. Every decision is written down with the options we turned down in [`docs/DECISIONS.md`](docs/DECISIONS.md). What still isn't finished on our machine is listed under [Known gaps](#known-gaps-on-our-box). Humans can follow the Quick start. Coding agents can follow [`AGENTS.md`](AGENTS.md), a numbered runbook with a check after every step and clear stop conditions.

> **Point your agent at this repo.** Tell it: *"Follow `AGENTS.md` in `https://github.com/smfworks/qwen4-dgx-spark` to stand up Qwen4-35B-A3B on this DGX Spark, stop at the first failed check, and report what every check printed."*

## At a glance

| | |
|---|---|
| Model | [`Qwen/Qwen4-35B-A3B-FP8`](https://huggingface.co/Qwen/Qwen4-35B-A3B-FP8), revision `4d35041fcd017a5608bd83bb65388757919d029c`, 33 shards, 56.1 GiB (Apache-2.0) |
| What it is | multimodal MoE: 35B total / 3B active parameters, 256 experts (8 routed per token), 40 layers mixing Gated DeltaNet linear attention and sparse attention 3:1, built-in MTP head, 1,048,576-token native context |
| Runtime | `vllm/vllm-openai:qwen4` (arm64, vLLM `0.1.dev26393+gf247de72b`, CUDA 13.2), pinned by digest `sha256:63a160da…d286` |
| Hardware | NVIDIA DGX Spark: GB10 Grace Blackwell, 128 GB unified LPDDR5x (121 GiB visible), Ubuntu 24.04.5, driver 580.178.04, Docker 29.6.2, NVIDIA Container Toolkit 1.20.2 |
| Context / concurrency | `--max-model-len 131072`, `--max-num-seqs 3` (the KV pool actually holds 1.2M tokens, so these are choices rather than limits) |
| KV cache | FP8 (`--kv-cache-dtype fp8`; the recipe's NVFP4 KV cache isn't supported on GB10/SM121) |
| Speed | decode **34-47 tok/s** on one request, prefill **about 3,600-3,700 tok/s**, a 13.5K-token prompt answers in **3.7 s**, **57-67 tok/s aggregate** across 3 requests |
| Memory | `--gpu-memory-utilization 0.75`; weights 37.4 GiB on the GPU side; **about 20.8 GiB of MemAvailable left** while serving |
| Thermals | **64 C peak** (during warm-up); 54-58 C after our test bursts; the watchdog limit is 85 C |
| Startup | about 3.5 minutes from `docker run` to the first answer (weights 31 s, engine init and CUDA graphs 103 s) |
| API | OpenAI-compatible on port 8888, model id `Qwen/Qwen4-35B-A3B-FP8`, tool calls (`qwen4` parser), reasoning (`qwen4` parser), images |
| Safety | watchdog stops the container at 85 C GPU or below 12,700 MiB (about 12.4 GiB) of MemAvailable, and can be paused during big downloads |

## Why this route (short version)

- **Why the FP8 build.** It's the only official Qwen build that fits. BF16 needs about 72.7 GB of GPU-resident weights plus a 41 GB N-gram table in host RAM, which comes to about 114 GB of a 128 GB machine that also has to hold the OS, the KV cache and the vision encoder. FP8 needs 39.7 GB plus 20.5 GB. It's block-quantised (128×128, dynamic activations) with the sensitive layers left unquantised, and vLLM's recipe ships a DGX Spark preset for exactly this checkpoint.
- **Why vLLM.** Qwen's model card points at vLLM and SGLang. vLLM published a day-one `qwen4` image with an arm64 build, a GB10 preset, MTP speculative decoding, Qwen4 tool and reasoning parsers, prefix caching and an OpenAI-compatible server in one container. Nothing needs compiling on the Spark.
- **Why these numbers.** Port 8888, 131K context and 3 slots match the server it replaced, so every client only had to change the model id. `0.75` memory utilisation and an FP8 KV cache are vLLM's own GB10 settings: GPU and CPU share memory, so the host needs its 20 GiB.
- **Why a watchdog and a pause file.** Our house rule is to stop GPU work at 85 C or when free memory drops under about 12.4 GiB. During the 57 GiB weight download the old watchdog did exactly that and stopped the old server (MemAvailable hit 12,411 MiB). So the download script now pauses the watchdog, and the recipe tells you to download before you touch anything that's running.

The long version, with every option we considered, is in [`docs/DECISIONS.md`](docs/DECISIONS.md).

## Quick start

You need a DGX Spark (or another GB10 box) with Docker, the NVIDIA Container Toolkit, about 70 GB of free disk and the `hf` CLI (`pipx install huggingface_hub`). Nothing else may be listening on port 8888.

```bash
# 0. Get the recipe
git clone https://github.com/smfworks/qwen4-dgx-spark.git && cd qwen4-dgx-spark

# 1. Read-only preflight. Fix anything marked FAIL first.
scripts/check-host.sh

# 2. Image (about 27 GB, pinned digest) and model (57 GiB, pinned revision, verified offline)
scripts/pull-image.sh
scripts/download-model.sh

# 3. Start it and wait until it answers (about 3.5 minutes)
scripts/run-server.sh

# 4. Prove it works: chat, reasoning, 13K-token recall, tools, vision, 3-way concurrency (about 15 s)
python3 scripts/smoke-test.py

# 5. Optional: start at boot with the watchdog (system units, needs sudo)
scripts/install-services.sh --enable --start
```

Then it's an OpenAI-compatible endpoint at `http://<spark-host>:8888/v1`:

```bash
curl -s http://127.0.0.1:8888/v1/chat/completions -H 'Content-Type: application/json' -d '{
  "model": "Qwen/Qwen4-35B-A3B-FP8",
  "messages": [{"role": "user", "content": "Say hello in five words."}],
  "reasoning_effort": "none",
  "max_tokens": 100
}'
```

```python
from openai import OpenAI
client = OpenAI(base_url="http://<spark-host>:8888/v1", api_key="none")   # the server checks no key
r = client.chat.completions.create(
    model="Qwen/Qwen4-35B-A3B-FP8",
    messages=[{"role": "user", "content": "Plan a three-step refactor of a CLI tool."}],
    reasoning_effort="high",            # xhigh | high | low | none ("medium" is rejected with HTTP 400)
)
print(r.choices[0].message.content)
```

Every setting lives in `~/.config/qwen4-spark/qwen4-spark.env` (see [`config/qwen4-spark.env.example`](config/qwen4-spark.env.example)). The defaults in [`scripts/common.sh`](scripts/common.sh) are our live values.

## How it fits together

```
 clients: Hermes Agent, curl, IDE agents, OpenAI SDKs
        |
        v   http://<spark-host>:8888/v1   (host network, no API key: private network only)
 +--------------------------------------------------------------------+
 | docker container  qwen4-35b-a3b-fp8   (restart: unless-stopped)     |
 |   image vllm/vllm-openai:qwen4 @ sha256:63a160da...d286 (arm64)     |
 |   vllm serve <pinned snapshot>  --served-model-name Qwen/...-FP8    |
 |     - FP8 weights (37.4 GiB GPU side), N-gram table offloaded to CPU |
 |     - FP8 KV cache, 19.1 GiB pool = 1.2M tokens, prefix caching      |
 |     - 131,072 context x 3 sequences, MTP 3 draft tokens              |
 |     - qwen4 tool + reasoning parsers, vision encoder on              |
 |   mounts: ~/.cache/huggingface  -> /root/.cache/huggingface          |
 |           ~/.cache/vllm-qwen4   -> /root/.cache/vllm                 |
 +--------------------------------------------------------------------+
        ^ docker start at boot (refuses if the old server or anything else holds :8888)
        |   qwen4-spark.service            (oneshot, runs scripts/run-server.sh --boot)
        ^ docker stop at >= 85 C or < 12,700 MiB MemAvailable (pause file honoured)
            qwen4-spark-watchdog.service   (runs scripts/watchdog.sh)
```

### The `docker run`, flag by flag

`scripts/run-server.sh --print-cmd` prints the exact command for your settings. With the defaults it's this:

| Flag | Why |
|---|---|
| `--restart unless-stopped` | Comes back after a crash or reboot, but stays down after a deliberate `docker stop` (which is what the watchdog does). |
| `--network host` | Same port and address as the server it replaced; no Docker NAT in the path. |
| `--ipc host`, `--ulimit memlock=-1:-1`, `--ulimit stack=67108864:67108864` | Shared memory and locked-memory limits for the CUDA and NCCL runtime, carried over from the previous container. |
| `--gpus all` | The GB10 through the NVIDIA Container Toolkit. |
| `-v ~/.cache/huggingface:/root/.cache/huggingface` | The model cache. Mounted read-write, as it runs; read-only also works because of `HF_HUB_OFFLINE=1`. |
| `-v ~/.cache/vllm-qwen4:/root/.cache/vllm` | vLLM's compile and kernel caches, kept between restarts. |
| `-e VLLM_ENGINE_READY_TIMEOUT_S=1800` | vLLM's known DGX Spark issue: the first start after a download can take longer than the default 600 s. |
| `-e HF_HUB_OFFLINE=1` | Never touch the network at start. The model is a pinned local snapshot. |
| `<snapshot path>` | `/root/.cache/huggingface/hub/models--Qwen--Qwen4-35B-A3B-FP8/snapshots/4d35041f…`: a fixed revision, not "latest". |
| `--served-model-name Qwen/Qwen4-35B-A3B-FP8` | The id clients send. Matches the Hub name, so nobody has to guess. |
| `--host 0.0.0.0 --port 8888` | Same endpoint as before. There's no API key, so this belongs on a private network. |
| `--trust-remote-code` | The checkpoint ships its own tokenizer and processor code (`tokenization_qwen4.py`, `processing_qwen4.py`). Pinning the revision pins that code. |
| `--enable-prefix-caching` | Agents resend long system prompts. Cached prefixes skip prefill. |
| `--tensor-parallel-size 1` | One GPU. |
| `--max-model-len 131072` | Parity with the previous server and with client configs. The model supports 1,048,576. |
| `--max-num-seqs 3` | Three concurrent requests (parity again). 60-67 tok/s aggregate. |
| `--kv-cache-dtype fp8` | NVFP4 KV, which the model was trained for, isn't supported on SM121 (GB10). FP8 is the recipe's GB10 setting. |
| `--attention-config.indexer_kv_dtype fp8` | FP8 cache for the sparse-attention indexer, as in the recipe. |
| `--gpu-memory-utilization 0.75` | Unified memory: keeps about 20 GiB for the OS and everything else. |
| `--disable-flashinfer-autotune` | Faster startup. The recipe notes it costs some prefill speed; we kept it. |
| `--enable-auto-tool-choice --tool-call-parser qwen4` | Structured `tool_calls` in responses. |
| `--reasoning-parser qwen4` | Thinking goes to `reasoning_content`; the answer stays in `content`. |
| `--speculative-config '{"method":"mtp","num_speculative_tokens":3,"index_share_for_mtp_iteration":true}'` | The model's own MTP head drafts 3 tokens per step (the recipe's default). |

## Hermes Agent and other clients

[`hermes/config.snippet.yaml`](hermes/config.snippet.yaml) has the provider block our Hermes Agent (v0.23.6) uses for this server, plus the settings to make it a profile's primary model. Two things matter:

1. `model:` must be exactly `Qwen/Qwen4-35B-A3B-FP8`, and `context_length: 131072`.
2. **Reasoning effort.** This server accepts `xhigh`, `high`, `low` and `off`/`none`. Hermes' default `medium` gets **HTTP 400**: `unsupported reasoning_effort value: 'medium'`. Set `agent.reasoning_overrides` for the model to `high`, or set `reasoning_effort: high` in the profile. The smoke test checks this behaviour on your server.

Sampling: the server applies the checkpoint's thinking-mode defaults (`temperature 1.0, top_p 0.95, top_k 20`). With thinking off, Qwen recommends `temperature 0.7, top_p 0.8, top_k 20, presence_penalty 1.5`.

## Verification

| Check | How | Pass looks like |
|---|---|---|
| Host ready | `scripts/check-host.sh` | `RESULT: ready` |
| Image | `scripts/pull-image.sh --check` | `arch=arm64` and `digest matches the tested one` |
| Model intact (fast) | `scripts/download-model.sh --verify-only` | `MODEL OK (quick): 55 files, 33 shards, 56.1 GiB` |
| Model intact (every byte) | `scripts/download-model.sh --verify-only --full` | `MODEL OK (full): … 55 hashed, 0 not hashed` (about 90 s) |
| Same command as ours | `scripts/run-server.sh --print-cmd` | identical to `tests/golden/live-docker-run.txt` apart from your home path |
| Server up | `scripts/run-server.sh --status` | `(running)` and `api: up on port 8888` |
| Behaviour | `python3 scripts/smoke-test.py` | `ALL PASSED: models, chat, reasoning, efforts, long, tools, vision, concurrency` |
| Speed | `python3 scripts/bench.py` | numbers within a few tok/s of [`docs/BENCHMARKS.md`](docs/BENCHMARKS.md) |
| Watchdog sees sensors | `scripts/watchdog.sh --once` | GPU temperature, MemAvailable, pause-file state |
| Boot units | `systemctl is-enabled qwen4-spark qwen4-spark-watchdog` | `enabled` twice |
| Repo's own tests (no GPU) | `tests/run-all.sh` | `ALL CHECKS PASSED` |

## What was tested, and how

- **Static:** `bash -n` and `shellcheck` (0.11, clean) on every script, `py_compile` on the Python.
- **GPU-free test suite** (`tests/`, 113 checks, plus a `systemd-analyze verify` of the rendered units where systemd is running): fake `docker`, `nvidia-smi`, `ss`, `curl`, `systemctl` and `hf` drive every script through its success and failure paths. That covers the golden `docker run`, create/start/recreate/boot, conflict and port-collision refusals, the watchdog tripping at 85 C and below 12,700 MiB but not at 84 C or 12,700 MiB, the pause file, fail-safe on unreadable sensors, offline hash verification catching corrupted shards, the download pausing and un-pausing the watchdog, rollback, and unit rendering.
- **On our live Spark (5 Dec 2026), read-only:** `check-host.sh` → `RESULT: ready`; `pull-image.sh --check` → digest matches; `run-server.sh --print-cmd` matched the running container's vLLM arguments exactly (29 of 29) and its environment; `download-model.sh --verify-only --full` → every one of 55 files hashed OK; `watchdog.sh --once`; `smoke-test.py` → all 8 passed; `bench.py` → the numbers in `docs/BENCHMARKS.md`.
- **Not run on our box:** a fresh `docker pull` and `hf download` with these scripts (the box already had both; the originals were done by hand on 4 Dec with the same tag and repo), `run-server.sh` actually creating or recreating the container, the two systemd units, a reboot, a real watchdog trip, the rollback script, context above 131K, the Rust frontend, and Hermes routing a primary-model turn to this server.

## Known gaps on our box

We're publishing the clean version of the recipe. Our own Spark isn't fully there yet, as of 5 December 2026:

- **Boot collision.** The previous server's boot unit is still enabled and runs `docker start` on the old container at boot. The new container also starts at boot (`unless-stopped`). After a reboot both would try to hold port 8888 and the unified memory. The recipe's fix is `scripts/install-services.sh --disable-unit <old-unit> --enable`, which disables the old unit and installs a boot unit that refuses to start while a listed conflict container is running. **Not yet applied on our Spark.**
- **No watchdog on the new container.** The old watchdog unit only knows the old container's name. It exited after stopping that container on 4 Dec, and at boot it would wait for the old container. The recipe's `qwen4-spark-watchdog.service` watches the new container. **Not yet installed on our Spark.**
- **Clients.** Our Hermes provider blocks for the Spark point at the new model id, but no profile on our main workstation uses it as the primary model yet, and two profiles set `reasoning_effort: medium`, which this server would reject if they were pointed at it. Other clients weren't audited.

## Honest caveats

- **No API authentication.** vLLM runs without `--api-key` and binds `0.0.0.0`. Keep the Spark on a private network (a tailnet or LAN) and never forward the port. To add a key, append `--api-key <key>` through `EXTRA_VLLM_ARGS` and give it to your clients.
- **Only 20 GiB of headroom.** With the model loaded, MemAvailable sits around 20.8 GiB against a 12.4 GiB floor. A large download, a second model or a big build on the same box can trip the watchdog. Pause it deliberately (`touch ~/.config/qwen4-spark/watchdog.pause`), or better, don't do those things while it's serving.
- **A trip leaves the model down.** That's on purpose: a person looks at why. After a trip, start the container (`scripts/run-server.sh`) and then the watchdog (`sudo systemctl start qwen4-spark-watchdog`).
- **The image tag moves.** `vllm/vllm-openai:qwen4` can be rebuilt. `pull-image.sh` pulls the tested digest and fails `--check` if your local image differs.
- **`--trust-remote-code` runs code from the model repo.** The revision is pinned, and `verify-model.py` checks every file against the hashes the Hub published, but read the Python files if that matters to you.
- **One machine.** Everything was measured on one DGX Spark. Other GB10 boxes should behave the same but weren't tested.
- **Speculative decoding speed depends on the text.** MTP acceptance varies, so single-request decode ranges from 34 tok/s (long prose) to 47 tok/s (short reasoning answers).

## Repository layout

```
README.md                         this file
AGENTS.md                         numbered runbook for coding agents (checks + stop conditions)
assets/hero.png                   hero graphic
config/qwen4-spark.env.example    every setting, with our values
scripts/common.sh                 shared defaults (= our live values)
scripts/check-host.sh             read-only preflight
scripts/pull-image.sh             pull the pinned image digest, check arch and digest
scripts/download-model.sh         hf download of the pinned revision, pauses the watchdog, verifies
scripts/verify-model.py           offline hash check of the HF cache snapshot (quick / full)
scripts/run-server.sh             create / start / recreate the container; --print-cmd; --boot
scripts/watchdog.sh               85 C / 12,700 MiB watchdog (pause-file aware)
scripts/smoke-test.py             8 behaviour checks against the live API
scripts/bench.py                  the benchmark we ran
scripts/rollback.sh               stop Qwen4, bring the previous container back
scripts/install-services.sh       install scripts, config and the two system units
systemd/*.service.in              unit templates
hermes/config.snippet.yaml        Hermes Agent provider + primary-model config
docs/DECISIONS.md                 every decision point, options, what we chose and why
docs/BENCHMARKS.md                measurements, method, raw output
docs/TROUBLESHOOTING.md           symptoms and fixes
tests/                            GPU-free test suite (tests/run-all.sh)
```

## Credits

[Qwen](https://qwenlm.github.io/) for the model and the FP8 checkpoint (Apache-2.0), the [vLLM](https://github.com/vllm-project/vllm) project for the `qwen4` image and the [Qwen4-35B-A3B recipe](https://recipes.vllm.ai/Qwen/Qwen4-35B-A3B) with its DGX Spark preset, NVIDIA for the DGX Spark and its container toolkit, [Hugging Face](https://huggingface.co) for the Hub and `hf`, and [Hermes Agent](https://github.com/NousResearch/hermes-agent). Sister recipe: [qwen4-strix-halo](https://github.com/smfworks/qwen4-strix-halo) (the same model at Q8 on AMD Strix Halo with llama.cpp). This recipe is by [SMF Works](https://github.com/smfworks) and is MIT licensed; the model and the image it downloads keep their own licenses.
