# MediGuard — Design decisions

This document records the main engineering decisions behind MediGuard's delivery
pipeline: what we chose, why, which alternatives we considered, and the
trade-offs we accepted. Each record is short on purpose; the code and manifests
referenced are the source of truth.

| # | Area | Decision |
|---|---|---|
| 1 | Application | Small FastAPI + PostgreSQL service with structured JSON logs |
| 2 | Container image | Multi-stage, non-root image; test code never ships |
| 3 | CI/CD | Declarative Jenkins pipeline (pipeline as code) |
| 4 | Build trigger | GitHub webhook via a smee.io relay, polling as fallback |
| 5 | Image versioning | Immutable build-number tags, deployed by tag, signed by digest |
| 6 | Orchestration | Kubernetes (minikube) with zero-downtime rolling updates |
| 7 | Deployment automation | Ansible roles that deploy *and* verify |
| 8 | Logging | ELK with Filebeat + Logstash parsing structured logs |
| 9 | Security gate | Bandit (SAST) + Trivy (image CVEs) before any release |
| 10 | Tool pinning | Security tools pinned by version and digest/checksum |
| 11 | Image signing | Cosign key-pair signing of every pushed digest |
| 12 | Admission control | Kyverno CEL policies: signed images only, hardened pods only |
| 13 | Secrets | HashiCorp Vault as the source of truth for database credentials |

---

## 1. Application: FastAPI + PostgreSQL with structured logs

**Decision.** A patient-records and vital-signs API (FastAPI, SQLAlchemy,
PostgreSQL) with a small clinical web UI, `/health` and `/version` endpoints, and
one JSON log line per request (`ts, req, method, ep, status, latency_ms, version`).

**Rationale.** The project's value is in the delivery pipeline, so the app is
deliberately small but realistic: it has a real database, input validation
(e.g. SpO₂ must be 50–100), and machine-readable logs that later stages use —
the smoke test and Ansible read `/version`, Kubernetes probes `/health`, and
Logstash indexes every log field.

**Alternatives.** A static site (no state, nothing meaningful to monitor); a
multi-service system (more moving parts without improving the pipeline).

## 2. Container image: multi-stage and non-root

**Decision.** One Dockerfile with three stages: `base` (runtime dependencies plus
Debian security updates), `test` (adds pytest, Bandit and the tests; used only by
CI), and `runtime` (the app only, running as `appuser`, uid 1000, with a
`HEALTHCHECK`).

**Rationale.** Tests run inside the same base image that ships, so "passes in CI"
means "works in the image". Test code and dev tools never reach production,
which shrinks the attack surface. A non-root process limits the damage of a
container escape, and Kubernetes enforces it with `runAsNonRoot`.

**Trade-off.** `apt-get upgrade` in the base stage makes builds slightly slower
and less byte-for-byte reproducible, in exchange for patched OS packages. The
Trivy gate (record 9) catches cases where the upstream image lags behind.

## 3. CI/CD: declarative Jenkins pipeline

**Decision.** A declarative `Jenkinsfile` in the repository. Jenkins runs as a
container and drives the host's Docker Engine through the mounted socket.
Stages: Checkout → Test → Build image → Security scan → Smoke test → Push →
Sign image → Deploy.

**Rationale.** Pipeline-as-code is reviewed and versioned like application code.
Jenkins is the course's reference tool and supports credentials, artifacts,
JUnit reports and parallel stages out of the box. Each stage has one job and
fails fast; reports (JUnit, Bandit HTML, Trivy table, signed digest) are archived
on every build for traceability.

**Trade-off.** Mounting the Docker socket gives Jenkins full control of the
host's Docker. Acceptable on a single-user laptop; a shared setup would use
rootless builders such as Kaniko or BuildKit pods.

## 4. Build trigger: GitHub webhook via smee.io

**Decision.** GitHub sends push webhooks to a smee.io channel. A `webhook-relay`
container on the laptop holds an outbound connection to that channel and forwards
events to Jenkins' `/github-webhook/` endpoint ("GitHub hook trigger for GITScm
polling"). Payloads are verified with a shared HMAC secret. SCM polling every
~15 minutes remains as a fallback.

**Rationale.** Builds start seconds after a push instead of minutes, while
Jenkins stays private: nothing listens on a public address.

**Alternatives.** Exposing Jenkins with ngrok or port forwarding puts the Jenkins
login page on the internet. Polling alone is slower and wasteful.

**Trade-off.** Dependence on smee.io, a third-party relay; mitigated by the HMAC
secret (forged payloads are rejected) and the polling fallback.

## 5. Image versioning: build-number tags, signed digests

**Decision.** Every image is tagged with the Jenkins build number
(`2023108/mediguard:<n>`), which is also baked into the app as `BUILD_VERSION`.
Kubernetes manifests always reference a pinned tag; `latest` is never deployed.
Signatures are attached to the image **digest**.

**Rationale.** A build-number tag traces any running pod back to one pipeline
run and one commit; `/version`, the UI badge and every log line show it. Digests
identify exact contents, so a signature cannot be moved to a different image the
way a tag can.

