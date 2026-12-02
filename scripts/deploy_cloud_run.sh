#!/usr/bin/env bash
# Deploy the server code to Cloud Run.
#
# Production images carry prepared models and pinned AI packages, so a plain
# `gcloud run deploy --source .` would build without them and fail to start.
# This layers the current app/ code over the known-good production base image,
# starts it as a tagged preview without traffic, checks its health, and only
# then moves all traffic to it. The previous version stays for rollback.
#
#   scripts/deploy_cloud_run.sh            # from the repository, on your Mac
set -euo pipefail

PROJECT=visitadvisor-joan-20260920
REGION=europe-west4
SERVICE=visitadvisor-api
REPO=europe-west4-docker.pkg.dev/$PROJECT/cloud-run-source-deploy/$SERVICE
# Full production image (models, torch, pinned packages). Change only when the
# Python dependencies themselves change.
BASE_IMAGE=${BASE_IMAGE:-$REPO@sha256:e77278c67914e22b52764c52d29eeb0e9595d84206d0a071fa09591768a8c520}

cd "$(dirname "$0")/.."
if [ -n "$(git status --porcelain -- app)" ]; then
  echo "app/ has uncommitted changes; pull or commit first." >&2
  exit 1
fi
COMMIT=$(git rev-parse --short HEAD)
SUFFIX="c${COMMIT}-$(date +%m%d%H%M)"
IMAGE="$REPO:$SUFFIX"

LAYER=$(mktemp -d)
trap 'rm -rf "$LAYER"' EXIT
cp -R app "$LAYER/app"
find "$LAYER" -name __pycache__ -prune -exec rm -rf {} +
cat > "$LAYER/Dockerfile" <<DOCKER
FROM $BASE_IMAGE
USER root
RUN rm -rf /app/app
COPY app /app/app
USER visitadvisor
DOCKER

echo "1/4 Building $IMAGE"
gcloud builds submit "$LAYER" --tag "$IMAGE" --project "$PROJECT" --quiet

echo "2/4 Starting version $SERVICE-$SUFFIX (no traffic yet)"
gcloud run deploy "$SERVICE" --image "$IMAGE" --region "$REGION" --project "$PROJECT" \
  --revision-suffix "$SUFFIX" --no-traffic --tag preview --quiet

URL=$(gcloud run services describe "$SERVICE" --region "$REGION" --project "$PROJECT" \
  --format='value(status.traffic[].url)' | tr ';' '\n' | grep 'preview---' | head -1)
echo "3/4 Checking $URL"
# A version without traffic is asleep: its first answer waits for the
# recognition model to load (about a minute). Keep asking for up to 4 minutes.
for path in /health /health/database; do
  for attempt in $(seq 1 12); do
    if curl -fsS --max-time 60 "$URL$path" >/dev/null 2>&1; then
      echo "    $path ok"
      continue 2
    fi
    echo "    $path not ready yet (try $attempt/12), waiting…"
    sleep 20
  done
  echo "The new version is not healthy ($path). Visitors stay on the old version." >&2
  echo "Look at its logs: Cloud Run > $SERVICE > Revisions > $SERVICE-$SUFFIX" >&2
  exit 1
done

echo "4/4 Moving all traffic to $SERVICE-$SUFFIX"
gcloud run services update-traffic "$SERVICE" --region "$REGION" --project "$PROJECT" \
  --to-revisions "$SERVICE-$SUFFIX=100" --quiet
echo "Done. Roll back with:"
echo "  gcloud run services update-traffic $SERVICE --region $REGION --to-revisions <previous-revision>=100"
