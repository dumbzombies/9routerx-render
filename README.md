# 9RouterX on Render (free tier)

A one-click, 512 MB-class deployment of [9routerx](https://github.com/yanstd888/9routerx) — the AI API proxy gateway — built for Render's free web service, with **optional state that survives Render's filesystem wipes** (a private GitHub repo as the backing store).

[![Deploy to Render](https://render.com/images/deploy-to-render-button.svg)](https://render.com/deploy?repo=https://github.com/dumbzombies/9routerx-render)

---

## Why this is the lightest way to run it

* **No build toolchain.** The image is `debian:bookworm-slim` + the project's own release binary (sha256-pinned). No Go, no Bun, no Svelte build → deploys in well under a minute. Alpine would be smaller, but the published binary is glibc-linked (≤ GLIBC_2.34), so musl can't run it.
* **Fits in 512 MB.** `GOMEMLIMIT=380MiB` + `GOGC=40` keeps the Go heap far from Render's OOM line (measured peak ≈ 434 MB capped vs ≈ 690 MB uncapped).
* **Usable on 0.1 CPU.** The default API-key verifier is argon2id at m=64 MiB / t=3 ≈ 0.8 s of a full core *per request* — roughly 8 s of latency on a free instance. `start.sh` writes the client key as the project's plaintext/legacy row, taking authenticated requests to ~10 ms. The key is a 32-char random string, so the trade is a non-issue in practice.
* **No sidecar, no daemon.** State sync is `curl` against the GitHub Contents API — no `git` in the image, no extra process, no extra memory.

## Deploy

1. Click **Deploy to Render** above (or *New → Blueprint* on `render.yaml`).
2. Fill in **`GATEWAY_KEY`** — the API key your clients send. 32+ random chars, `A-Za-z0-9._-` only.
3. Optionally fill **`UPSTREAM_BASE_URL`** + **`UPSTREAM_API_KEY`** to seed one upstream provider.
4. Apply. First build ≈ 60–90 s (54 MB binary download).

```bash
curl https://<your-service>.onrender.com/v1/chat/completions \
  -H "Authorization: Bearer $GATEWAY_KEY" \
  -H "Content-Type: application/json" \
  -d '{"model":"openai-compatible/gpt-4o-mini","messages":[{"role":"user","content":"ping"}]}'
```

Models are addressed as `openai-compatible/<model>` (or `anthropic-compatible/<model>`) unless you create combos in the dashboard. `GET /v1/models` can be empty on a freshly seeded instance — address the model explicitly.

## Optional persistence (survives resets, redeploys, spin-downs)

By default everything is re-seeded from env on every boot. Turn on persistence to keep **provider connections, OAuth sessions, settings, usage and keys** across Render's filesystem wipes.

1. Create a **private** GitHub repo, e.g. `yourname/9routerx-state` (branch `main` is used).
2. Create a **fine-grained PAT**: *Settings → Developer settings → Personal access tokens → Fine-grained tokens* → **Only select repositories** → that repo → **Contents: Read and write**.
3. On the Render service set:
   * `GH_STATE_REPO` = `yourname/9routerx-state`
   * `GH_TOKEN` = the PAT
   * `STATE_BACKUP_INTERVAL` = seconds between snapshots (default `600`, min `60`)
4. Redeploy. Boot logs show `restoring state …` / `state restored: N key row(s), M connection(s)`.

How it behaves:

* **Restore at boot** — `data.tar.gz` is pulled and unpacked into `DATA_DIR` *before* the gateway starts, then integrity-checked (`PRAGMA quick_check`). A snapshot that fails the check is copied to `data.corrupt-<timestamp>.tar.gz` in the repo and ignored — never silently trusted.
* **Snapshots** — taken with `VACUUM INTO` (safe on a live DB), tarred deterministically and pushed every `STATE_BACKUP_INTERVAL` seconds, immediately after boot, and once more on `SIGTERM` (Render sends it on spin-down/redeploy).
* **No churn** — if the archive is byte-identical to the last push, nothing is committed.
* **Conflict-safe** — a stale `sha` (two instances overlapping, or a manual edit) triggers one refresh-and-retry instead of a 409 loop.
* **Public repos are refused** — the store holds your provider keys and password hash. `ALLOW_PUBLIC_STATE=true` overrides, deliberately loudly.
* Unset `GH_STATE_REPO`/`GH_TOKEN` at any time to return to ephemeral mode; nothing else changes.

Verify it end-to-end: create a second key in the dashboard, wait for `state pushed`, then *Manual Deploy → Clear build cache & deploy*. After boot, that key must still work.

## Env vars

| Key | Required | Notes |
|---|---|---|
| `GATEWAY_KEY` | ✅ | Client-facing API key. `[A-Za-z0-9._-]{16,}` |
| `UPSTREAM_BASE_URL` | – | e.g. `https://api.openai.com/v1`, `https://openrouter.ai/api/v1` |
| `UPSTREAM_API_KEY` | – | key for that upstream (`none` if it needs none) |
| `UPSTREAM_KIND` | – | `openai` (default) or `anthropic` |
| `UPSTREAM_NAME` | – | label for the seeded connection (default `seed`) |
| `GH_STATE_REPO` | – | `owner/repo` for persistence |
| `GH_TOKEN` | – | fine-grained PAT, Contents: read and write |
| `STATE_BACKUP_INTERVAL` | – | seconds between snapshots (default 600, min 60) |
| `INITIAL_PASSWORD` | – | dashboard password; random per boot if unset |
| `GOMEMLIMIT` / `GOGC` | – | `380MiB` / `40` by default |

With persistence on, the DB is no longer rebuilt each boot: the seeded upstream is only created when the gateway has **no** connections, and the `client` key row is re-asserted idempotently — rotating `GATEWAY_KEY` replaces that row (the old key stops working immediately) while other keys are untouched.

## Keeping it warm

Free instances spin down after 15 minutes idle and take ~1 minute to wake.

* **UptimeRobot / cron-job.org** — HTTP monitor on `https://<service>.onrender.com/health` every 5–10 min.
* **GitHub Actions** — `.github/workflows/keepalive.yml`, with repo secret `WARM_URL`. GitHub's scheduler is best-effort and can drift past 15 min, so prefer a dedicated monitor.

730 h/month fits inside the 750 free instance hours — but only just.

## Known free-tier limits

* **0.1 CPU / 512 MB**, single instance, no persistent disk, no shell/SSH, no health-check rollouts.
* Render may restart the service at any time → a few seconds of 5xx during boot (config is restored from the repo).
* Long streaming responses are fine; heavy concurrency is not. This is a *one-user* deployment.
- Every snapshot is a commit in the state repo (only when the archive changed). An archive is ~100 KB, so a constantly-used instance on a short interval can grow the repo over months — keep the default 600 s, or squash the history occasionally with `git clone`, `git checkout --orphan clean`, commit, `git push -f`.
* If Render suspends the service for "service-initiated traffic" abuse, only a paid plan restores it.

## Updating

Bump `VERSION` and `SHA256` in the `Dockerfile` to a newer release from <https://github.com/yanstd888/9routerx/releases> (hash for `9routerx-linux-amd64` from that release's `SHA256SUMS.txt`), then push. With `autoDeployTrigger: off`, trigger a deploy from the Render dashboard (or remove that line to auto-deploy on push).

---

Persistence approach inspired by [imthesaeed/9router-render](https://github.com/imthesaeed/9router-render), reimplemented without `git` in the image and with boot-time integrity checks, fail-closed restore, corrupt-snapshot quarantine and a public-repo guard.
