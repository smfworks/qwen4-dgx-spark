# AGENTS.md: stand up Qwen4-35B-A3B-FP8 on an NVIDIA DGX Spark

You are a coding agent. This file is a runbook. Do the steps in order and run the check after each one. **Stop at the first check that fails**, look it up in `docs/TROUBLESHOOTING.md`, and report to your human what it printed. Don't skip checks, don't improvise around a failure, and don't claim success without the final report in step 12.

The result is the setup on our own DGX Spark: vLLM's `qwen4` container serving `Qwen/Qwen4-35B-A3B-FP8` on port 8888 with 131K context, 3 concurrent requests, MTP, tools, reasoning and vision, started at boot, with a watchdog. Why each setting is what it is: `docs/DECISIONS.md`.

## Ground rules

1. **Ask your human before** anything that stops, removes or replaces a running model server, uses `sudo`, or changes another service. Steps 7, 10 and 11 say where.
2. **Safety limits are not optional.** Stop GPU work at 85 C, and keep MemAvailable above 12,700 MiB (about 12.4 GiB). If `nvidia-smi` shows 85 C or more at any point, stop the container (`docker stop qwen4-35b-a3b-fp8`) and report.
3. **Never print secrets.** `HF_TOKEN` is optional (the model is public). If your human gives you one, export it in the environment; don't echo it or write it into files in this repo.
4. **Don't edit the scripts to make a check pass.** Change settings in `~/.config/qwen4-spark/qwen4-spark.env` instead, and say which ones you changed.
5. Run every command from the repo root (`cd qwen4-dgx-spark`).

## Step 0: get the repo

```bash
git clone https://github.com/smfworks/qwen4-dgx-spark.git && cd qwen4-dgx-spark
tests/run-all.sh
```

**Check:** the last line is `ALL CHECKS PASSED`. These tests use fakes only; they touch no GPU, container or service. If `shellcheck` isn't installed that part is skipped, which is fine.
**Stop if:** any test prints `FAIL`.

## Step 1: preflight (read-only)

```bash
scripts/check-host.sh
```

**Check:** the last line is `RESULT: ready`. Expected `OK` lines: `CPU architecture aarch64`, `GPU: NVIDIA GB10, …`, `memory 121 GiB total` (or close), `docker … reachable`, `NVIDIA Container Toolkit present`, and either `port 8888 free` or `port 8888 in use by qwen4-35b-a3b-fp8`.
**Stop if:** there's any `FAIL`. Common ones:
- `port 8888 is in use by something else`: another server (often a previous model) holds the port. Don't stop it yourself. Ask your human, and go to step 7 when they agree.
- `docker not reachable`: the user isn't in the `docker` group (`sudo usermod -aG docker $USER`, then log in again; this needs your human).
- `memory … GiB total` FAIL: this isn't a 128 GB machine. The FP8 build won't fit; stop.

A `WARN` that the GPU isn't a GB10 means you're off the tested path. Tell your human before continuing.

## Step 2: settings

```bash
mkdir -p ~/.config/qwen4-spark
cp -n config/qwen4-spark.env.example ~/.config/qwen4-spark/qwen4-spark.env
```

Edit `~/.config/qwen4-spark/qwen4-spark.env` only if your human asks for something different. In particular:
- `CONFLICT_CONTAINERS`: set it to the name of any older model container on this box (`docker ps -a`). The example has ours, `qwen38-flash-next-tf`. If there isn't one, set it to `""`.
- `PORT`: keep `8888` unless something else must keep that port.

**Check:** `scripts/run-server.sh --print-cmd` prints a `docker run` list ending in `--speculative-config` and the MTP JSON. Compare it with `tests/golden/live-docker-run.txt`. It should be identical apart from the home directory in the two `-v` lines (and anything you deliberately changed).

## Step 3: tools

```bash
command -v hf || pipx install huggingface_hub     # or: uv tool install huggingface_hub
hf version
```

**Check:** `hf version` prints a version.

## Step 4: pull the image (about 27 GB)

```bash
scripts/pull-image.sh
```

**Check:** the output ends with `arch=arm64 size=26.7 GB` and `digest matches the tested one (sha256:63a160da…)`.
**Stop if:** `needs arm64` (wrong platform), or the pull fails (network or registry limits; retry once, then report).

## Step 5: download and verify the model (57 GiB)

**Before you start:** if another model server is running on this box, its memory plus the download's page cache can push MemAvailable under the floor. On our box that's exactly what made a watchdog stop the old server mid-download. `download-model.sh` pauses this repo's watchdog while it runs, but it can't pause watchdogs it doesn't know about. Tell your human if another watchdog service is active (`systemctl list-units --all '*watchdog*'`).

```bash
scripts/download-model.sh
```

It's resumable: if it's interrupted, run it again.
**Check:** the last line starts with `MODEL OK (quick): 55 files, 33 shards, 56.1 GiB`. For a byte-for-byte check (about 90 s on NVMe) run `scripts/download-model.sh --verify-only --full` and expect `MODEL OK (full): 55 files, 33 shards, 56.1 GiB, 55 hashed, 0 not hashed`.
**Stop if:** you see `MODEL BAD` (delete the reported blob under `~/.cache/huggingface/hub/models--Qwen--Qwen4-35B-A3B-FP8/blobs/` and re-run), or `GiB free` (not enough disk).

## Step 6: re-run the preflight

```bash
scripts/check-host.sh
```

