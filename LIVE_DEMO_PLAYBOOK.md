# Live Demo Playbook

Hands-on guide to fine-tuning a small LLM on Nebius, serving it with vLLM + LoRA, deploying OpenClaw as a serverless gateway in front of it, and using it to triage support tickets with Telegram escalations.

This playbook is **educational**: each step shows the raw `nebius ai ...`, `aws s3 ...`, and `curl` commands so you learn the Serverless AI CLI. Copy-pasting a job ID or endpoint URL between steps is expected — that is how you get a feel for the workflow.

The numbered scripts in [`scripts/`](scripts/) (e.g. `1_check_prereqs.sh`) are a **convenience layer** that does the same thing for you and auto-saves outputs into `.env`. Each step ends with a "Script equivalent" pointer so you can re-run any step without retyping the manual commands.

If you want the entire pipeline to run unattended, see the Quick demo path in [README.md](README.md).

## What you will build

```mermaid
flowchart LR
  subgraph nebiusCloud ["Nebius Cloud"]
    S3["Object Storage (training data)"]
    Job["GPU Job (Axolotl fine-tune)"]
    LLM["GPU Endpoint (vLLM + LoRA)"]
    OC["CPU Endpoint (OpenClaw gateway)"]
  end
  User["Your machine"]
  TG["Telegram"]
  User -->|"upload data"| S3
  S3 -->|"mount"| Job
  Job -->|"LoRA weights"| S3
  S3 -->|"mount"| LLM
  OC -->|"routes to"| LLM
  User -->|"triage script"| OC
  User -->|"escalates"| TG
```

## Concept glossary

- **Nebius Serverless AI** — managed compute. You give it a Docker image plus config, it runs that image on GPUs or CPUs without you provisioning servers.
- **Job** — a one-time task (training). Starts, runs, writes output, stops.
- **Endpoint** — an always-on HTTP service (model serving or OpenClaw gateway). Gets a public URL.
- **Object Storage** — S3-compatible bucket for training data and model weights. Mounts into jobs and endpoints.
- **OpenClaw** — open-source AI gateway that routes requests to your model and adds agent capabilities.

## Working with `.env` and new terminals

All scripts read `.env` automatically (`load_env`). The numbered scripts also **auto-save their outputs** (job IDs, endpoint URLs, tokens) back into `.env` via `save_env`, so the next step picks them up without manual copy-paste.

When you open a **new terminal** to run manual `nebius`/`curl`/`aws` commands, the env vars are not loaded. Run this once per terminal:

```bash
source scripts/activate.sh
```

It loads `.env` and prints a summary of the key variables (`PROJECT_ID`, `ENDPOINT_PUBLIC_ENDPOINT`, `OPENCLAW_PUBLIC_ENDPOINT`, etc.).

Useful Nebius references:

