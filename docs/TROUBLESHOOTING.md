# Troubleshooting

Find the symptom, apply the fix, and re-run the check you were on. Unless a fix says otherwise, it doesn't touch the model files.

## Preflight (`scripts/check-host.sh`)

| Symptom | Cause | Fix |
|---|---|---|
| `FAIL CPU architecture is x86_64` | Not a Spark/GB10 (arm64) machine | This recipe is for the DGX Spark. vLLM's recipe has presets for other GPUs. |
| `FAIL nvidia-smi missing or not working` | Driver not loaded, or the GPU is in a bad state after a crash | `sudo systemctl restart nvidia-persistenced`, or reboot. Check `dmesg | grep -i nvrm`. |
| `FAIL docker not reachable as <user>` | User not in the `docker` group | `sudo usermod -aG docker $USER`, then log out and back in. |
| `FAIL NVIDIA Container Toolkit not found` | Toolkit missing (DGX OS ships it) | Install `nvidia-container-toolkit`, then `sudo nvidia-ctk runtime configure --runtime=docker && sudo systemctl restart docker`. |
| `FAIL port 8888 is in use by something else` | Another server (often the previous model) holds the port | Find it: `docker ps`, `sudo ss -ltnp 'sport = :8888'`. Ask before stopping it (AGENTS.md step 7). |
| `FAIL conflicting container … is running` | A container in `CONFLICT_CONTAINERS` is up | Same as above: ask, then `docker update --restart=no <name> && docker stop <name>`. |
| `FAIL memory … GiB total` | Not a 128 GB machine | The FP8 build needs about 60 GB plus KV and headroom. It won't fit in 64 GB. |
| `FAIL GPU temperature … at or above` | The box is already hot | Let it cool. Check airflow; the Spark needs clear vents. |

## Image and download

| Symptom | Cause | Fix |
|---|---|---|
| `pull-image: … needs arm64` | Pulled an amd64-only tag or digest | Use the default (pinned multi-arch digest) or the `qwen4-arm64-cu132` tag. |
| `WARNING: digest differs from the tested one` | The `qwen4` tag was rebuilt since we tested | `scripts/pull-image.sh` (no flag) pulls the tested digest. Use `--tag` only on purpose. |
| `toomanyrequests` from Docker Hub | Anonymous pull rate limit | `docker login`, or wait and retry. |
| `download-model: 'hf' not found` | `huggingface_hub` CLI missing | `pipx install huggingface_hub` (or `uv tool install huggingface_hub`). |
| `You are sending unauthenticated requests to the HF Hub` | No `HF_TOKEN` | Harmless: the model is public. A token only raises rate limits. |
| `MODEL BAD … sha256 mismatch: <file>` | Corrupted or partial blob | Delete that blob (`readlink` the file in the snapshot to find it under `blobs/`) and run `scripts/download-model.sh` again. |
| The old server stopped during the download | A watchdog saw MemAvailable under its floor: page cache plus the loaded model | Expected if an unpaused watchdog is running (`docs/DECISIONS.md` D12). Download first, with this repo's watchdog paused (automatic) and other watchdogs stopped, or schedule it for when nothing is loaded. |

## Starting the server (`scripts/run-server.sh`)

| Symptom | Cause | Fix |
|---|---|---|
| `model snapshot not found` | Download not done, or a different `HF_CACHE_DIR` / `HF_REVISION` | Run `scripts/download-model.sh` with the same settings. |
| `container … stopped while starting` with `CUDA out of memory` or `No available memory for the cache blocks` | Something else holds unified memory (an old model, a big process) | Free it (`docker ps`, `nvidia-smi`, `free -g`). Don't raise `GPU_MEMORY_UTILIZATION` above 0.75 to compensate. |
| `engine input registration timed out after 600s` | First start after a download is slow on the Spark (known issue) | `VLLM_ENGINE_READY_TIMEOUT_S=1800` is already set. If you changed it, put it back. NVIDIA's known-issues page also suggests flushing the page cache first. |
| `unsupported … kv_cache_dtype nvfp4` (or a kernel error at warm-up) | NVFP4 KV cache requested on GB10 | Keep `KV_CACHE_DTYPE=fp8`. |
| `Address already in use` in the container log | Port taken between the check and the start | `scripts/run-server.sh --status`, find the other listener, ask before stopping it. |
| Settings changed but nothing different happens | `docker start` reuses the container's original arguments | `scripts/run-server.sh --recreate`. |
| Warnings about a slow tokenizer, `sam2_video`, `cap_pixels_per_frame` or the 2048 scheduled-token cap | Normal for this image and model | Ignore them; they were all present on our working server. |

## Using it

| Symptom | Cause | Fix |
|---|---|---|
| HTTP 400 `unsupported reasoning_effort value: 'medium'` | The client sent `medium` (Hermes' default) | Use `high`, `low`, `xhigh` or `none`. In Hermes, set `agent.reasoning_overrides` (`hermes/config.snippet.yaml`). |
| HTTP 404 `The model … does not exist` | Wrong model id | Use exactly `Qwen/Qwen4-35B-A3B-FP8` (`curl http://<spark-host>:8888/v1/models`). |
| Answers are long thoughts with empty `content` | `max_tokens` too small for thinking | Raise `max_tokens`, lower `reasoning_effort`, or send `reasoning_effort: none`. |
| The model refuses to repeat a "secret" or "code" from a long prompt | Safety tuning treats it as prompt injection | Expected. Our first recall test hit this; the smoke test now uses a neutral fact. |
| No `tool_calls`, a JSON blob in `content` instead | Tool parser flags missing | Keep `--enable-auto-tool-choice --tool-call-parser qwen4` (they're in the default command). |
| Slow first answer to a long agent prompt, fast after | Prefix cache warming | Expected. Later turns reuse the cached prefix. |
| Requests queue up | More than 3 at once (`--max-num-seqs 3`) | Expected. Raise `MAX_NUM_SEQS` and `--recreate` if you need more and can accept lower per-request speed. |

## Watchdog and boot

| Symptom | Cause | Fix |
|---|---|---|
| Model stopped and `journalctl -u qwen4-spark-watchdog` shows `BREACH` | 85 C or MemAvailable under 12,700 MiB | Find the cause (`tail ~/.local/log/qwen4-spark/watchdog.log`), fix it, then `scripts/run-server.sh` and `sudo systemctl start qwen4-spark-watchdog`. |
| `BREACH no GPU temperature for 5 readings` | `nvidia-smi` stopped answering | Check the driver (`nvidia-smi`), then start again. |
| `PAUSED would stop` lines in the log | The pause file exists | Remove it when your big copy is done: `rm ~/.config/qwen4-spark/watchdog.pause`. |
| `qwen4-spark.service` failed at boot with `conflicting container` | The old server came up first (its own boot unit or `--restart always`) | `scripts/install-services.sh --disable-unit <old-unit>` and `docker update --restart=no <old-container>`. |
| Watchdog unit restarting every 30 s | The container isn't running, so the watchdog gives up after 6 minutes and systemd retries | Start the server, or `sudo systemctl stop qwen4-spark-watchdog` while it's deliberately down. |
| Two servers after a reboot (our box today) | The old boot unit still enabled | See the README's known gaps. The fix is the one two rows up. |

## Rolling back

`ROLLBACK_CONTAINER=<old-container> scripts/rollback.sh --dry-run` shows the four docker commands it would run. Without `--dry-run` it runs them and waits for the old server's API. It never deletes either container. If `qwen4-spark.service` is enabled, it tells you to disable it, so a reboot doesn't undo the rollback. Clients must switch their model id back to the old server's name.
