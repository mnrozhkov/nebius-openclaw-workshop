#!/usr/bin/env python3
"""Triage support tickets through OpenClaw and escalate failures to Telegram.

Reads tickets from a CSV (default ./support_tickets.csv), asks the OpenClaw
serverless gateway via HTTP, and writes results locally.

Required environment variables:
    OPENCLAW_PUBLIC_ENDPOINT  e.g. abc123.eu-north1.lb.nebius.cloud:18789
    OPENCLAW_GATEWAY_TOKEN    bearer token for the OpenClaw gateway
    TELEGRAM_BOT_TOKEN        Telegram bot token (optional; escalations skipped if empty)
    TELEGRAM_CHAT_ID          Telegram chat ID for alerts

Optional:
    TRIAGE_TICKETS_CSV        path to support_tickets.csv (default: ./support_tickets.csv)
    TRIAGE_RESULTS_DIR        directory for output files (default: cwd)
    TRIAGE_TIMEOUT_SEC        per-request HTTP timeout (default: 30)
    OPENCLAW_MODEL_ID         model name to send in chat completions (default: openclaw)
"""
from __future__ import annotations

import csv
import json
import os
import re
import sys
from pathlib import Path
from urllib.error import HTTPError, URLError
from urllib.parse import urlencode
from urllib.request import Request, urlopen

OPENCLAW_PUBLIC_ENDPOINT = os.environ.get("OPENCLAW_PUBLIC_ENDPOINT", "").strip()
OPENCLAW_GATEWAY_TOKEN = os.environ.get("OPENCLAW_GATEWAY_TOKEN", "").strip()
OPENCLAW_MODEL_ID = os.environ.get("OPENCLAW_MODEL_ID", "openclaw").strip() or "openclaw"
TIMEOUT_SEC = int(os.environ.get("TRIAGE_TIMEOUT_SEC", "30"))

TELEGRAM_BOT_TOKEN = os.environ.get("TELEGRAM_BOT_TOKEN", "").strip()
TELEGRAM_CHAT_ID = os.environ.get("TELEGRAM_CHAT_ID", "").strip()

ROOT_DIR = Path(__file__).resolve().parent.parent
DEFAULT_TICKETS_CSV = Path(os.environ.get("TRIAGE_TICKETS_CSV", str(ROOT_DIR / "support_tickets.csv")))
RESULTS_DIR = Path(os.environ.get("TRIAGE_RESULTS_DIR", str(Path.cwd())))


def should_escalate(text: str) -> bool:
    t = (text or "").strip().lower()
    if not t:
        return True
    fail = ["error:", "timeout", "context overflow", "provider rejected", "llm request failed"]
    if any(x in t for x in fail):
        return True
    # Repetitive "assistant:" loops indicate the model is degenerating.
    if re.search(r"(assistant\s*){6,}", t):
        return True
    return False


def send_telegram(text: str) -> bool:
    if not TELEGRAM_BOT_TOKEN or not TELEGRAM_CHAT_ID:
        return False
    url = f"https://api.telegram.org/bot{TELEGRAM_BOT_TOKEN}/sendMessage"
    body = urlencode({"chat_id": TELEGRAM_CHAT_ID, "text": text}).encode("utf-8")
    try:
        with urlopen(url, data=body, timeout=15) as resp:
            payload = json.loads(resp.read().decode("utf-8"))
            return bool(payload.get("ok"))
    except (HTTPError, URLError, json.JSONDecodeError, OSError):
        return False


def ask(prompt: str) -> str:
    """POST a single user turn to OpenClaw's OpenAI-compatible chat endpoint."""
    if not OPENCLAW_PUBLIC_ENDPOINT:
        return "ERROR: OPENCLAW_PUBLIC_ENDPOINT is not set"
    if not OPENCLAW_GATEWAY_TOKEN:
        return "ERROR: OPENCLAW_GATEWAY_TOKEN is not set"

    url = f"http://{OPENCLAW_PUBLIC_ENDPOINT}/v1/chat/completions"
    payload = json.dumps(
        {
            "model": OPENCLAW_MODEL_ID,
            "messages": [{"role": "user", "content": prompt}],
        }
    ).encode("utf-8")
    req = Request(
        url,
        data=payload,
        method="POST",
        headers={
            "Content-Type": "application/json",
            "Authorization": f"Bearer {OPENCLAW_GATEWAY_TOKEN}",
        },
    )
    try:
        with urlopen(req, timeout=TIMEOUT_SEC) as resp:
            data = json.loads(resp.read().decode("utf-8"))
    except HTTPError as e:
        return f"ERROR: HTTP {e.code} {e.reason}"
    except URLError as e:
        return f"ERROR: {e.reason}"
    except (TimeoutError, OSError) as e:
        return f"ERROR: {e}"
    except json.JSONDecodeError as e:
        return f"ERROR: invalid JSON from OpenClaw: {e}"

    try:
        content = data["choices"][0]["message"]["content"]
    except (KeyError, IndexError, TypeError):
        return f"ERROR: unexpected response shape: {json.dumps(data)[:300]}"
    return (content or "").strip()


def main() -> int:
    tickets_file = DEFAULT_TICKETS_CSV
    if not tickets_file.exists():
        print(f"ERROR: tickets CSV not found: {tickets_file}", file=sys.stderr)
        return 1

    RESULTS_DIR.mkdir(parents=True, exist_ok=True)
    out_json = RESULTS_DIR / "triage_results.json"
    out_csv = RESULTS_DIR / "triage_results.csv"

    results: list[dict[str, object]] = []
    with tickets_file.open() as f:
        rows = list(csv.DictReader(f))

    if TELEGRAM_BOT_TOKEN and TELEGRAM_CHAT_ID:
        total = len(rows)
        send_telegram(
            "Hey, this is your bot. I just received "
            f"{total} new support ticket request(s). "
            "I’ll process them now and escalate here if anything needs your attention."
        )

    for row in rows:
            answer = ask(row["question"])
            action = "escalated" if should_escalate(answer) else "answered"
            sent = False
            if action == "escalated":
                msg = (
                    f"[Escalated] Ticket {row['ticket_id']}\n"
                    f"Customer: {row['customer_name']}\n"
                    f"Question: {row['question']}\n"
                    f"Model output: {answer[:500]}"
                )
                sent = send_telegram(msg)
            rec = {
                "ticket_id": row["ticket_id"],
                "customer_name": row["customer_name"],
                "question": row["question"],
                "model_answer": answer,
                "action": action,
                "telegram_sent": sent,
            }
            results.append(rec)
            print(f"{row['ticket_id']}|{action}|telegram={sent}|{answer[:120]}", flush=True)

    answered = sum(1 for r in results if r["action"] == "answered")
    escalated = sum(1 for r in results if r["action"] == "escalated")

    out_json.write_text(
        json.dumps({"answered": answered, "escalated": escalated, "results": results}, indent=2)
    )
    with out_csv.open("w", newline="") as f:
        writer = csv.DictWriter(
            f,
            fieldnames=["ticket_id", "customer_name", "question", "model_answer", "action", "telegram_sent"],
        )
        writer.writeheader()
        writer.writerows(results)

    send_telegram(f"Triage run complete: answered={answered}, escalated={escalated}")
    print(f"answered={answered}")
    print(f"escalated={escalated}")
    print(f"results_json={out_json}")
    print(f"results_csv={out_csv}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
