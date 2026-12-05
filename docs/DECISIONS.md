# Decisions

Every choice we made standing up Qwen4-35B-A3B on our DGX Spark on 4 December 2026: what the options were, what we picked, and why. Where a choice is a house rule rather than a technical necessity, it says so. All times are US Eastern.

## Context: what was there before

The Spark was already serving a model to our agents: the previous-generation Qwen3.8-Flash-Next (an NVFP4 build) in a third-party runtime container named `qwen38-flash-next-tf`. It ran on host network port 8888 with 131,072 context, 3 parallel requests, an FP8 KV cache and vision, under restart policy `unless-stopped`. A systemd unit started it at boot, and a second unit ran a thermal/memory watchdog for it. Clients (Hermes Agent profiles and other tools) called `http://<spark-host>:8888/v1`.

The goal: replace it with Qwen4-35B-A3B at the highest quality the box can hold, without breaking clients, and with a way back.

## D1. Which build of the model

| Option | Size | Verdict |
|---|---|---|
| `Qwen/Qwen4-35B-A3B` (BF16) | 72.7 GB GPU-resident weights + 41 GB N-gram table in host RAM, so about 114 GB | **No.** It doesn't fit next to the OS, the KV cache and the vision encoder in 128 GB of unified memory (121 GiB visible). |
| **`Qwen/Qwen4-35B-A3B-FP8`** (official) | 39.7 GB + 20.5 GB, so about 60 GB (56.1 GiB on disk) | **Chosen.** |
| Community 4-bit builds (GGUF, AWQ, NVFP4 re-quants) | 20-30 GB | Not chosen: unofficial, and a bigger quality trade than FP8. |

**Why FP8:** it's the only official build that fits, and it stays close to BF16. Weights are block-quantised (128×128 blocks, dynamic per-token activation scales), and the embeddings, `lm_head`, the linear-attention projections, the router gates and the shared experts stay unquantised (see `modules_to_not_convert` in its `config.json`). vLLM's recipe lists the DGX Spark (GB10) as a supported target for this exact checkpoint. We pinned revision `4d35041fcd017a5608bd83bb65388757919d029c` so the files, including the remote code, can't change underneath us.

## D2. Which runtime

| Option | Verdict |
|---|---|
| **vLLM, official `vllm/vllm-openai:qwen4` image** | **Chosen.** |
| SGLang | Recommended by the model card too, with a cookbook. Not tried; vLLM had the GB10 preset ready. |
| llama.cpp with a GGUF | It's what our sister recipe uses on AMD Strix Halo, but there you'd be using a community quant instead of the official FP8, with no FP8 Blackwell kernels. |
| The previous third-party runtime | Built for the old model family; no Qwen4 support when we did this. |
| Building vLLM from source on the Spark | Unnecessary: the image ships an arm64 build with CUDA 13.2. |

**Why vLLM:** a day-one Qwen4 image with an arm64 variant, MTP speculative decoding, Qwen4-specific tool and reasoning parsers, prefix caching, a vision path and an OpenAI-compatible API, all in one container. The recipe page has a DGX Spark preset and a known-issues note for it. Nothing has to be compiled on the box.

## D3. Which image tag, and pinning

We first pulled `vllm/vllm-openai:qwen4-arm64-cu132`, then the multi-arch `vllm/vllm-openai:qwen4`. On the Spark the latter resolves to the same arm64 image, and it's what the container runs (`linux/arm64`, 26.7 GB, built 2026-12-03, vLLM `0.1.dev26393+gf247de72b`). Tags get rebuilt, so the recipe pulls the **repo digest** `sha256:63a160daa7b2c7eac713d2097c6d84d52d4ccf9a935788acdd610a563d39d286` and tags it locally (`scripts/pull-image.sh`). `--tag` gets you the moving tag if you want newer builds.

## D4. KV cache precision: FP8

