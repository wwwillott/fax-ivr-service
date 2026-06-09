# fax-ivr-service

Stateless webhook responder for the carrier IVR phone trees Bridge dials.

**Bridge places the outbound Twilio call itself** using its own credentials
and points Twilio at this service for voice/status webhooks. This service:

1. Receives the per-call context from Bridge on `POST /api/configure-call`.
2. Drives the carrier IVR tree by responding to Twilio's voice webhooks with
   TwiML (DTMF + speech) produced by the per-carrier bots in `bots.py`.
3. Tells the carrier rep / IVR what fax number to send the benefits to.

There is **no fax processing here** — once the carrier sends the fax to the
practice's FAXAGE inbound number, Bridge polls FAXAGE every 60 seconds, pulls
the PDF, parses it through the same extractor as document uploads, and
surfaces the diff in the breakdown form.

## Carriers supported

`AETNA`, `AMERITAS`, `CIGNA`, `DELTA`. Add more in `bots.py`.

## Required environment variables

| Var | Notes |
|-----|-------|
| `API_KEY` | Shared secret. Bridge sends it as `X-API-Key` on `/api/configure-call`. Paste the same value into Bridge -> Settings -> Fax verification -> Fax IVR service API key. |
| `PORT`    | Optional. Local Flask port (defaults to `5000`). |

This service does **not** need `TWILIO_ACCOUNT_SID`, `TWILIO_AUTH_TOKEN`, or
`TWILIO_NUMBER`. Bridge holds those.

## Run locally for development (Windows / PowerShell)

The `start-local.ps1` script handles venv setup, env loading, and a public
HTTPS tunnel so Twilio can reach your machine. From `services/fax-ivr-service/`:

```powershell
# First run — creates .env from .env.example with a random API_KEY, then exits.
.\start-local.ps1

# Second run — installs deps into .venv, starts Flask on :5000,
# and opens a Cloudflare Quick Tunnel (no signup required).
.\start-local.ps1 -Setup

# Subsequent runs:
.\start-local.ps1
```

**Default tunnel: Cloudflare Quick Tunnel (no signup).**

```powershell
# One-time install. No account / no auth token needed.
winget install Cloudflare.cloudflared
```

When the script comes up it prints a copy-paste block with the public URL +
API key. Paste both into Bridge -> Settings -> Fax verification.

**The tunnel URL rotates every restart on the free quick-tunnel plan.** Just
re-run the script — it auto-updates `APP_BASE_URL` in `.env` and prints the
fresh URL to paste back into Bridge. (A named Cloudflare Tunnel on a free
Cloudflare account removes the churn; see "Pin a stable tunnel URL" below.)

**Optional: use ngrok instead (requires free signup + auth token).**

```powershell
winget install Ngrok.Ngrok
& 'C:\Users\<you>\AppData\Local\Microsoft\WinGet\Packages\Ngrok.Ngrok_*\ngrok.exe' config add-authtoken <YOUR_TOKEN>
.\start-local.ps1 -Tunnel ngrok
```

If you already have your own tunnel running (Cloudflare, localtunnel,
SSH reverse tunnel, etc.), set `APP_BASE_URL` in `.env` and run with
`-NoTunnel` to skip tunnel auto-launch:

```powershell
.\start-local.ps1 -NoTunnel
```

### Pin a stable tunnel URL (optional, 10 min one-time setup)

If you'd rather not paste a fresh URL into Bridge every restart, create a
free named Cloudflare Tunnel:

```powershell
# One-time
cloudflared login                                  # opens browser, free account
cloudflared tunnel create fax-ivr                  # creates a persistent tunnel
cloudflared tunnel route dns fax-ivr fax-ivr.<your-domain>.com
# Or, without your own domain, use a workers.dev hostname via the dashboard.

# Per session
cloudflared tunnel run --url http://127.0.0.1:5000 fax-ivr
```

Then paste `https://fax-ivr.<your-domain>.com` into Bridge once and you're
done forever.

## Deploy to a real host when you're ready

Both Fly.io and DigitalOcean's App Platform read the existing `Dockerfile`
as-is. Either way, only `API_KEY` is required as an env var.

### DigitalOcean App Platform

1. Create a new App -> "From Source Code" -> point at this directory.
2. App Platform auto-detects the Dockerfile.
3. **App-Level Environment Variables** -> set `API_KEY` (mark as encrypted).
4. **Important:** under "Resources" set **1 instance, 1 worker** (the
   in-process session cache can't be split across replicas). The Dockerfile
   already pins `gunicorn -w 1`.
5. Deploy. Hit `/healthz` to confirm. Paste the public URL + `API_KEY` into
   Bridge -> Settings -> Fax verification.

### Fly.io (free tier covers it)

```bash
fly launch --no-deploy --copy-config
fly secrets set API_KEY=$(openssl rand -hex 32)
fly deploy
```

## Deploy with Docker anywhere

```bash
docker build -t fax-ivr-service .
docker run --rm -p 8080:8080 \
  -e API_KEY=... \
  fax-ivr-service
```

## Important deployment constraint

**Run exactly one worker.** Per-session state is held in the process keyed
by `session_id`. Multiple workers split state across processes and the IVR
mid-call would lose context. The Dockerfile already enforces `-w 1`. If you
need to scale, use a shared store (Redis) keyed by `session_id`.

## Endpoints

| Method | Path | Notes |
|--------|------|-------|
| `GET`  | `/healthz` | Liveness probe. Returns `{"ok": true}`. |
| `POST` | `/api/configure-call` | Bridge -> service, cache call context. Requires `X-API-Key`. |
| `POST` | `/webhooks/voice/<carrier>?session_id=<id>` | Twilio voice webhook when call connects. |
| `POST` | `/webhooks/process_input/<carrier>?session_id=<id>` | Twilio webhook for speech / DTMF input. |
| `POST` | `/webhooks/status?session_id=<id>` | Twilio call status callback. |

## Smoke-test manually

```bash
# Health check
curl https://your-tunnel.example.com/healthz

# Configure a fake call (Bridge sends this before placing the Twilio call)
curl -X POST https://your-tunnel.example.com/api/configure-call \
  -H "X-API-Key: $API_KEY" \
  -H "Content-Type: application/json" \
  -d '{
    "session_id": "test-1",
    "insurance_type": "DELTA",
    "fax_number": "5551234567",
    "member_id": "123456789",
    "dob": "01/15/1980",
    "npi": "1234567890",
    "tax_id": "123456789"
  }'
```

You should see `{"session_id": "test-1", "configured": true}` and a log line
in the service. Bridge then places the Twilio call with `Url` pointing at
`/webhooks/voice/DELTA?session_id=test-1`.