- [Serverless AI docs](https://docs.nebius.com/serverless)
- [Managing jobs](https://docs.nebius.com/serverless/jobs/manage)
- [Fine-tuning with Axolotl](https://docs.nebius.com/serverless/tutorials/fine-tuning)
- [Deploying a vLLM endpoint](https://docs.nebius.com/serverless/tutorials/deploy-model)
- [Nebius CLI AI reference](https://docs.nebius.com/cli/reference/ai/index)
- [Serverless Cookbook](https://github.com/mnrozhkov/serverless-cookbook)

---

## Step 1 — Prerequisites and auth

**What is this?** You will be calling Nebius via the `nebius` CLI and uploading training files via the AWS CLI (Nebius Object Storage is S3-compatible). This step makes sure both CLIs are present, that you are logged into Nebius, and that the workshop knows your `PROJECT_ID` + `SUBNET_ID`.

### Commands

Clone the repo and copy the env template:

```bash
git clone https://github.com/MarouaneKhoukh/nebius-openclaw-workshop.git
cd nebius-openclaw-workshop
cp .env.example .env
```

Authenticate Nebius and pin the project:

```bash
nebius auth login
nebius profile create
# If a profile already exists:
# nebius config set parent-id <project_id>
```

Resolve `PROJECT_ID` and `SUBNET_ID`:

```bash
PROJECT_ID="$(nebius config get parent-id)"
SUBNET_ID="$(nebius vpc subnet list --format json | jq -r '.items[0].metadata.id')"
echo "PROJECT_ID=${PROJECT_ID}"
echo "SUBNET_ID=${SUBNET_ID}"
```

### Copy from output

Open `.env` and fill `PROJECT_ID=...` (the value above). `SUBNET_ID` is optional — leave empty to auto-resolve, or pin it.

### To customize

- Use a different region/subnet: pin `SUBNET_ID` in `.env`.
- Different Nebius profile: `nebius profile create` again with a new name and re-`nebius config set parent-id ...`.

### Script equivalent

```bash
bash scripts/1_check_prereqs.sh
```

The script auto-installs missing CLIs (aws, jq, curl), checks `nebius`, and saves `PROJECT_ID` + `SUBNET_ID` into `.env`.

---

## Step 2 — Configure `.env` and Telegram

**What is this?** The scripts and triage runner read everything they need from `.env`. Open it and fill the values in the **"YOU MUST FILL THESE"** section. Then create a Telegram bot so escalations have somewhere to land.

### Required `.env` values

```env
PROJECT_ID=project-xxxxxxxxxxxxxxxx       # from Step 1
TELEGRAM_BOT_TOKEN=<bot_token>            # see below
TELEGRAM_CHAT_ID=<chat_id>                # see below
```

The "FILLED BY SCRIPTS" section is empty for now — later steps populate it. The "DEFAULTS" section controls the model, dataset, GPU type, and OpenClaw config; leave defaults unless you want to customize.

### Telegram setup

1. Create a bot with `@BotFather` on Telegram → `/newbot` → copy the token (`123456789:AA...`). If you already have a bot from a previous run, reuse its token.
2. Open your bot chat and press **Start**, then send any message (e.g. `hello`).
3. Get your chat id:

```bash
curl -s "https://api.telegram.org/bot<BOT_TOKEN>/deleteWebhook?drop_pending_updates=true"
curl -s "https://api.telegram.org/bot<BOT_TOKEN>/getUpdates"
```

From the JSON output, copy `"chat":{"id":123456789,...}`.

4. Put both into `.env`:

```env
TELEGRAM_BOT_TOKEN=<BOT_TOKEN>
TELEGRAM_CHAT_ID=<CHAT_ID>
```

5. Optional sanity test:

```bash
curl -s "https://api.telegram.org/bot<BOT_TOKEN>/sendMessage" \
  -d "chat_id=<CHAT_ID>" \
  -d "text=Workshop Telegram test"
```

### To customize

- Skip Telegram: leave both vars empty. The triage script will still run and write local CSV/JSON, just with no escalations sent.

### Script equivalent

There is no automated step here — `.env` and Telegram require human input.

---

## Step 3 — Object storage and uploads

**What is this?** Training jobs and serving endpoints both mount the same Nebius Object Storage bucket. You will create a bucket, mint S3-compatible access keys, configure AWS CLI, and upload `config.yaml` (Axolotl training config) and `faq_train.jsonl` (training data).

### Commands

Create the bucket via the Nebius CLI (this registers it in the control plane so jobs can mount it; `aws s3 mb` only hits the S3 API and would not show up in the console):

```bash
BUCKET_NAME="workshop-llm-$(openssl rand -hex 3)"
nebius storage bucket create --name "${BUCKET_NAME}" --parent-id "${PROJECT_ID}"
BUCKET_ID="$(nebius storage bucket get-by-name --name "${BUCKET_NAME}" --parent-id "${PROJECT_ID}" --format jsonpath='{.metadata.id}')"
echo "BUCKET_NAME=${BUCKET_NAME}"
echo "BUCKET_ID=${BUCKET_ID}"
```

Create a service account, give it `editors` membership, and create an access key (use `iam v2 access-key create` — the v1 command returns the secret as a plain string and breaks `jq`):

```bash
TENANT_ID="$(nebius iam project get "${PROJECT_ID}" --format json | jq -r '.metadata.parent_id')"
EDITORS_GROUP_ID="$(nebius iam group get-by-name --name editors --parent-id "${TENANT_ID}" --format json | jq -r '.metadata.id')"
SA_ID="$(nebius iam service-account create --name object-storage-sa-workshop --parent-id "${PROJECT_ID}" --format jsonpath='{.metadata.id}')"
nebius iam group-membership create --parent-id "${EDITORS_GROUP_ID}" --member-id "${SA_ID}"
ACCESS_KEY_JSON="$(nebius iam v2 access-key create --account-service-account-id "${SA_ID}" --description 'AWS CLI workshop' --format json)"
AWS_KEY_ID="$(echo "${ACCESS_KEY_JSON}" | jq -r '.status.aws_access_key_id')"
AWS_KEY_SECRET="$(echo "${ACCESS_KEY_JSON}" | jq -r '.status.secret')"

aws configure set aws_access_key_id     "${AWS_KEY_ID}"
aws configure set aws_secret_access_key "${AWS_KEY_SECRET}"
aws configure set region "${NEBIUS_REGION}"
```

Upload `config.yaml` and `faq_train.jsonl`. The Nebius S3 endpoint is region-specific (`https://storage.${NEBIUS_REGION}.nebius.cloud`, e.g. `https://storage.eu-north1.nebius.cloud`) and must be passed explicitly with `--endpoint-url` on every call (do **not** set it via `aws configure set endpoint_url` — some AWS CLI versions choke on it). Both `NEBIUS_REGION` and `S3_ENDPOINT` come from `.env`:

```bash
aws s3 cp config.yaml      "s3://${BUCKET_NAME}/config.yaml"      --endpoint-url "${S3_ENDPOINT}"
aws s3 cp faq_train.jsonl  "s3://${BUCKET_NAME}/faq_train.jsonl"  --endpoint-url "${S3_ENDPOINT}"
aws s3 ls "s3://${BUCKET_NAME}/" --endpoint-url "${S3_ENDPOINT}"
```

### Copy from output

Save into `.env`:

```env
BUCKET_NAME=<name from output>
BUCKET_ID=<id from output>
```

### To customize

- **Different dataset**: replace `faq_train.jsonl` and update `TRAIN_DATA_OBJECT` in `.env`.
- **Different training config**: replace `config.yaml` and update `TRAIN_CONFIG_OBJECT`.
- **Different region**: update both `NEBIUS_REGION` and `S3_ENDPOINT` in `.env` (e.g. `NEBIUS_REGION=us-central1`, `S3_ENDPOINT=https://storage.us-central1.nebius.cloud`). The bucket must be created in the same region.

### Script equivalent

```bash
bash scripts/2_bootstrap_storage.sh
```

Auto-generates `BUCKET_NAME` if blank, registers it, creates the SA + access key, configures AWS CLI, uploads both files, and saves `BUCKET_NAME` + `BUCKET_ID` to `.env`.

---

## Step 4 — Submit fine-tuning job

**What is this?** A Serverless AI **job** is a one-shot container task. Here it runs the Axolotl training image on a GPU, mounts your bucket at `/workspace/data`, runs `axolotl train`, and copies the LoRA weights into the bucket so the serving endpoint can read them.

### Commands

The container args generate a fresh `RUN_ID` per execution and copy outputs back to the bucket:

```bash
ARGS='-c "RUN_ID=run-$(date +%Y%m%d-%H%M%S); axolotl train /workspace/data/config.yaml && mkdir -p /workspace/data/output/$RUN_ID && cp -r /workspace/output/. /workspace/data/output/$RUN_ID"'

nebius ai job create \
  --parent-id "${PROJECT_ID}" \
  --name "workshop-qwen-finetune-v2" \
  --subnet-id "${SUBNET_ID}" \
  --image "docker.io/axolotlai/axolotl:main-20260309-py3.11-cu128-2.9.1" \
  --platform "gpu-l40s-a" \
  --preset "1gpu-8vcpu-32gb" \
  --disk-size "450Gi" \
  --volume "${BUCKET_ID}:/workspace/data" \
  --container-command bash \
  --args "${ARGS}" \
  --preemptible
```

Key flags:

- `--platform gpu-l40s-a` — selects the NVIDIA L40S GPU family.
- `--preset 1gpu-8vcpu-32gb` — 1 GPU, 8 vCPUs, 32 GiB RAM.
- `--disk-size 450Gi` — local container disk for the training image + intermediate state.
- `--volume "${BUCKET_ID}:/workspace/data"` — mounts your bucket read-write so the job can read training files and write outputs.
- `--preemptible` — runs on cheaper preemptible capacity. Nebius can evict the job at any time; if that happens just re-run the script. Recommended for the workshop; drop the flag for production training runs you cannot afford to lose.

### Copy from output

The `nebius ai job create` output prints a job ID (e.g. `aijob-...`). Copy it:

```bash
JOB_ID=<job_id from output>
echo "JOB_ID=${JOB_ID}"
```

Optionally save `JOB_ID=...` into `.env`.

If you lost the job ID, list jobs and pick the right one:

```bash
nebius ai job list
```

Note: add `--parent-id "${PROJECT_ID}"` if you want to list jobs from a specific project.

### To customize

- **Different base model / data path** → edit `config.yaml` (uploaded in step 3).
- **Different GPU** → change `TRAIN_PLATFORM` and `TRAIN_PRESET` in `.env` (e.g., `gpu-h100-a`).
- **Smaller/cheaper run** → reduce `TRAIN_DISK_SIZE` if your image fits.

### Script equivalent

```bash
bash scripts/3_submit_finetune.sh
```

Idempotent (reuses an existing job with the same name) and saves `JOB_ID` to `.env`.

---

## Step 5 — Watch training and capture `RUN_ID`

**What is this?** Wait for the training job to finish and find the latest `output/run-YYYYMMDD-HHMMSS/` folder in the bucket. That folder contains the LoRA checkpoints; the next step's serving endpoint loads them.

### Commands

Tail logs in real time:

```bash
nebius ai job logs "${JOB_ID}" --follow
```

Or poll:

```bash
nebius ai job get "${JOB_ID}"
```

When state is `COMPLETED`, list the outputs (`S3_ENDPOINT` comes from `.env`; if you skipped step 3 set it to `https://storage.${NEBIUS_REGION}.nebius.cloud`):

```bash
aws s3 ls "s3://${BUCKET_NAME}/output/" --endpoint-url "${S3_ENDPOINT}"
LATEST_RUN="$(aws s3 ls "s3://${BUCKET_NAME}/output/" --endpoint-url "${S3_ENDPOINT}" \
  | awk '{print $2}' | sed 's#/##' | grep '^run-' | sort | tail -n1)"
echo "RUN_ID=${LATEST_RUN}"
```

### Copy from output

Save into `.env`:

```env
RUN_ID=run-YYYYMMDD-HHMMSS
```

### To customize

- **Pick a specific run** (not just the latest): set `RUN_ID=run-...` manually before deploying the endpoint.
- **Pick a different checkpoint within the run**: change `ENDPOINT_CHECKPOINT` in `.env` (default `checkpoint-50`).

### Script equivalent

```bash
bash scripts/4_watch_finetune.sh
```

Polls until completion (or timeout), discovers the latest `run-*` folder, and saves `RUN_ID` to `.env`.

---

## Step 6 — Deploy the serving endpoint (vLLM + LoRA)

**What is this?** A Serverless AI **endpoint** is a container with a public HTTPS URL. We start vLLM with the base Qwen model and tell it to load your LoRA adapter from the mounted bucket. Authentication is a bearer token that vLLM enforces.

### Commands

```bash
AUTH_TOKEN="$(openssl rand -hex 32)"
LORA_PATH="/workspace/data/output/${RUN_ID}/checkpoint-50"
echo "${LORA_PATH}"

nebius ai endpoint create \
  --parent-id "${PROJECT_ID}" \
  --name "workshop-qwen-endpoint-v2" \
  --image "vllm/vllm-openai:v0.18.0-cu130" \
  --container-command "python3 -m vllm.entrypoints.openai.api_server" \
  --args "--model Qwen/Qwen2.5-0.5B --enable-lora --lora-modules qwen-support=${LORA_PATH} --enable-auto-tool-choice --tool-call-parser hermes --host 0.0.0.0 --port 8000" \
  --platform "gpu-l40s-a" \
  --preset "1gpu-8vcpu-32gb" \
  --public \
  --container-port "8000" \
  --auth token \
  --token "${AUTH_TOKEN}" \
  --shm-size 16Gi \
  --volume "${BUCKET_ID}:/workspace/data:ro" \
  --subnet-id "${SUBNET_ID}" \
  --preemptible
```

Key flags:

- `--enable-lora --lora-modules qwen-support=...` — vLLM will expose the adapter as model id `qwen-support` in its OpenAI-compatible API.
- `--volume "...:ro"` — mounts the bucket read-only (the endpoint only needs to read the LoRA checkpoint).
- `--auth token --token "${AUTH_TOKEN}"` — vLLM checks `Authorization: Bearer ${AUTH_TOKEN}` on every request.
- `--public --container-port 8000` — exposes port 8000 on a public hostname.
- `--preemptible` — runs on cheaper preemptible capacity; Nebius can evict the endpoint at any time. Drop the flag for production deployments where you need uptime guarantees.

Wait until `RUNNING` and capture the public URL:

```bash
ENDPOINT_ID="<endpoint_id from create output>"
# If you lost the ID, list endpoints and pick the right one:
#   nebius ai endpoint list
# Note: add --parent-id "${PROJECT_ID}" to scope to a specific project.
nebius ai endpoint get "${ENDPOINT_ID}"
# Look for:
#   State:    RUNNING
#   Public:   <host:port>
```

Smoke test:

```bash
curl -sS "http://${ENDPOINT_PUBLIC_ENDPOINT}/v1/chat/completions" \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer ${AUTH_TOKEN}" \
  -d '{"model":"qwen-support","messages":[{"role":"user","content":"Does the API support Python 3.12?"}]}' \
  | jq -r '.choices[0].message.content // .'
```

### Copy from output

Save into `.env`:

```env
ENDPOINT_ID=<endpoint_id>
AUTH_TOKEN=<the token you generated above>
ENDPOINT_PUBLIC_ENDPOINT=<host:port from output>
```

### To customize

- **Different base model** → change `ENDPOINT_MODEL` in `.env` (must be supported by vLLM).
- **Different LoRA name in API** → change `ENDPOINT_LORA_NAME` (this is the model id you send in the JSON `model` field).
- **Different GPU/preset** → `ENDPOINT_PLATFORM` / `ENDPOINT_PRESET`.

### Script equivalent

```bash
bash scripts/5_create_endpoint.sh
bash scripts/6_test_endpoint.sh
```

Step 5 creates the endpoint and saves `ENDPOINT_ID` + `AUTH_TOKEN` + `ENDPOINT_PUBLIC_ENDPOINT` to `.env`. Step 6 waits for `RUNNING` and runs the smoke test.

---

## Step 7 — Deploy OpenClaw as a serverless gateway

**What is this?** OpenClaw is an AI gateway: it sits in front of your LLM, exposes an OpenAI-compatible API, manages providers, and adds agent capabilities. We deploy OpenClaw as a **CPU** serverless endpoint and configure it to route to the GPU endpoint from step 6.

This replaces the older "spin up a CPU VM and SSH into it" approach — no VMs, no SSH, just a serverless container.

### Commands

Generate a gateway token and build the OpenClaw config (gateway mode, single Nebius provider mapped to your custom LLM, default agent uses `nebius/qwen-support`):

```bash
OPENCLAW_GATEWAY_TOKEN="$(openssl rand -hex 32)"
echo "OPENCLAW_GATEWAY_TOKEN=${OPENCLAW_GATEWAY_TOKEN}"

OPENCLAW_CONFIG=$(cat <<EOF
{
  "gateway": {
    "mode": "local",
    "bind": "lan",
    "controlUi": {
      "dangerouslyAllowHostHeaderOriginFallback": true,
      "dangerouslyDisableDeviceAuth": true
    },
    "auth": { "mode": "token", "token": "${OPENCLAW_GATEWAY_TOKEN}" },
    "http": { "endpoints": { "chatCompletions": { "enabled": true } } }
  },
  "models": {
    "providers": {
      "nebius": {
        "baseUrl": "http://${ENDPOINT_PUBLIC_ENDPOINT}/v1",
        "apiKey": "${AUTH_TOKEN}",
        "api": "openai-completions",
        "models": [
          {
            "id": "qwen-support",
            "name": "qwen-support",
            "api": "openai-completions",
            "maxTokens": 256,
            "contextWindow": 32768
          }
        ]
      }
    }
  },
  "agents": {
    "defaults": { "model": { "primary": "nebius/qwen-support" } }
  }
}
EOF
)
OPENCLAW_CONFIG_B64="$(printf '%s' "${OPENCLAW_CONFIG}" | base64 | tr -d '\n')"
```

Create the OpenClaw endpoint. The container decodes the config into `/home/node/.openclaw/openclaw.json`, then runs `node dist/index.js gateway run`. `OPENCLAW_IMAGE`, `OPENCLAW_PLATFORM`, `OPENCLAW_PRESET`, `OPENCLAW_ENDPOINT_NAME`, and `OPENCLAW_PORT` all come from `.env`:

```bash
nebius ai endpoint create \
  --parent-id "${PROJECT_ID}" \
  --name "${OPENCLAW_ENDPOINT_NAME}" \
  --image "${OPENCLAW_IMAGE}" \
  --container-command bash \
  --args "-lc 'mkdir -p /home/node/.openclaw && echo ${OPENCLAW_CONFIG_B64} | base64 -d > /home/node/.openclaw/openclaw.json && cd /app && node dist/index.js gateway run --port ${OPENCLAW_PORT} --bind lan --allow-unconfigured'" \
  --platform "${OPENCLAW_PLATFORM}" \
  --preset "${OPENCLAW_PRESET}" \
  --public \
  --container-port "${OPENCLAW_PORT}" \
  --subnet-id "${SUBNET_ID}" \
  --env "OPENCLAW_GATEWAY_TOKEN=${OPENCLAW_GATEWAY_TOKEN}"
```

Key flags:

- `--image "${OPENCLAW_IMAGE}"` — defaults to `alpine/openclaw:2026.4.26` (pinned for reproducibility); change in `.env` to use a different version.
- `--platform "${OPENCLAW_PLATFORM}"` / `--preset "${OPENCLAW_PRESET}"` — defaults to `cpu-d3` / `8vcpu-32gb`. CPU only, no GPU needed for the gateway itself.
- No `--auth token` here. OpenClaw enforces auth itself via `auth.mode: token` in the config.

Wait until RUNNING:

```bash
OPENCLAW_ENDPOINT_ID="<endpoint_id from create output>"
# If you lost the ID, list endpoints and pick the right one:
#   nebius ai endpoint list
# Note: add --parent-id "${PROJECT_ID}" to scope to a specific project.
nebius ai endpoint get "${OPENCLAW_ENDPOINT_ID}"
# Look for:
#   State:    RUNNING
#   Public:   <host:port>
```

Smoke test (note `model: openclaw` — it routes to the default agent, which uses `nebius/qwen-support`):

```bash
curl -sS "http://${OPENCLAW_PUBLIC_ENDPOINT}/v1/chat/completions" \
  -H "Authorization: Bearer ${OPENCLAW_GATEWAY_TOKEN}" \
  -H "Content-Type: application/json" \
  -d '{"model":"openclaw","messages":[{"role":"user","content":"Say hello from OpenClaw serverless"}]}' \
  | jq -r '.choices[0].message.content // .'
```

### Verify routing (optional)

Use this when you want proof that **OpenClaw is really calling your GPU LLM endpoint**.
Send the same prompt directly to vLLM and then via OpenClaw; you should see
both requests hit the LLM endpoint (and similar answers come back).

Terminal A (optional log tail):

```bash
source scripts/activate.sh
nebius ai endpoint logs --follow "${ENDPOINT_ID}"
```

Terminal B (direct vLLM + OpenClaw):

```bash
source scripts/activate.sh

# Direct to vLLM
curl -sS "http://${ENDPOINT_PUBLIC_ENDPOINT}/v1/chat/completions" \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer ${AUTH_TOKEN}" \
  -d "{\"model\":\"qwen-support\",\"messages\":[{\"role\":\"user\",\"content\":\"How do I rotate API keys?\"}]}" | jq .

# Through OpenClaw
curl -sS "http://${OPENCLAW_PUBLIC_ENDPOINT}/v1/chat/completions" \
  -H "Authorization: Bearer ${OPENCLAW_GATEWAY_TOKEN}" \
  -H "Content-Type: application/json" \
  -d '{"model":"openclaw","messages":[{"role":"user","content":"How do I rotate API keys?"}]}' | jq .
```

If routing works, you’ll see a new request in Terminal A’s logs for each call.

### Copy from output

Save into `.env`:

```env
OPENCLAW_ENDPOINT_ID=<endpoint_id>
OPENCLAW_GATEWAY_TOKEN=<the token you generated above>
OPENCLAW_PUBLIC_ENDPOINT=<host:port from output>
```

### To customize

- **Add another provider/model** to OpenClaw → extend `models.providers` in the config JSON.
- **Different default agent model** → change `agents.defaults.model.primary`. Also update `OPENCLAW_MODEL` in `.env` for the script-driven flow.
- **Different OpenClaw image** → change `OPENCLAW_IMAGE` in `.env` (default `alpine/openclaw:2026.4.26`).

### Script equivalent

```bash
bash scripts/7_deploy_openclaw.sh
```

Generates the token, builds + base64-encodes the JSON config, creates the CPU endpoint, waits for RUNNING, runs the smoke test, and saves all three OpenClaw vars to `.env`.

---

## Step 8 — Triage tickets and escalate to Telegram

**What is this?** [`scripts/triage_runner.py`](scripts/triage_runner.py) reads `support_tickets.csv`, asks OpenClaw via HTTP for each ticket, and sends a Telegram message whenever the answer looks bad (empty, error keywords, or the model gets stuck looping). It also sends a final summary message (`answered=N, escalated=M`) if Telegram credentials are set — it is normal to see *only* the summary when `escalated=0`.

### Commands

```bash
source scripts/activate.sh
python3 scripts/triage_runner.py
```

The runner reads from the environment:

- `OPENCLAW_PUBLIC_ENDPOINT` and `OPENCLAW_GATEWAY_TOKEN` (from step 7)
- `TELEGRAM_BOT_TOKEN` and `TELEGRAM_CHAT_ID` (from step 2 — leave empty to skip escalations)

It writes `triage_results.json` and `triage_results.csv` in the current directory.

### To customize

- **Different tickets file** → set `TRIAGE_TICKETS_CSV=/path/to/your.csv`.
- **Different output dir** → set `TRIAGE_RESULTS_DIR=/path/to/dir`.
- **Tighten/loosen the escalation rules** → edit `should_escalate()` in `scripts/triage_runner.py`.
- **Different OpenClaw model id** → set `OPENCLAW_MODEL_ID` (defaults to `openclaw`).

### Script equivalent

```bash
bash scripts/8_run_triage.sh
```

Same thing, but loads `.env` for you and validates the OpenClaw vars are present before launching Python.

---

## Cleanup

When you are done, tear down the GPU endpoint, OpenClaw endpoint, training job, bucket, and service account so they stop billing.

### Manual

```bash
source scripts/activate.sh
nebius ai endpoint delete "${OPENCLAW_ENDPOINT_ID}"
nebius ai endpoint delete "${ENDPOINT_ID}"
nebius ai job delete "${JOB_ID}"

# Empty the bucket first, then delete it (S3_ENDPOINT comes from .env)
aws s3 rm "s3://${BUCKET_NAME}" --recursive --endpoint-url "${S3_ENDPOINT}"
nebius storage bucket delete-by-name --name "${BUCKET_NAME}" --parent-id "${PROJECT_ID}"

# Service account
SA_ID="$(nebius iam service-account get-by-name --name object-storage-sa-workshop --parent-id "${PROJECT_ID}" --format jsonpath='{.metadata.id}')"
nebius iam service-account delete "${SA_ID}"
```

### Script equivalent

```bash
bash scripts/cleanup.sh
# Skip per-resource confirmations:
ASSUME_YES=1 bash scripts/cleanup.sh
```

The script reads IDs from `.env` (or resolves them by name as a fallback) and prompts before each deletion.