Qwen4 was trained with quantisation-aware training for an **NVFP4** KV cache, and the general vLLM recipe uses `--kv-cache-dtype nvfp4`. NVFP4 KV isn't supported on SM121 (the GB10), so the recipe's GB10 preset uses **FP8**, and so do we. The sparse-attention indexer cache is FP8 too (`--attention-config.indexer_kv_dtype fp8`). vLLM logs a generic warning that FP8 KV "may cause accuracy drop without a proper scaling factor". Our smoke test's 13K-token recall and reasoning checks pass, but we haven't run a formal accuracy evaluation.

## D5. Memory split: `--gpu-memory-utilization 0.75`

The Spark's GPU and CPU share one 128 GB pool. vLLM sizes itself from a fraction of that pool, so whatever it takes, the OS, Docker, the N-gram table offload and everything else on the box can't use. The recipe's GB10 preset is 0.75, and we kept it. In practice vLLM capped itself at 91.27 GiB, used 70.66 GiB for weights and non-torch memory, and got a 19.13 GiB KV pool (1,208,605 tokens). MemAvailable while serving is about **20.8 GiB**, comfortably above our 12.4 GiB floor (D11). vLLM's own log suggests `--kv-cache-memory` as an exact alternative. We didn't need it.

## D6. Context length: 131,072 (not `auto`, not 1M)

The model supports 1,048,576 tokens and the recipe uses `--max-model-len auto`. We pinned **131,072** because:
- it's what the previous server offered, so every client config (`context_length: 131072` in Hermes) stayed valid;
- it's what our agents need today.

It isn't a memory limit. The 1.2M-token KV pool could hold 9.2 requests of 131K each, so raising it later is a settings change (`MAX_MODEL_LEN`, then `run-server.sh --recreate`). Larger values weren't tested.

## D7. Concurrency: `--max-num-seqs 3`

The recipe defaults to 256 sequences, which is a throughput setting for datacenter GPUs. Ours is a small, single-user agent box. We kept **3**, the previous server's parallelism, because our agents run up to three requests at once and each one should stay fast. Measured: 3 simultaneous streams total 57-67 tok/s, each at 24-27 tok/s. A single request runs at 34-47 tok/s.

## D8. Speculative decoding: MTP, 3 draft tokens

The checkpoint has a built-in multi-token-prediction head, and the recipe drafts 3 tokens with `index_share_for_mtp_iteration`. We used it unchanged. vLLM warns that drafting more than one token reuses the same MTP layer and can lower acceptance, and that the scheduler budget was capped at 2,048 tokens because of the draft slots. We didn't tune either. `NUM_SPECULATIVE_TOKENS` is a setting if you want to experiment.

## D9. Same port, same address, new model id

