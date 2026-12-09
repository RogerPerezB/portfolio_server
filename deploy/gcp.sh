#!/usr/bin/env bash
# Deploys the server to Google Cloud Run:
#   - the JSON data lives in a Cloud Storage bucket mounted at /data, so it survives restarts
#   - the in-process scheduler is off; a Cloud Scheduler job calls POST /tasks/refresh every
#     10 minutes instead, which also keeps an instance warm (no cold start for visitors)
#   - the Intervals.icu key, if the portfolio-intervals-api-key secret exists, comes from
#     Secret Manager
#
#   deploy/gcp.sh                      uses the current gcloud project
#   PROJECT=my-project deploy/gcp.sh
#
# Safe to run again: anything that already exists is reused.
set -euo pipefail

# gcloud keeps its sign-in in ~/.config/gcloud, or ~/.gcloud when ~/.config is not writable.
if [ -z "${CLOUDSDK_CONFIG:-}" ] && [ ! -w "$HOME/.config" ]; then
  export CLOUDSDK_CONFIG="$HOME/.gcloud"
fi
GCLOUD="$(command -v gcloud || echo /opt/homebrew/share/google-cloud-sdk/bin/gcloud)"

PROJECT="${PROJECT:-$("$GCLOUD" config get-value project 2>/dev/null)}"
REGION="${REGION:-northamerica-northeast1}"
SERVICE=portfolio-server
BUCKET="${BUCKET:-$PROJECT-portfolio-data}"
SA_NAME=portfolio-server
SA="$SA_NAME@$PROJECT.iam.gserviceaccount.com"
TOKEN_SECRET=portfolio-tasks-token
INTERVALS_SECRET=portfolio-intervals-api-key
JOB=portfolio-server-refresh
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

gc() { "$GCLOUD" --quiet --project "$PROJECT" "$@"; }
say() { printf '\n==> %s\n' "$*"; }

[ -n "$PROJECT" ] || { echo "No project: run  gcloud config set project YOUR_PROJECT_ID" >&2; exit 1; }

say "Enabling APIs in $PROJECT"
gc services enable run.googleapis.com cloudbuild.googleapis.com artifactregistry.googleapis.com \
  cloudscheduler.googleapis.com secretmanager.googleapis.com storage.googleapis.com

say "Service account"
gc iam service-accounts describe "$SA" >/dev/null 2>&1 ||
  gc iam service-accounts create "$SA_NAME" --display-name "Portfolio server"

say "Bucket gs://$BUCKET"
gc storage buckets describe "gs://$BUCKET" >/dev/null 2>&1 ||
  gc storage buckets create "gs://$BUCKET" --location "$REGION" --uniform-bucket-level-access
gc storage buckets add-iam-policy-binding "gs://$BUCKET" \
  --member "serviceAccount:$SA" --role roles/storage.objectUser >/dev/null

say "Secrets"
if ! gc secrets describe "$TOKEN_SECRET" >/dev/null 2>&1; then
  openssl rand -hex 32 | tr -d '\n' |
    gc secrets create "$TOKEN_SECRET" --data-file=- --replication-policy automatic
fi
gc secrets add-iam-policy-binding "$TOKEN_SECRET" --member "serviceAccount:$SA" \
  --role roles/secretmanager.secretAccessor >/dev/null
secrets="TASKS_TOKEN=$TOKEN_SECRET:latest"
if [ -n "$(gc secrets versions list "$INTERVALS_SECRET" --filter state=enabled --limit 1 --format 'value(name)' 2>/dev/null)" ]; then
  gc secrets add-iam-policy-binding "$INTERVALS_SECRET" --member "serviceAccount:$SA" \
    --role roles/secretmanager.secretAccessor >/dev/null
  secrets="$secrets,INTERVALS_API_KEY=$INTERVALS_SECRET:latest"
else
  echo "No $INTERVALS_SECRET secret yet: the sleep widget will say 'No score yet' until it is added."
fi

say "Image repository"
gc artifacts repositories describe cloud-run-source-deploy --location "$REGION" >/dev/null 2>&1 ||
  gc artifacts repositories create cloud-run-source-deploy --location "$REGION" \
    --repository-format docker --description "Images built by gcloud run deploy --source"

say "Building and deploying $SERVICE"
gc run deploy "$SERVICE" --region "$REGION" --source "$ROOT" \
  --service-account "$SA" --allow-unauthenticated \
  --port 8000 --cpu 1 --memory 512Mi --cpu-boost \
  --min-instances 0 --max-instances 1 \
  --execution-environment gen2 \
  --add-volume name=data,type=cloud-storage,bucket="$BUCKET" \
  --add-volume-mount volume=data,mount-path=/data \
  --set-env-vars "DB_FILE_PATH=/data/telemetry_db.json,RUN_SCHEDULER=false" \
  --set-secrets "$secrets"
URL="$(gc run services describe "$SERVICE" --region "$REGION" --format 'value(status.url)')"

say "Scheduler job $JOB (every 10 minutes)"
TOKEN="$(gc secrets versions access latest --secret "$TOKEN_SECRET")"
common=(--location "$REGION" --schedule "*/10 * * * *" --time-zone "America/Toronto"
  --uri "$URL/tasks/refresh" --http-method POST --attempt-deadline 60s)
if gc scheduler jobs describe "$JOB" --location "$REGION" >/dev/null 2>&1; then
  gc scheduler jobs update http "$JOB" "${common[@]}" --update-headers "X-Tasks-Token=$TOKEN" >/dev/null
else
  gc scheduler jobs create http "$JOB" "${common[@]}" --headers "X-Tasks-Token=$TOKEN" >/dev/null
fi
gc scheduler jobs run "$JOB" --location "$REGION"

say "Checking"
curl -fsS "$URL/health" && echo
echo
echo "Live at $URL"
