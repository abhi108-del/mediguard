#!/usr/bin/env bash
# Starts the GitHub-webhook relay for Jenkins.
#
# Why a relay: Jenkins runs on a laptop with no public address, so GitHub cannot
# reach it directly. GitHub posts push events to a smee.io channel; this small
# container keeps an outbound connection to that channel and forwards each event
# to Jenkins' /github-webhook/ endpoint. Jenkins is never exposed to the internet,
# and every payload is verified against the shared webhook secret.
#
# Usage:   ci/webhook-relay.sh https://smee.io/<your-channel>
# Re-run it any time (it replaces the old relay). It restarts automatically
# with Docker, so normally you run it once.
set -euo pipefail

SMEE_URL="${1:?usage: ci/webhook-relay.sh https://smee.io/<your-channel>}"
# Jenkins' fixed address on the minikube Docker network (set with
# `docker network connect --ip 192.168.49.100 minikube jenkins`).
# The ?relay=smee suffix matters: smee-client strips a trailing "/" from the
# target, Jenkins then redirects to add it back, and the redirect turns the
# POST into a GET (HTTP 405). Ending the URL with a query keeps the slash.
JENKINS_HOOK="http://192.168.49.100:8080/github-webhook/?relay=smee"
SMEE_CLIENT="smee-client@5.0.0"   # pinned, like every other tool in the pipeline

docker rm -f webhook-relay >/dev/null 2>&1 || true
# Fixed address: a container that restarts with Docker before minikube would
# otherwise take the first free address, 192.168.49.2, which minikube needs.
RELAY_IP="192.168.49.101"

docker run -d --name webhook-relay --restart unless-stopped \
    --network minikube --ip "$RELAY_IP" --user node \
    node:22-alpine \
    npx --yes "$SMEE_CLIENT" --url "$SMEE_URL" --target "$JENKINS_HOOK"

echo "Relay started; waiting for it to connect..."
sleep 15
docker logs webhook-relay 2>&1 | tail -5