We kept **host networking on port 8888 bound to 0.0.0.0**, exactly like the old server, so clients only had to change one string: the model id. We set `--served-model-name Qwen/Qwen4-35B-A3B-FP8` to the Hugging Face id so nobody has to guess it. The cost is no API key on an all-interfaces bind, so it belongs on a private network (see the README's caveats).

## D10. Keep the old server, stopped, for rollback

We didn't delete anything. The old container was stopped (as it happened, by its own watchdog; see D12) and left in place with its image and model files. We saved its full `docker inspect`, a reconstructed `docker run`, and a rollback script. `scripts/rollback.sh` is the generic version: it stops the Qwen4 container with restart policy `no` and starts the old one with `unless-stopped`, deleting nothing in either direction. We haven't run it on our box, because we haven't needed to roll back.

## D11. Safety rules: 85 C and about 12.4 GiB free (house rules)

These are our own standing rules for every GPU machine, not vLLM requirements: **stop GPU work at 85 C**, and **keep MemAvailable above about 12.4 GiB** (12,700 MiB in the scripts). On a unified-memory box, running out of memory takes down everything, not just the model. The watchdog checks both every 3 seconds and runs `docker stop` on a breach. It leaves the model down until a person looks, and it fails safe: five unreadable temperature readings in a row also stop the container. Measured headroom: 64 C peak (during warm-up) and about 20.8 GiB available while serving.

## D12. The download lesson: pre-download, or pause the watchdog

While the 57 GiB of weights downloaded (13:52-14:02), the old model was still loaded and holding about 94 GiB. The download's page cache squeezed what was left. MemAvailable fell from about 19.7 GiB to 12,411 MiB, and at 13:56:30 the old watchdog did its job: it stopped the old server, four minutes into the download and before the new one was ready. Clients saw an outage of about 17 minutes instead of about 4.

What the recipe does about it:
- `download-model.sh` creates the watchdog **pause file** for the duration of the download (the watchdog keeps logging but won't stop anything) and removes it afterwards, even on failure.
- `AGENTS.md` downloads (step 5) **before** stopping the old server (step 7), and tells the agent to check for other watchdogs that the pause file doesn't cover.
- The better option, if you can schedule it: download while nothing big is loaded, or onto a box where the extra page cache doesn't matter.

## D13. Startup environment and container flags

- `HF_HUB_OFFLINE=1` plus the local snapshot path: the server never contacts the Hub at start, and it always loads the pinned revision.
- `VLLM_ENGINE_READY_TIMEOUT_S=1800`: the recipe's known DGX Spark issue, where the first start after a download can exceed vLLM's default 600 s readiness timeout. Ours took about 3.5 minutes, so the setting is insurance.
- `--disable-flashinfer-autotune`: from the recipe, for faster startup. It costs some prefill speed, and we accepted that (prefill is still about 3,600 tok/s).
- `--ipc host`, `--ulimit memlock=-1:-1`, `--ulimit stack=67108864:67108864`: carried over from the previous container's setup for CUDA shared memory and pinned memory.
- We did **not** use the recipe's `--privileged` or `-p 8000:8000` (host networking covers ports, and nothing needed privileged mode), nor `VLLM_USE_RUST_FRONTEND=1`. The Rust frontend is marked experimental, and we stayed on the default Python frontend. Untested.
- The two cache directories are mounted read-write, as on our box. The model mount could be read-only (the old container mounted it `:ro`).

## D14. Vision stays on

The model is multimodal, and vLLM keeps the vision encoder unless you pass `--language-model-only`. We kept it: the encoder cache costs about 0.06 GiB taken from the KV pool, and some of our agents send screenshots. The smoke test sends a generated image. To run text-only, add `--language-model-only` through `EXTRA_VLLM_ARGS`.

## D15. Reasoning and sampling defaults

- With `--reasoning-parser qwen4`, thinking goes to `reasoning_content`. The server accepts `reasoning_effort` values `xhigh`, `high`, `low` and `off` (and `none`). **`medium` is rejected with HTTP 400.** Clients that send `medium` by default, such as Hermes Agent, need an override (`hermes/config.snippet.yaml`). The smoke test checks this.
- vLLM applies the checkpoint's `generation_config.json` (thinking-mode sampling: temperature 1.0, top_p 0.95, top_k 20). With thinking off, clients should send Qwen's non-thinking values (temperature 0.7, top_p 0.8, top_k 20, presence_penalty 1.5), which the smoke test and benchmark do.

## D16. Boot and supervision design (the clean version)

On our box the new container comes back at boot only through Docker's `unless-stopped` policy, while the old boot unit still runs `docker start` on the old container (see the README's known gaps). The recipe does it properly:
- `qwen4-spark.service` (oneshot) waits for Docker and the GPU, then runs `docker start` on the container, or creates it if it's missing. It **refuses** to start while any `CONFLICT_CONTAINERS` entry is running, or while anything else listens on the port. A collision becomes a visible unit failure instead of two servers fighting over memory.
- `qwen4-spark-watchdog.service` watches the new container by name, with the D11 limits and the D12 pause file.
- `install-services.sh --disable-unit <old>` disables the old boot unit without stopping or deleting it.

Both units are rendered and checked by the test suite, and the scripts they run are tested, but **neither unit has been installed or booted on our Spark yet**.
