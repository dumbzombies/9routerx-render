# 9RouterX on Render (free tier)

A one-click, 512 MB‑class deployment of [9routerx](https://github.com/yanstd888/9routerx) — the AI API proxy gateway — built for Render's free web service.

[![Deploy to Render](https://render.com/images/deploy-to-render-button.svg)](https://render.com/deploy?repo=https://github.com/dumbzombies/9routerx-render)

---

## Why this is the lightest way to run it

* **No build toolchain.** The image is `debian:bookworm-slim` + the project's own static release binary (sha256‑pinned). No Go, no Bun, no Svelte build → deploys in well under a minute. Alpine would be smaller, but the published binary is glibc‑linked (≤ GLIBC_2.34), so musl can't run it.
* **No database install, no disk.** 9routerx uses embedded SQLite. The free plan has a throwaway filesystem, so `start.sh` recreates and re‑seeds the DB on every boot from env vars. Nothing to back up, nothing to drift.
* **Fits in 512 MB.** `GOMEMLIMIT=380MiB` + `GOGC=40` keeps the Go heap far from Render's OOM line (measured peak ≈ 434 MB with the cap vs ≈ 690 MB uncapped).
* **Usable on 0.1 CPU.** The gateway's default API‑key verifier is argon2id at m=64 MiB / t=3 ≈ 0.8 s of a full core *per request* — about 8 s of latency on a free instance. `start.sh` flips the seeded key to the project's plaintext row format (its own legacy/import path), which takes authenticated requests from ~800 ms to ~10 ms here. Your key is a 32‑char random string, so the trade is a non‑issue in practice.

Measured on the same binary: cold boot to serving ≈ 8 s, 10 ms hot request, ~55 rps at c=4 with a fast upstream.

## Deploy

1. Click **Deploy to Render** above (or *New → Blueprint* on `render.yaml`).
2. Fill in **`GATEWAY_KEY`** — the API key your clients will send. 32+ random chars, letters/digits `._-` only.
3. Optionally fill **`UPSTREAM_BASE_URL`** + **`UPSTREAM_API_KEY`** to have one upstream provider seeded automatically on every boot.
4. Apply. First build ≈ 60–90 s (54 MB binary download).

Then:

```bash
curl https://<your-service>.onrender.com/v1/chat/completions \
  -H "Authorization: Bearer $GATEWAY_KEY" \
  -H "Content-Type: application/json" \
  -d '{"model":"openai-compatible/gpt-4o-mini","messages":[{"role":"user","content":"ping"}]}'
```

Custom providers are addressed as `openai-compatible/<model>` (or `anthropic-compatible/<model>`) unless you add combos in the dashboard. `GET /v1/models` can come back empty on a freshly seeded instance — address the model explicitly rather than relying on discovery.

## Env vars

| Key | Required | Notes |
|---|---|---|
| `GATEWAY_KEY` | ✅ | Client-facing API key. `[A-Za-z0-9._-]{16,}` |
| `UPSTREAM_BASE_URL` | – | e.g. `https://api.openai.com/v1`, `https://openrouter.ai/api/v1` |
| `UPSTREAM_API_KEY` | – | key for that upstream (`none` if it needs none) |
| `UPSTREAM_KIND` | – | `openai` (default) or `anthropic` |
| `INITIAL_PASSWORD` | – | dashboard password; random per boot if unset |
| `GOMEMLIMIT` / `GOGC` | – | `380MiB` / `40` by default |

Everything is re-seeded from env on each boot, because the free plan's filesystem is wiped on restart, redeploy and spin-down. Provider logins added *by hand* in the dashboard (e.g. OAuth accounts) will therefore not survive — use env vars, or move to a paid plan with a persistent disk mounted at `/var/data` (then set `DATA_DIR=/var/data`).

## Keeping it warm

Free instances spin down after 15 minutes idle and take ~1 minute to wake. Two options, both free:

* **UptimeRobot / cron-job.org** — HTTP monitor on `https://<service>.onrender.com/health` every 5–10 min.
* **GitHub Actions** — `.github/workflows/keepalive.yml` in this repo, with a repo secret `WARM_URL` set to the same URL. GitHub's scheduler is best-effort and can drift past 15 min under load, so prefer a dedicated monitor.

730 h/month of uptime fits inside the 750 free instance hours — but only just, so don't also leave other free services running.

## Known free-tier limits

* **0.1 CPU / 512 MB**, single instance, no persistent disk, no shell/SSH, no health-check-based rollouts.
* Render may restart the service at any time → the DB is re-seeded (a few seconds of 5xx during boot).
* Long streaming responses are fine; heavy concurrency is not. This is a *one-user* deployment.
* If Render suspends the service for "service-initiated traffic" abuse, only a paid plan restores it.

## Updating

Bump `VERSION` and `SHA256` in the `Dockerfile` to a newer release from <https://github.com/yanstd888/9routerx/releases> (take the hash for `9routerx-linux-amd64` from that release's `SHA256SUMS.txt`), then push. With `autoDeployTrigger: off`, push a deploy from the Render dashboard (or remove that line to auto-deploy).