**Check:** `RESULT: ready`, now with `image vllm/vllm-openai:qwen4 present (arm64)` and `model snapshot present`.

## Step 7: free the port (only if another server holds it; ask first)

If step 1 or 6 said port 8888 or a `CONFLICT_CONTAINERS` entry is in use, **ask your human** before stopping it. With their yes, record how to bring it back, then stop it:

```bash
docker inspect <old-container> > ~/old-container-inspect.json     # keep for rollback
docker update --restart=no <old-container>
docker stop <old-container>                                         # do NOT docker rm it
```

If the old server has its own systemd unit, step 10 disables it at boot. Don't remove anything.
**Check:** `scripts/check-host.sh` shows `port 8888 free` and the conflict container as `exited`.

## Step 8: start the server

```bash
scripts/run-server.sh
```

It creates the container, then waits (up to 30 minutes, typically about 3.5) until `/v1/models` answers. Watch the temperature in another shell while it warms up: `watch -n 5 nvidia-smi --query-gpu=temperature.gpu --format=csv`. We saw a 64 C peak during warm-up.
**Check:** it ends with `run-server: ready: {"object":"list","data":[{"id":"Qwen/Qwen4-35B-A3B-FP8", … "max_model_len":131072 …`.
**Stop if:** `stopped while starting` or `no answer after`. Read `docker logs --tail 80 qwen4-35b-a3b-fp8` and look the error up in `docs/TROUBLESHOOTING.md`.

## Step 9: smoke test

```bash
python3 scripts/smoke-test.py
```

**Check:** the last line is `ALL PASSED: models, chat, reasoning, efforts, long, tools, vision, concurrency`. Ours printed, for example, `PASS  long  13275 prompt tokens, reply 'LX-7731', 3.97s` and `PASS  concurrency  3 streams, 175 tokens in 3.1s`.
**Stop if:** any `FAIL`. Optional: `python3 scripts/bench.py` should land within a few tok/s of `docs/BENCHMARKS.md`.

## Step 10: boot unit and watchdog (needs sudo; ask first)

Ask your human before this step: it installs two system units and can disable an old one.

```bash
scripts/install-services.sh --enable --start
# if an older server has a boot unit that would also claim port 8888, disable it at boot too:
scripts/install-services.sh --disable-unit <old-unit>.service --enable --start
```

`--disable-unit` only disables. It never stops or deletes anything.
**Check:**

```bash
systemctl is-enabled qwen4-spark.service qwen4-spark-watchdog.service    # enabled, enabled
systemctl is-active qwen4-spark-watchdog.service                         # active
scripts/watchdog.sh --once                                               # temperature, MemAvailable, "pause file: … (absent)"
journalctl -u qwen4-spark-watchdog -n 5 --no-pager                       # "watching qwen4-35b-a3b-fp8 (stop if GPU >= 85 C …)"
```

If you disabled an old unit: `systemctl is-enabled <old-unit>` prints `disabled`.
**Stop if:** the watchdog isn't active, or the server unit failed (`journalctl -u qwen4-spark -n 30 --no-pager`).

## Step 11: point clients at it (optional; ask first)

For Hermes Agent, merge `hermes/config.snippet.yaml` into the config of each profile your human names. Back up each file first (`cp config.yaml config.yaml.bak-$(date +%Y%m%d)`). Use `<spark-host>` = the Spark's private hostname or IP. The two things that break clients:
- the model id must be exactly `Qwen/Qwen4-35B-A3B-FP8`;
- `reasoning_effort` must be `high`, `low`, `xhigh` or `none`. `medium` gets HTTP 400.

**Check:** a one-shot turn in that profile answers, and `docker logs --since 1m qwen4-35b-a3b-fp8 | grep -c 'POST /v1/chat/completions'` goes up.

## Step 12: final report

Report to your human, in this order:
1. The `check-host.sh` summary line and any WARN lines.
2. The `pull-image.sh` digest line and the `download-model.sh` `MODEL OK` line.
3. The `run-server.sh` ready line.
4. The full `smoke-test.py` output.
5. Whether the units are enabled, and any old unit you disabled.
6. The GPU temperature and MemAvailable from `scripts/watchdog.sh --once`.
7. Anything you changed in `qwen4-spark.env`, and anything you skipped.

## Operating it

| Task | Command |
|---|---|
| Status | `scripts/run-server.sh --status` |
| Logs | `docker logs -f --tail 50 qwen4-35b-a3b-fp8` |
| Stop (stays stopped) | `docker stop qwen4-35b-a3b-fp8` |
| Start again | `scripts/run-server.sh` then `sudo systemctl start qwen4-spark-watchdog` |
| Apply changed settings | `scripts/run-server.sh --recreate` (removes and recreates the container; the model files stay) |
| Pause the watchdog for a big copy | `touch ~/.config/qwen4-spark/watchdog.pause` … `rm ~/.config/qwen4-spark/watchdog.pause` |
| Roll back to the previous server | `ROLLBACK_CONTAINER=<old-container> scripts/rollback.sh --dry-run`, then without `--dry-run` |
| After a watchdog trip | `journalctl -u qwen4-spark-watchdog -n 20`, find the cause, then start again as above |

## Verifying changes to this repo

Run `tests/run-all.sh` and expect `ALL CHECKS PASSED`. If you change the `docker run` on purpose, update `tests/golden/live-docker-run.txt` in the same commit and say why in `docs/DECISIONS.md`.
