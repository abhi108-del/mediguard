#!/usr/bin/env bash
# Drive load at MediGuard through the front door and watch it autoscale.
#
#   loadtest/run-loadtest.sh                # headless: 60 users for 4 minutes
#   USERS=100 DURATION=6m loadtest/run-loadtest.sh
#   MODE=ui loadtest/run-loadtest.sh        # Locust web UI at http://localhost:8089
#
# In a second terminal, watch the autoscaler react:
#   watch -n 2 kubectl get hpa,pods -n mediguard
#
# Requires platform.yml (edge proxy on :80) and a deployed app.
set -euo pipefail

LOCUST_IMAGE="locustio/locust:2.43.4"
USERS="${USERS:-60}"
SPAWN_RATE="${SPAWN_RATE:-10}"
DURATION="${DURATION:-4m}"
MODE="${MODE:-headless}"
TARGET="http://mediguard.local"

HERE="$(cd "$(dirname "$0")" && pwd)"
mkdir -p "$HERE/reports"
STAMP="$(date +%Y%m%d-%H%M%S)"

# Host networking: the container uses the laptop's own :80 (the edge proxy),
# so the requests take exactly the same path as a browser.
COMMON=(--rm --network host --add-host mediguard.local:127.0.0.1
        -v "$HERE:/mnt/locust" "$LOCUST_IMAGE" -f /mnt/locust/locustfile.py --host "$TARGET")

if [ "$MODE" = "ui" ]; then
  echo "Locust UI: http://localhost:8089  (Ctrl+C to stop)"
  docker run "${COMMON[@]}"
else
  echo "Load test: $USERS clinicians, +$SPAWN_RATE/s, for $DURATION against $TARGET"
  docker run "${COMMON[@]}" --headless -u "$USERS" -r "$SPAWN_RATE" -t "$DURATION" \
    --html "/mnt/locust/reports/locust-$STAMP.html" --csv "/mnt/locust/reports/locust-$STAMP"
  echo "Report: loadtest/reports/locust-$STAMP.html"
fi
