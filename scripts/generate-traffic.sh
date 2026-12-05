#!/usr/bin/env bash
# Sends a realistic mix of requests to the MediGuard API so the Kibana
# dashboard has data: creates (201), reads (200), not-found (404) and
# validation errors (422).
#
# Usage:  scripts/generate-traffic.sh [base_url] [rounds]
#         scripts/generate-traffic.sh http://mediguard.local 30
set -euo pipefail
BASE="${1:-http://mediguard.local}"
ROUNDS="${2:-30}"
JSON='Content-Type: application/json'

for i in $(seq 1 "$ROUNDS"); do
  id=$(curl -s -X POST "$BASE/patients" -H "$JSON" \
        -d "{\"name\":\"Load Test $i\",\"age\":$((20 + i % 60))}" \
        | python3 -c 'import sys,json; print(json.load(sys.stdin)["id"])')
  curl -s -o /dev/null -X POST "$BASE/patients/$id/vitals" -H "$JSON" \
        -d "{\"heart_rate\":$((60 + RANDOM % 40)),\"systolic\":$((110 + RANDOM % 30)),\"diastolic\":$((70 + RANDOM % 15)),\"spo2\":$((94 + RANDOM % 6))}"
  curl -s -o /dev/null "$BASE/patients/$id"
  curl -s -o /dev/null "$BASE/patients/999999"                       # 404
  curl -s -o /dev/null -X POST "$BASE/patients/$id/vitals" -H "$JSON" \
        -d '{"heart_rate":70,"systolic":110,"diastolic":70,"spo2":150}'   # 422
  curl -s -o /dev/null "$BASE/version"
  sleep 0.3
done
echo "Sent $((ROUNDS * 6)) requests to $BASE"