## 6. Orchestration: Kubernetes with zero-downtime updates

**Decision.** minikube (Docker driver, 4 CPU / 6 GB). The API runs as a
Deployment with 2 replicas, `RollingUpdate` with `maxUnavailable: 0,
maxSurge: 1`, readiness and liveness probes on `/health`, CPU/memory requests and
limits, `runAsNonRoot`, read-only root filesystem, all Linux capabilities
dropped, and an init container that waits for PostgreSQL. PostgreSQL runs as uid
999 on a persistent volume with a `Recreate` strategy.

**Rationale.** New pods must pass readiness before old ones are removed, so a
deploy never reduces capacity: this is how the live application is updated
without downtime. Resource requests make scheduling and autoscaling predictable.
`Recreate` prevents two database pods from ever writing to one volume.

**Alternatives.** kind or K3s (equivalent for this purpose; minikube was already
familiar). Argo Rollouts canaries (more capability than a single-service app
needs).

## 7. Deployment automation: Ansible roles that verify

**Decision.** Ansible roles, run from the Jenkins Deploy stage or by hand:
`app_deploy` applies the manifests, swaps in the new image tag (keeping
`k8s/api.yaml` as the single source of truth), waits for the rollout, then asks
a running pod for `/version` and fails the build if it doesn't match. The `elk`
role deploys the logging stack in dependency order.

**Rationale.** Roles keep the automation modular and reusable. Tasks are
idempotent (a re-run with the same tag reports `changed=0`). Verifying the live
version turns "deployed" from an assumption into a checked fact.

