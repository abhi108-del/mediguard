# MediGuard — Build Roadmap

The order below is deliberate: each phase produces something you can **run and
commit** before the next one depends on it. Don't skip ahead — a working baseline
pipeline (Phases 1–3) is worth far more marks than a half-built fancy one.

**Calendar** (demo window 07–12 Dec):

| Dates | Phase | Outcome |
|---|---|---|
| Nov 24–25 | 0 + 1 | App runs locally + in Docker; repo on GitHub; both teammates cloning |
| Nov 26–28 | 2 | Jenkins builds, tests, pushes image on every push |
| Nov 29–Dec 1 | 3 | Deploys to Kubernetes via Ansible; logs visible in Kibana ← **mandatory pipeline done** |
| Dec 2 | 4 | Scan gate (Bandit + Trivy) blocks bad builds |
| Dec 3 | 5 | Cosign sign/verify + Kyverno admission policy |
| Dec 4–5 | 6 | HPA + Locust, report, screen recording |
| Dec 6 | — | Full rehearsal |

**Marks reminder:** the viva grades *you* individually. Commit your own work under
your own name as you go — both teammates must have real, spread-out Git history.
Don't let one person push everything at the end.

---

## Phase 0 — Prerequisites (do once, both teammates)

Install on each laptop (16 GB RAM, 4 cores, ~35 GB free recommended):

- Docker + Docker Compose
- `kubectl` and **minikube**
- Jenkins (run on the host, not inside minikube — saves cluster RAM)
- Ansible
- `git`, Python 3.12
- Accounts: GitHub repo (private), Docker Hub

Create the GitHub repo, push this starter, and have **both** teammates clone it:

```bash
cd mediguard
git init
git add .
git commit -m "Phase 1: patient API, tests, Dockerfile, compose"
git branch -M main
git remote add origin git@github.com:<you>/mediguard.git
git push -u origin main
```

**Checkpoint:** repo is on GitHub, both teammates can clone and run it.

---

## Phase 1 — Application + container (DONE, provided)

Already built and tested for you:

- FastAPI patient/vitals API with `/health`, `/version`, JSON access logs
- pytest suite (6 tests, all passing)
- Dockerfile (non-root, healthcheck) + docker-compose (api + Postgres)

**Do now:**
1. `pip install -r requirements-dev.txt && pytest` → 6 pass
2. `docker compose up --build` → open http://localhost:8000, add a patient, record vitals
3. Read `app/main.py`, `app/db.py`, `tests/test_api.py` until you can explain every line (viva).
4. Commit.

**Checkpoint:** app runs in Docker, web page shows the build version, tests green.

---

## Phase 2 — Jenkins CI (build → test → push)

Goal: a push to `main` automatically builds the image, runs tests, and pushes to Docker Hub.

Files you'll add: `Jenkinsfile`.

Stages:
1. **Checkout** — Jenkins pulls the repo.
2. **Build** — `docker build -t <user>/mediguard:$BUILD_NUMBER .`
3. **Test** — run `pytest` (in a container or venv). Fail the build if any test fails.
4. **Push** — log in to Docker Hub, push the tagged image. (Credentials come from Vault in Phase 5; use Jenkins credentials for now.)

Wiring:
- Jenkins job = *Pipeline from SCM*, pointing at your repo's `Jenkinsfile`.
- Enable **GitHub hook trigger for GITScm polling** and add a GitHub webhook → your Jenkins URL. (Use `ngrok` if Jenkins is on localhost.)

**Checkpoint:** push a trivial change → Jenkins runs green → a new image tag appears on Docker Hub. This alone satisfies the CI/CD rubric line.

---

## Phase 3 — Kubernetes + Ansible + ELK (the mandatory pipeline)

This is the heaviest phase. Goal: Jenkins deploys the pushed image to minikube via
an Ansible playbook, and application logs show up on a Kibana dashboard.

Files you'll add: `k8s/` manifests, `ansible/` roles, `elk/` config.

### 3a. Kubernetes manifests (`k8s/`)
- `namespace.yaml`
- `postgres.yaml` — Deployment + Service + PVC (or a StatefulSet)
- `api-deployment.yaml` — Deployment (2 replicas), `readinessProbe`/`livenessProbe` → `/health`, **resource requests/limits**, **runAsNonRoot** (needed for Kyverno later), image tag templated
- `api-service.yaml` — Service (NodePort or via `minikube service`)
- Rolling-update strategy so deploys are zero-downtime.

### 3b. Ansible roles (`ansible/`)
Build the roles from your proposal: `common`, `docker`, `k8s`, `elk`, `vault`,
`security`, `app_deploy`. Start with `app_deploy` (the one Jenkins calls):
`kubectl set image` or `kubectl apply` with the new tag.

Add a **Deploy** stage to the `Jenkinsfile` that runs `ansible-playbook`.

### 3c. ELK + logging
- Deploy Elasticsearch (single node, 1 GB heap), Logstash, Kibana, Filebeat.
- Filebeat tails the API pod logs (already JSON) → Logstash → Elasticsearch.
- Build a Kibana dashboard: requests over time, status codes, latency, build version.

**Checkpoint (biggest milestone):** push a change → Jenkins builds, tests, pushes,
and deploys to minikube → refresh http://… shows the new `/version` → the request
appears on the Kibana dashboard within a few seconds.

---

## Phase 4 — DevSecOps scan gate (first innovation marks)

Goal: a vulnerable build never deploys.

Add a **Scan** stage to the `Jenkinsfile`, *before* push/deploy:
- **Bandit** — Python SAST on `app/`.
- **Trivy** — scan the Python dependencies and the built image.
- Fail the build on any `HIGH`/`CRITICAL`. Keep a committed `.trivyignore` /
  threshold config with any documented exceptions.

**Demo artifact:** create a branch that adds a known-vulnerable dependency. Pushing
it turns the pipeline red at the Scan stage; the bad build is never pushed.

**Checkpoint:** clean push → green; vulnerable branch → red at Scan, no deploy.

---

## Phase 5 — Supply-chain + policy-as-code

### 5a. Cosign (sign & verify)
- After a clean scan, sign the image with Cosign; push with the build-number tag.
- Verify the signature at deploy time; an unsigned/tampered image is refused.

### 5b. Vault (secrets)
- Move the Postgres password, Docker Hub token, and Cosign key into **HashiCorp
  Vault** (dev mode for the demo, with an auto-unseal script).
- Jenkins and the deploy step pull secrets from Vault at run time — nothing in Git.

### 5c. Kyverno (admission policy)
- Policy that rejects any pod that runs as root, uses `:latest`, or has no resource
  limits. (Your manifests from Phase 3 already comply.)

**Demo artifacts:** try to deploy an unsigned image → refused; try to deploy a
root pod → Kyverno rejects it.

**Checkpoint:** all four security controls demonstrably block something.

---

## Phase 6 — Scaling, report, recording, viva

- **HPA** on the API (CPU ~60%, 2→6 replicas). Drive scale-up with a **Locust** load test; show the app staying up through a rolling update (live patching).
- **Report** (4–6 pp PDF): architecture diagram, tool choices + rationale, the DevSecOps extension, challenges. Map each section to the rubric.
- **Screen recording** of the full end-to-end run as demo backup.
- **Individual contribution statement**, signed by both.
- Rehearse the 5-minute demo from your proposal's demo plan.

**Checkpoint:** you can run the whole thing end-to-end, on one laptop, in ~5 minutes.
