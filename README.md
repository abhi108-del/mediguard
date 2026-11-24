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

## Run locally (Phase 1)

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

## Repository layout

```
app/              FastAPI application
  main.py         routes + JSON access-log middleware
  db.py           SQLAlchemy models (Patient, Vital), engine
  models.py       pydantic request/response schemas
  version.py      BUILD_VERSION from env
  static/         web page
tests/            pytest API tests
Dockerfile        non-root image, healthcheck
docker-compose.yml  api + postgres for local dev
requirements*.txt
ROADMAP.md        full phase-by-phase build plan
```

See `ROADMAP.md` for the full pipeline build plan (Jenkins, Kubernetes, Ansible, Vault, ELK, DevSecOps gate).