**Alternatives.** Raw `kubectl apply` (no verification, no modularity); Helm
(adds a templating layer the project doesn't need).

## 8. Logging: ELK with structured parsing

**Decision.** In a separate `logging` namespace: a Filebeat DaemonSet tails all
pod logs in `mediguard` and attaches Kubernetes metadata; Logstash parses the
API's JSON lines into `mediguard.*` fields and drops `/health` probe noise;
Elasticsearch stores daily indices (`mediguard-logs-YYYY.MM.dd`); a Kibana
dashboard shows requests by status over time, the status-code mix, average
latency, and requests per build version. The dashboard is exported to
`elk/kibana/mediguard-dashboard.ndjson`.

**Rationale.** Structured logs become queryable fields with no fragile regexes.
"Requests per build version" makes every deploy visible within seconds.
Kubernetes metadata ties each log line back to the pod that served it.

**Trade-offs.** Filebeat runs as root (it must read node log files), so the
non-root policy exempts the `logging` namespace. Elasticsearch security is
disabled because the cluster is local and unexposed; a production deployment
would enable TLS and authentication. Heap sizes are reduced to fit a laptop.

## 9. Security gate: Bandit + Trivy before release

**Decision.** After the image is built, two scanners run in parallel: Bandit
(static analysis of `app/`, fails on HIGH severity) and Trivy (scans the image's
OS packages and Python libraries, fails on HIGH/CRITICAL vulnerabilities that
have a fix). Smoke test, push, signing and deploy run only if both pass. Full
reports are archived on every build.

**Rationale.** Defects are cheapest to stop before an image is published. SAST
and dependency/image scanning catch different risks: our own code versus
third-party components.

**Evidence.** On its first run (build #7) the gate blocked a release with four
fixable HIGH CVEs: `libzstd1` (CVE-2026-124851) and three in Starlette
(CVE-2025-62727, CVE-2026-48818, CVE-2026-54283). Applying Debian security
updates and upgrading to Starlette 1.10.0 / FastAPI 0.165.0 fixed them; build #8
passed and deployed.

**Trade-off.** `--ignore-unfixed` lets vulnerabilities with no available fix
through, because no code change could resolve them; they remain visible in the
archived report.

## 10. Pinning security tools

**Decision.** Trivy is pinned to 0.69.3 **by digest**; Cosign to v2.4.1 with its
download checked against Sigstore's published SHA-256 checksums; the smee client
to 5.0.0.

**Rationale.** CI tools run with access to registry and cluster credentials, so
they are part of the supply chain. In March 2026, Trivy 0.69.4–0.69.6 and the
`latest` tag were compromised to steal CI credentials (advisory
GHSA-69fq-xp46-6x23). A digest pin means even a re-pushed tag cannot substitute
a different image.

## 11. Image signing with Cosign

**Decision.** After Push, Jenkins signs the pushed image digest with a Cosign
private key held only in Jenkins credentials, stores the signature next to the
image on Docker Hub, and immediately verifies it with `cosign/cosign.pub` from
the repository.

**Rationale.** A signature proves an image was produced by this pipeline.
Verification at admission time (Kyverno) can then refuse anything that wasn't,
such as an image pushed by hand.

**Trade-offs.** Signatures are not uploaded to the public Rekor transparency log
(`--tlog-upload=false`), so the system works fully offline on a laptop;
production would use the transparency log or keyless signing. The private key
is a long-lived secret; it is protected by a password, never stored in Git
(`.gitignore` blocks `*.key`), and backed up offline.

## 12. Admission control with Kyverno

**Decision.** Kyverno v1.19.2 runs as an admission controller, installed and
configured by the `kyverno` Ansible role. Five policies apply to the
`mediguard` namespace, written in Kyverno's CEL-based `policies.kyverno.io/v1`
format (`policies/`):

| Policy | Type | Rejects |
|---|---|---|
| `mediguard-verify-image-signature` | ImageValidatingPolicy | any `2023108/mediguard` image without a valid Cosign signature for `cosign/cosign.pub`; admitted images are pinned to their digest |
| `mediguard-require-non-root` | ValidatingPolicy | pods without `runAsNonRoot: true` |
| `mediguard-disallow-latest-tag` | ValidatingPolicy | `:latest` or untagged images |
| `mediguard-require-resource-limits` | ValidatingPolicy | containers without CPU and memory limits |
| `mediguard-disallow-privilege-escalation` | ValidatingPolicy | containers without `allowPrivilegeEscalation: false` |

Every rule checks both Pods and Deployments, so a bad change is refused the
moment it is applied, with a readable message, instead of failing later when the
ReplicaSet tries to create pods. Policies fail closed (`failurePolicy: Fail`).

**Rationale.** The pipeline guarantees that *its* images are scanned and signed,
but the cluster must not trust that anything reaching it came through the
pipeline. Admission control is the last gate: an image pushed by hand, an
unsigned older build, or an insecure manifest is refused at the API server. The
role's self-tests prove enforcement on every run with server-side dry runs: an
unsigned image and an insecure pod must be rejected, and the running signed
deployment must still be admitted.

**Alternatives.** OPA Gatekeeper (Rego policies; image-signature verification
needs extra components). Kyverno's legacy `ClusterPolicy` format was rejected:
it is deprecated and removed in Kyverno 1.20, while the CEL-based types are GA
and align with Kubernetes' native ValidatingAdmissionPolicy expressions.

**Trade-offs.** `failurePolicy: Fail` means new pods in `mediguard` cannot be
admitted while Kyverno is down; existing pods keep running. Policies are scoped
to `mediguard`, because the logging stack's Filebeat legitimately needs root to
read node log files. Signature checks fetch signatures from Docker Hub, so
admission depends on registry availability (cached by Kyverno).

## 13. Secrets management with HashiCorp Vault

**Decision.** HashiCorp Vault 2.2.2 runs in its own `vault` namespace with file
storage on a persistent volume, managed by the `vault` Ansible role. The database
credentials live only in Vault (KV v2, `secret/mediguard/db`). On every deploy the
`app_deploy` role reads them with a **read-only token** (policy
`mediguard-deploy`: `read` on `secret/data/mediguard/*`, nothing else) and writes
them into the Kubernetes Secret used by PostgreSQL and the API. The pod template
is stamped with the credentials' Vault version, so a rotation rolls the API onto
the new password automatically. `k8s/postgres-secret.yaml` was removed from Git.

**Lifecycle.** First run: the role initialises Vault with one unseal key, stores
the key and root token in `~/.mediguard/vault-init.json` (mode 0600, outside Git
and outside the cluster), enables KV v2, writes the policy, creates a 30-day
orphan deploy token, generates a random 32-character password, applies it to the
PostgreSQL role (`ALTER USER`), stores it in Vault and restarts the API. After a
reboot Vault starts **sealed**; re-running the role unseals it and changes
nothing else. `-e rotate_db_password=true` rotates the password on demand.

**Rationale.** Secrets in Git are readable by anyone with repository access and
stay in its history forever. Vault centralises them, encrypts them at rest,
versions them, and grants access by policy. The role's self-tests prove least
privilege on every run: the deploy token can read the credentials, cannot write
secrets, and the API can still query the database.

**Why rotate on adoption.** The development password `devpassword` remains in
the Git history of the deleted file. Rotating to a random value when Vault took
over means that leaked value no longer grants access: a connection from the API
pod with the old password fails with *password authentication failed*.
(Note: the official PostgreSQL image trusts connections made from inside its own
container, so a password test must come from another pod. Using that path
requires `kubectl exec` into the database pod, which already implies
cluster-admin-level access.)

**Alternatives.** Kubernetes Secrets alone (base64, not encryption; no access
policy beyond RBAC; usually committed somewhere). Vault Agent Injector / CSI
driver (pods read from Vault directly; more moving parts than this project
needs). Vault dev mode (in-memory, loses everything on restart).

**Trade-offs.** One unseal key held on the laptop and a long-lived root token
are acceptable for a single-developer demo; production would split the key with
Shamir shares among several people or use cloud KMS auto-unseal, and revoke the
root token after setup. The Vault listener has TLS disabled because traffic stays
on the laptop's private Docker network. The local `docker-compose.yml` still uses
a throw-away development password; it never touches the cluster.
