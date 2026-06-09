"""Fax IVR service - pure webhook responder for carrier IVR phone trees.

This service does NOT place Twilio calls and does NOT need Twilio credentials.
Bridge places the outbound call using its own Twilio creds and points Twilio
at this service for webhook handling.

Endpoints:
  POST /api/configure-call         - Bridge sends patient + carrier context
                                     keyed by session_id; service caches it.
  POST /webhooks/voice/<carrier>   - Twilio webhook when call connects.
  POST /webhooks/process_input/<carrier>  - Twilio webhook for speech/DTMF.
  POST /webhooks/status            - Twilio call status callback (optional).
  GET  /healthz                    - liveness probe.

All webhook URLs include `?session_id=<id>` so the service can look up the
right per-call context without needing to track Twilio CallSids.

Required env vars:
  API_KEY    - shared secret Bridge sends in X-API-Key on /api/configure-call
"""

import logging
import os
import re
from pathlib import Path
from threading import Lock

from flask import Flask, jsonify, request
from twilio.twiml.voice_response import Gather, VoiceResponse

from bots import get_bot


def _load_dotenv(path: Path) -> None:
    if not path.exists():
        return
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, _, value = line.partition("=")
        key = key.strip()
        value = value.strip().strip('"').strip("'")
        if key and key not in os.environ:
            os.environ[key] = value


_load_dotenv(Path(__file__).with_name(".env"))

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s [%(levelname)s] %(name)s: %(message)s",
)
log = logging.getLogger("fax-ivr")

app = Flask(__name__)

API_KEY = os.environ.get("API_KEY")
if not API_KEY:
    log.warning("API_KEY is not set - all /api requests will be rejected")

_state_lock = Lock()
_session_state: dict[str, dict] = {}


def _require_api_key(req):
    provided = req.headers.get("X-API-Key", "")
    if not API_KEY or provided != API_KEY:
        return jsonify({"error": "invalid or missing API key"}), 401
    return None


def _store(session_id: str, payload: dict) -> None:
    with _state_lock:
        _session_state[session_id] = payload


def _get(session_id: str) -> dict | None:
    with _state_lock:
        return _session_state.get(session_id)


def _drop(session_id: str) -> None:
    with _state_lock:
        _session_state.pop(session_id, None)


@app.route("/healthz", methods=["GET"])
def healthz():
    return jsonify({"ok": True})


@app.route("/api/configure-call", methods=["POST"])
def configure_call():
    """Bridge -> service: cache the per-call context before placing the call.

    Bridge will then place the Twilio call itself with a webhook URL that
    contains `?session_id=<id>` pointing back at this service.
    """
    err = _require_api_key(request)
    if err:
        return err

    data = request.get_json(silent=True) or {}
    session_id = data.get("session_id")
    insurance_type = (data.get("insurance_type") or "").upper()

    missing = [
        n for n, v in [
            ("session_id", session_id),
            ("insurance_type", insurance_type),
            ("fax_number", data.get("fax_number")),
            ("member_id", data.get("member_id")),
            ("dob", data.get("dob")),
        ] if not v
    ]
    if missing:
        return jsonify({"error": f"missing required fields: {', '.join(missing)}"}), 400

    if insurance_type not in ("AETNA", "AMERITAS", "CIGNA", "DELTA"):
        return jsonify({"error": f"unsupported insurance_type: {insurance_type}"}), 400

    _store(session_id, {
        "insurance_type": insurance_type,
        "member_id": data.get("member_id"),
        "dob": data.get("dob"),
        "npi": data.get("npi"),
        "tax_id": data.get("tax_id"),
        "fax_number": data.get("fax_number"),
    })
    log.info("configured session=%s insurance=%s", session_id, insurance_type)
    return jsonify({"session_id": session_id, "configured": True})


def _gather_action_url(insurance_type: str, session_id: str) -> str:
    return f"/webhooks/process_input/{insurance_type}?session_id={session_id}"


@app.route("/webhooks/voice/<insurance_type>", methods=["POST"])
def voice(insurance_type):
    """Twilio webhook - call connected. Open a Gather; bot drives from here."""
    session_id = request.args.get("session_id", "")
    call_sid = request.values.get("CallSid", "")
    log.info("voice webhook insurance=%s session=%s call=%s", insurance_type, session_id, call_sid)

    response = VoiceResponse()
    if not _get(session_id):
        log.warning("no session state for %s - hanging up", session_id)
        response.say("Configuration not found. Goodbye.")
        response.hangup()
        return str(response)

    gather = Gather(
        input="speech dtmf",
        language="en-US",
        action=_gather_action_url(insurance_type, session_id),
        timeout=30,
        speech_timeout="auto",
    )
    response.append(gather)
    return str(response)


@app.route("/webhooks/process_input/<insurance_type>", methods=["POST"])
def process_input(insurance_type):
    """Twilio webhook - caller said something. Bot decides what to do."""
    session_id = request.args.get("session_id", "")
    call_sid = request.values.get("CallSid", "")
    speech = request.values.get("SpeechResult", "") or ""
    digits = request.values.get("Digits", "") or ""
    raw = (speech or digits).lower()
    user_input = re.sub(r"[^\w\s']", "", raw).strip()

    response = VoiceResponse()
    state = _get(session_id)
    if not state:
        log.warning("no session state for %s during process_input - hanging up", session_id)
        response.say("Technical difficulties. Goodbye.")
        response.hangup()
        return str(response)

    bot = get_bot(state["insurance_type"], state)
    if bot is None:
        log.error("no bot for insurance_type=%s", state["insurance_type"])
        response.hangup()
        return str(response)

    log.info("call=%s session=%s heard=%r", call_sid, session_id, user_input)
    bot_response = bot.handle_transcription(user_input) if user_input else None

    if bot_response == "hang_up":
        log.info("call=%s session=%s bot requested hang_up", call_sid, session_id)
        response.hangup()
        return str(response)

    if isinstance(bot_response, str) and bot_response.isdigit():
        log.info("call=%s session=%s DTMF %s", call_sid, session_id, bot_response)
        response.play(digits=bot_response)
    elif bot_response:
        log.info("call=%s session=%s say %r", call_sid, session_id, bot_response)
        response.say(bot_response)

    gather = Gather(
        input="speech dtmf",
        language="en-US",
        action=_gather_action_url(insurance_type, session_id),
        timeout=30,
        speech_timeout=bot.get_speech_timeout(),
    )
    response.append(gather)
    return str(response)


@app.route("/webhooks/status", methods=["POST"])
def status_webhook():
    """Twilio call status callback - log + clean up session state on completion."""
    session_id = request.args.get("session_id", "")
    call_sid = request.values.get("CallSid", "")
    call_status = request.values.get("CallStatus", "")
    log.info("status session=%s call=%s status=%s", session_id, call_sid, call_status)
    if call_status in ("completed", "failed", "busy", "no-answer", "canceled"):
        _drop(session_id)
    return ("", 204)


if __name__ == "__main__":
    port = int(os.environ.get("PORT", 5000))
    app.run(host="0.0.0.0", port=port, debug=False, use_reloader=False)
