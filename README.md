# Workshop: Fine-Tune, Serve, and Triage with OpenClaw

Build a complete support-triage pipeline on Nebius Serverless AI:

1. Fine-tune `Qwen2.5-0.5B` on a small FAQ dataset using Axolotl on a GPU job.
2. Serve the LoRA-adapted model with vLLM as a public GPU endpoint.
3. Deploy [OpenClaw](https://github.com/openclaw/openclaw) as a serverless CPU endpoint that routes through the model.
4. Triage tickets from `support_tickets.csv` and escalate failures to Telegram (plus a summary message). This happens in the local `triage_runner.py` script, not inside OpenClaw.

## Architecture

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

## Two ways to run this

**Learn the CLI (recommended for first-timers).**
Follow [LIVE_DEMO_PLAYBOOK.md](LIVE_DEMO_PLAYBOOK.md) step by step. It runs `nebius ai job create`, `nebius ai endpoint create`, `aws s3 cp`, and `curl` directly so you understand how Nebius Serverless AI works. Each step has a "What is this?" callout, the raw commands to run, what to copy into `.env`, and how to customize.

**Quick path with scripts.**
The numbered scripts in [`scripts/`](scripts/) do the same thing as the playbook steps and auto-persist outputs (job IDs, endpoint URLs, tokens) into `.env` so the next script picks them up. Run them one by one — each prints what it did and what to do next:

```bash
git clone https://github.com/MarouaneKhoukh/nebius-openclaw-workshop.git
cd nebius-openclaw-workshop
cp .env.example .env
# Open .env and fill PROJECT_ID, TELEGRAM_BOT_TOKEN, TELEGRAM_CHAT_ID

bash scripts/1_check_prereqs.sh        # check CLIs, resolve project + subnet
bash scripts/2_bootstrap_storage.sh    # create bucket and upload training data
bash scripts/3_submit_finetune.sh      # submit fine-tuning job
bash scripts/4_watch_finetune.sh       # wait for training to finish (long-running)
bash scripts/5_create_endpoint.sh      # create vLLM serving endpoint
bash scripts/6_test_endpoint.sh        # wait until RUNNING + sample inference
bash scripts/7_deploy_openclaw.sh      # deploy OpenClaw serverless gateway
bash scripts/8_run_triage.sh           # triage tickets, escalate to Telegram
```

You can also re-run any single script to redo one step (e.g. `bash scripts/5_create_endpoint.sh` after editing `ENDPOINT_PRESET` in `.env`). Each script reads `.env` and writes its outputs back, so steps stay consistent.

By default, the create scripts (steps `3`, `5`, `7`) **reuse** an existing resource with the same `<RESOURCE>_ID`/name to make re-runs fast. If the previous resource failed, was cancelled, or you changed the script (e.g. added flags) and want a fresh attempt, pass `--force` (or `FORCE=1`):

```bash
bash scripts/3_submit_finetune.sh --force   # delete the existing job and submit a new one
bash scripts/5_create_endpoint.sh --force   # delete the existing endpoint and create a new one
bash scripts/7_deploy_openclaw.sh --force   # delete the existing OpenClaw gateway and redeploy
```

## Prerequisites

- A Nebius project with quota for one L40S GPU.
- The [Nebius CLI](https://docs.nebius.com/cli) (`nebius auth login`, `nebius profile create`).
- AWS CLI v2 (`scripts/1_check_prereqs.sh` will auto-install `aws`/`jq`/`curl` if missing).
- A Telegram bot + chat id for escalations (existing bots are fine; see Step 2 of the playbook).

## New terminal? Load `.env` first

```bash
source scripts/activate.sh
```

The numbered scripts already load `.env` themselves — you only need this for ad-hoc `nebius`/`aws`/`curl` commands typed in a fresh terminal.

## Cleanup

```bash
bash scripts/cleanup.sh
```

Or delete resources manually using the Cleanup section of the playbook.

## Layout

```text
.
├── LIVE_DEMO_PLAYBOOK.md      # full step-by-step walkthrough
├── README.md                  # this file
├── .env.example               # config template
├── config.yaml                # Axolotl training config
├── faq_train.jsonl            # training data
├── support_tickets.csv        # tickets fed into the triage runner
└── scripts/
    ├── lib.sh                 # shared helpers (load_env, save_env, wait_endpoint_running, ...)
    ├── activate.sh            # source in a new terminal to load .env
    ├── 1_check_prereqs.sh
    ├── 2_bootstrap_storage.sh
    ├── 3_submit_finetune.sh
    ├── 4_watch_finetune.sh
    ├── 5_create_endpoint.sh
    ├── 6_test_endpoint.sh
    ├── 7_deploy_openclaw.sh
    ├── 8_run_triage.sh
    ├── cleanup.sh             # delete all workshop resources
    ├── run_all.sh             # internal: chain steps 1..8 (used for testing the pipeline)
    └── triage_runner.py       # called by 8_run_triage.sh
```

## Useful links

- [Nebius Serverless AI docs](https://docs.nebius.com/serverless)
- [Managing jobs and endpoints](https://docs.nebius.com/serverless/jobs/manage)
- [Fine-tuning with Axolotl tutorial](https://docs.nebius.com/serverless/tutorials/fine-tuning)
- [vLLM endpoint tutorial](https://docs.nebius.com/serverless/tutorials/deploy-model)
- [Nebius CLI AI reference](https://docs.nebius.com/cli/reference/ai/index)
- [Serverless Cookbook](https://github.com/mnrozhkov/serverless-cookbook)
