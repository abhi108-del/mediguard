# MediGuard

A DevSecOps-hardened CI/CD pipeline for a healthcare microservice.
CSE 816 — Software Production Engineering, Capstone Project.

A small **Patient Records & Vitals API** (FastAPI + PostgreSQL) wrapped in a
full, automated DevOps pipeline where **security is a gate, not an afterthought**:
every change is scanned, its image is signed and verified, secrets come from
Vault, and only a clean, signed build reaches Kubernetes — observable in ELK.

## Application

| Endpoint | Purpose |
|---|---|
| `POST /patients` | create a patient `{name, age}` |
| `POST /patients/{id}/vitals` | record vitals `{heart_rate, systolic, diastolic, spo2}` |
| `GET /patients/{id}` | patient + vitals history |
| `GET /health` | liveness/readiness probe |
| `GET /version` | current build version (changes visibly after each deploy) |
| `GET /` | web page: add patient, record vitals, view history |

Every request emits one JSON log line (ts, req id, endpoint, status, latency, build) → shipped to Elasticsearch.

## Run locally

### Option A — plain Python (fastest, uses SQLite)

```bash
python3 -m venv .venv
source .venv/bin/activate
pip install -r requirements-dev.txt
BUILD_VERSION=local uvicorn app.main:app --reload
```

Open http://localhost:8000 — add a patient, record vitals, fetch history.

### Option B — Docker Compose (app + PostgreSQL, matches production)

```bash
docker compose up --build
```

Open http://localhost:8000.

### Run the tests

```bash
pip install -r requirements-dev.txt
pytest
```

## CI pipeline (Jenkins)

`Jenkinsfile` runs on every push to `main`. GitHub sends a webhook to a smee.io
channel; the `webhook-relay` container (`ci/webhook-relay.sh`) forwards it to
Jenkins, so builds start within seconds. Hourly SCM polling is a fallback; a failed build emails the team.

| Stage | What it does |
|---|---|
| Checkout | pulls the repo |
| Test | builds the Dockerfile's `test` stage and runs pytest in it; any failure, or line+branch coverage below **90%**, stops the pipeline; JUnit and coverage reports archived |
| Build image | builds the `runtime` stage as `2023108/mediguard:<build#>` with `BUILD_VERSION=<build#>` baked in |
| Security scan | in parallel: **Bandit** (SAST on `app/`, fails on HIGH severity); **Trivy 0.69.3** image scan (fails on fixable HIGH/CRITICAL CVEs) plus a CycloneDX **SBOM**; **Trivy IaC + secret scan** of the repository (fails on HIGH/CRITICAL misconfigurations not accepted in `.trivyignore.yaml`, or on any committed secret); all reports archived |
| Smoke test | starts the image and checks `/version` returns the new build number |
| Push | pushes `:<build#>` and `:latest` to Docker Hub |
| Sign image | **Cosign** signs the pushed digest and attaches the SBOM as a signed attestation; both are verified before deploy |
| Deploy | runs the Ansible `app_deploy` role: credentials from Vault, Kyverno-admitted rolling update to `:<build#>`, then self-tests (version, database, front door, network isolation) |

The Dockerfile is multi-stage: `test` (dev deps + tests, CI only) and `runtime`
(app only, non-root) — test code never ships in the deployed image.

## Logging (ELK)

Filebeat (DaemonSet) tails every pod log in the `mediguard` namespace →
Logstash parses the API's JSON access logs into `mediguard.*` fields and drops
health-probe noise → Elasticsearch (`mediguard-logs-*`) → Kibana dashboard
(requests over time, status codes, latency, build version).

```bash
cd ansible && ansible-playbook elk.yml          # deploy the stack, dashboard and alert rules
```

Kibana: http://kibana.local. The dashboard (`elk/kibana/mediguard-dashboard.ndjson`)
and two alert rules are loaded by the `elk` role: **API server errors** (any HTTP
5xx in 5 minutes) and **possible patient-record enumeration** (more than 20
requests for unknown patients in 1 minute). Alerts are written to the
`mediguard-alerts` index (Discover → *MediGuard alerts*). Failed Jenkins builds
send an email.

## Secrets (Vault)

Database credentials live only in HashiCorp Vault (`vault/`, `ansible/vault.yml`).
Every deploy reads them with a read-only token and syncs them into Kubernetes;
nothing secret is stored in Git. `cd ansible && ansible-playbook vault.yml`
deploys and unseals Vault and self-tests least-privilege access;
`-e rotate_db_password=true` rotates the database password.

## Admission control (Kyverno)

Kyverno enforces five policies in the `mediguard` namespace (`policies/`):
only images signed by the pipeline's Cosign key may run, and every pod must be
non-root, use pinned image versions, set CPU/memory limits and disallow
privilege escalation. `cd ansible && ansible-playbook kyverno.yml` installs
Kyverno, applies the policies and self-tests that they reject what they should.

## Front door, autoscaling and network isolation

The app is served at **http://mediguard.local** (Kibana at http://kibana.local)
through the Kubernetes **Gateway API**, implemented by Envoy Gateway
(`platform/`, `ansible/platform.yml`). A HorizontalPodAutoscaler runs 2–6 API
pods on CPU, rolling updates are zero-downtime, and NetworkPolicies make the
namespace default-deny with PostgreSQL reachable only from the API. Every
deploy self-tests all of this. `loadtest/run-loadtest.sh` drives a Locust
clinician scenario through the front door to show the autoscaler at work.

## Repository layout

```
app/              FastAPI application
  main.py         routes + JSON access-log middleware
  db.py           SQLAlchemy models (Patient, Vital), engine
  models.py       pydantic request/response schemas
  version.py      BUILD_VERSION from env
  static/         web page
tests/            pytest API tests
Dockerfile        multi-stage: test (CI) + runtime (non-root, healthcheck)
Jenkinsfile       CI/CD pipeline: test -> build -> scan -> smoke test -> push -> deploy
k8s/              Kubernetes manifests (namespace, postgres, api, hpa, httproute, networkpolicy)
platform/         Gateway API entry point (Envoy Gateway: GatewayClass, Gateway, proxy sizing)
ansible/          playbooks + roles: app_deploy (run by Jenkins), platform, elk, kyverno, vault
loadtest/         Locust clinician scenario + run-loadtest.sh
ci/               install-jenkins-tools.sh (kubectl, Ansible, Cosign inside Jenkins), webhook-relay.sh
elk/              Elasticsearch, Logstash, Kibana, Filebeat (namespace: logging)
scripts/          generate-traffic.sh (sample requests for the dashboard)
cosign/           cosign.pub (public key that verifies our image signatures)
policies/         Kyverno admission policies (signature, non-root, tags, limits, escalation)
vault/            HashiCorp Vault server (persistent, sealed at rest)
docs/             runbook.md (operate & troubleshoot), design-decisions.md (why each tool/setting)
docker-compose.yml  api + postgres for local dev
requirements*.txt
```
