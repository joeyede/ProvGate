# ProvGate relay

A small HTTPS service that lets the Apple Watch app open the gate.

watchOS blocks WebSockets for ordinary apps ([Apple TN3135](https://developer.apple.com/documentation/technotes/tn3135-low-level-networking-on-watchos)),
so the watch can't speak MQTT. The relay does it instead:

```
Watch ──HTTPS──► relay ──MQTT (WSS 8084)──► EMQX ──► gate-remote (Pi)
```

It logs in to EMQX with the username and password sent by the watch, does one thing,
and disconnects. It stores no credentials and never logs them.

## Deploy to Cloud Run

The live project is `provgate-relay-1b259e`. A new project first needs the Run, Cloud Build and Artifact Registry
APIs enabled, and the build account needs this role (allow a minute for it to take effect):

```bash
gcloud projects add-iam-policy-binding YOUR_PROJECT_ID \
  --member serviceAccount:PROJECT_NUMBER-compute@developer.gserviceaccount.com --role roles/run.builder
```

From the repo root, with the `gcloud` CLI signed in and billing enabled. Start in dry-run mode:

```bash
gcloud run deploy provgate-relay \
  --project YOUR_PROJECT_ID \
  --source relay \
  --region europe-west3 \
  --allow-unauthenticated \
  --min-instances 0 --max-instances 1 \
  --memory 256Mi --timeout 45 \
  --set-env-vars DRY_RUN_ONLY=true
```

- `--allow-unauthenticated` makes the URL public, which the watch needs. The gate login is still required for everything except `/health`.
- `--max-instances 1` matters: the failed-login limit is kept in memory.
- `europe-west3` is Frankfurt, close to the EMQX broker.

Put the printed service URL in `ProvGateWatch/WatchConfig.swift`.

When dry-run testing is done, allow real commands:

```bash
gcloud run services update provgate-relay --project YOUR_PROJECT_ID \
  --region europe-west3 --update-env-vars DRY_RUN_ONLY=false
```

## API

Both calls use HTTP Basic auth with the gate username and password.

| Request | Success |
|---|---|
| `GET /v1/status?dryRun=false` | `{"gate":"online\|offline\|unknown","dryRunOnly":false}` |
| `POST /v1/command` with `{"action":"full","dryRun":false}` | `{"status":"success","action":"full"}` |

`action` is `pedestrian`, `full`, `left` or `right`. `dryRun` is required, so leaving it out can never move the gate.

| Error `code` | HTTP | Did the gate move? |
|---|---|---|
| `bad_request`, `bad_login`, `rate_limited`, `dry_run_only`, `busy` | 400, 401, 429, 403, 503 | No |
| `broker_unreachable` | 502 | No |
| `gate_offline` | 503 | No |
| `gate_failed` | 502 | The Pi reported a failure |
| `no_reply` | 504 | Unknown: check the gate |

Commands are never retried, because a second one could move the gate twice.
After 5 failed logins an address is locked out for 15 minutes.

## Settings

| Variable | Default |
|---|---|
| `PORT` | `8080` (Cloud Run sets it) |
| `BROKER_URL` | the EMQX broker the apps use |
| `DRY_RUN_ONLY` | `true`: real commands are refused. They are allowed only when this is explicitly `false` |

The caller's address is taken from the last `X-Forwarded-For` entry, so don't expose the
relay directly to the internet without Cloud Run or another reverse proxy in front.

## Test

```bash
cd relay && go test ./...
```

The tests start their own MQTT broker and never touch EMQX or the gate.
