# ProvGate relay

A small HTTPS service that lets the Apple Watch app open the gate.

watchOS blocks WebSockets for ordinary apps ([Apple TN3135](https://developer.apple.com/documentation/technotes/tn3135-low-level-networking-on-watchos)),
so the watch can't speak MQTT. The relay does it instead:

```
Watch ──HTTPS──► relay ──MQTT (WSS 8084)──► EMQX ──► gate-remote (Pi)
```

It logs in to EMQX with the username and password sent by the watch, does one thing,
and disconnects. It stores no credentials and never logs them.

## Update the live relay

Merging to `main` does **not** deploy the relay; this does. From the repo root:

```bash
(cd relay && go vet ./... && go test -race ./...)
gcloud run deploy provgate-relay --project provgate-relay-1b259e --region europe-west3 --source relay
```

Settings that aren't on the command line keep their live values, including `DRY_RUN_ONLY`. Don't use the first-time
command below for an update: it switches the relay back to dry run only. Google builds the image from `relay/Dockerfile`,
so Docker isn't needed on the Mac. Then [check it](#check-a-deployment).

## First-time setup in a new project

Needs a Google account with billing, Go 1.26 or later for the tests, and the CLI:

```bash
brew install --cask gcloud-cli
gcloud auth login
gcloud projects create YOUR_PROJECT_ID --name "ProvGate Relay"
gcloud billing accounts list
gcloud billing projects link YOUR_PROJECT_ID --billing-account BILLING_ACCOUNT_ID
gcloud services enable run.googleapis.com cloudbuild.googleapis.com artifactregistry.googleapis.com --project YOUR_PROJECT_ID
gcloud projects describe YOUR_PROJECT_ID --format='value(projectNumber)'
```

Linking fails with a quota error if the billing account already has its maximum number of projects. The build account
then needs this role, or the first deploy fails with PERMISSION_DENIED (allow a minute for it to take effect):

```bash
gcloud projects add-iam-policy-binding YOUR_PROJECT_ID \
  --member serviceAccount:PROJECT_NUMBER-compute@developer.gserviceaccount.com --role roles/run.builder
```

Deploy from the repo root. Start in dry-run mode:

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

Put the printed service URL in `ProvGateWatch/WatchConfig.swift`. The address is built into the watch app, so a new
address also needs a new app build.

When dry-run testing is done, allow real commands:

```bash
gcloud run services update provgate-relay --project YOUR_PROJECT_ID \
  --region europe-west3 --update-env-vars DRY_RUN_ONLY=false
```

## Check a deployment

```bash
curl -i https://YOUR_SERVICE_URL/health                    # 200
curl -i "https://YOUR_SERVICE_URL/v1/status?dryRun=true"   # 401 without a login
gcloud run services logs read provgate-relay --project YOUR_PROJECT_ID --region europe-west3 --limit 20
gcloud run services describe provgate-relay --project YOUR_PROJECT_ID --region europe-west3 \
  --format='yaml(spec.template.spec.containers[0].env)'    # DRY_RUN_ONLY
```

Then run the gate emulator (`make emulator` in `gate-remote`, in the gate-project repo) and press a button on the watch
with Dry run on.

## Roll back

```bash
gcloud run revisions list --service provgate-relay --project YOUR_PROJECT_ID --region europe-west3
gcloud run services update-traffic provgate-relay --project YOUR_PROJECT_ID --region europe-west3 --to-revisions REVISION=100
```

A revision keeps the settings it was deployed with, so check its `DRY_RUN_ONLY` first. Later deploys get no traffic
until you run `update-traffic` again with `--to-latest`.

## API

Both calls use HTTP Basic auth with the gate username and password.

| Request | Success |
|---|---|
| `GET /v1/status?dryRun=false` | `{"gate":"online\|offline\|unknown","dryRunOnly":false}` |
| `POST /v1/command` with `{"action":"full","dryRun":false,"id":"…"}` | `{"status":"success","action":"full"}` |

`action` is `pedestrian`, `full`, `left` or `right`. `dryRun` is required, so leaving it out can never move the gate.

`id` is optional: one per tap, 16 to 64 letters, digits or dashes. The Pi ignores a press whose ID it has seen in the last
2 minutes. A command that can't be sent within 10 seconds of reaching the relay is dropped, with `broker_unreachable`.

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
