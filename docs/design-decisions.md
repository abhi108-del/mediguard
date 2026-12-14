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
polling"). Payloads are verified with a shared HMAC secret. Hourly SCM polling
remains as a fallback. (It was every 15 minutes at first; a poll that landed
while a webhook build was running queued a duplicate build of the same commit,
harmless but wasteful, so the fallback was made rarer.)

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

## 14. Front door: Kubernetes Gateway API with Envoy Gateway

**Decision.** Users reach MediGuard at `http://mediguard.local` (and Kibana at
`http://kibana.local`) through a Kubernetes **Gateway API** `Gateway`,
implemented by **Envoy Gateway v1.10.0**. The `platform` Ansible role installs
the controller, creates a `GatewayClass` and the shared `mediguard-gateway`
(in `envoy-gateway-system`), and sizes the Envoy proxy through an `EnvoyProxy`
resource. Each application owns an `HTTPRoute` in its own namespace
(`k8s/httproute.yaml`, `elk/kibana-route.yaml`); the Gateway only accepts routes
from the `mediguard` and `logging` namespaces. A small nginx **edge proxy**
container forwards the laptop's port 80 to the Gateway's NodePort, so the
Windows browser needs only a hosts-file entry.

**Rationale.** The obvious choice, the Ingress NGINX controller (minikube's
`ingress` addon), was retired by Kubernetes SIG Network in March 2026 and no
longer receives security fixes; putting an unmaintained component at the front
door would contradict the rest of this pipeline. The Gateway API is the
Kubernetes successor to Ingress. It separates the platform owner's concern
(the Gateway: ports, which namespaces may attach) from the application owner's
concern (the HTTPRoute: hostnames, backends), which matches how the team split
the work. Envoy Gateway is a CNCF project with an active release cadence.

**Alternatives.** Ingress NGINX (retired). `kubectl port-forward` per service
(what earlier phases used; not a real entry point, dies with the terminal).
Traefik or another Gateway API implementation (equally valid; Envoy chosen for
its reference status). `minikube tunnel` with a LoadBalancer Service (needs a
long-running privileged process).

**Trade-offs.** One more controller (~150 MB of memory). The edge proxy exists
only because minikube runs inside Docker on WSL; on a cloud cluster the Gateway
would get a real load balancer and the edge proxy disappears. Plain HTTP:
TLS termination at the Gateway is a one-listener change once a certificate
exists.

## 15. Autoscaling and zero-downtime updates

**Decision.** A `HorizontalPodAutoscaler` (`k8s/hpa.yaml`, `autoscaling/v2`)
keeps 2–6 API pods, targeting 60 % of the CPU request. It scales up by up to
2 pods every 15 s with no stabilisation delay, and scales down by 1 pod per
30 s only after 2 minutes of calm. The Deployment no longer declares
`replicas`, so a deploy never fights the autoscaler. Updates roll with
`maxUnavailable: 0, maxSurge: 1`; each pod waits 5 s in a `preStop` hook
before shutting down, so the Gateway removes it from rotation before it stops
accepting connections. `loadtest/` contains a Locust scenario (clinicians
admitting patients, recording vitals, reviewing charts) that drives load
through the front door.

**Rationale.** Clinical traffic is bursty (ward rounds, shift changes). Two
pods is the minimum for availability during a node or pod failure; scaling on
CPU is the simplest signal that tracks this workload. Fast scale-up and slow
scale-down avoid flapping. The `preStop` delay closes the gap between a pod
receiving SIGTERM and every proxy learning that it is gone, the usual source of
errors during "zero-downtime" rollouts.

**Evidence.** Running Locust while Jenkins deploys a new version shows the
version changing with 0 failed requests, and the HPA growing past 2 pods under
load and shrinking back afterwards.

**Alternatives.** Fixed replica count (wastes capacity when idle, saturates under
load). Scaling on request rate or latency (needs Prometheus plus a custom-metrics
adapter; better signal, more infrastructure). KEDA (event-driven; more than a
CPU-bound HTTP service needs).

**Trade-offs.** On a single node, scaling adds pods but not hardware: it shows
the mechanism, and capacity is bounded by the 4 CPUs given to minikube. The
CPU target depends on the request (100m); changing the request changes the
scaling behaviour.

## 16. Network isolation with NetworkPolicy

**Decision.** The `mediguard` namespace is **default-deny** for incoming
traffic (`k8s/networkpolicy.yaml`). PostgreSQL accepts connections only from
pods labelled `app: mediguard-api` on 5432; the API accepts connections only
from the Gateway's namespace and from the node (kubelet health probes) on
8000. Every deploy proves it: a throwaway pod that is not the API
(`k8s/selftest/np-probe.yaml`) must fail to reach PostgreSQL while still
reaching cluster DNS, and the API must still read from the database.

**Rationale.** Patient data sits in PostgreSQL. Without policies, any pod in the
cluster, including a compromised one in another namespace, can connect to it.
Least privilege at the network layer complements least privilege for
credentials (Vault, record 13) and for workloads (Kyverno, record 12). The
self-test matters because Kubernetes accepts a NetworkPolicy even when the
network plugin ignores it; only a real connection attempt shows enforcement.

**Alternatives.** Rely on the database password alone (one control instead of
two). Service mesh mTLS authorisation (stronger identity, much heavier).
Cilium/Calico-specific policies (richer, but tie the manifests to one plugin).

**Trade-offs.** Only ingress is restricted; egress (for example API to the
internet) is left open because the pods need DNS and the image registry, and a
full egress allow-list is a further step. The node CIDR rule for kubelet probes
is specific to this cluster's addressing.

## 17. Software supply chain: SBOM attestation, IaC and secret scanning, coverage gate

**Decision.** Four further gates and records in the pipeline:

* **Coverage gate.** pytest runs with `pytest-cov`; the build fails if line plus
  branch coverage of `app/` is below 90 %. The coverage report is archived.
* **SBOM.** Trivy writes a CycloneDX software bill of materials for every image
  (every OS package and Python library, with versions). After the push, Cosign
  attaches it to the image digest as a **signed attestation** and verifies it.
* **IaC scan.** Trivy checks the Dockerfile and all Kubernetes manifests for
  insecure settings. The build fails on HIGH/CRITICAL findings unless the
  finding is a reviewed exception in `.trivyignore.yaml`.
* **Secret scan.** Trivy searches the repository for API keys, tokens and
  private keys; any finding fails the build.

**Rationale.** Earlier gates protect the image's contents (CVEs) and its
identity (signature). These close the remaining gaps: what exactly is inside a
release (SBOM: when a new CVE is announced, we can tell which builds contain
the affected package without rebuilding anything), whether our deployment
configuration is safe (IaC), and whether credentials leak into Git (secrets).
The coverage gate keeps the tests meaningful as code is added.

**Evidence.** The first IaC scan of the repository reported HIGH findings in
every workload manifest, mostly a writable root filesystem (KSV-0014). The two
workloads we own were fixed: the API's init container and the network
self-test pod now run with a read-only root filesystem, and API pods use the
`RuntimeDefault` seccomp profile. The remaining HIGH findings are in
third-party servers (PostgreSQL, Vault, Elasticsearch, Logstash, Kibana,
Filebeat) and are accepted in `.trivyignore.yaml`, each with its reason. The
secret scan found nothing.

**Alternatives.** Syft for SBOMs (equally good; Trivy was already pinned and
trusted in the pipeline, so no new tool to vet). Gitleaks for secrets (also
scans Git history; stronger, but another tool). Checkov or kube-score for IaC.

**Trade-offs.** Accepted exceptions are a conscious risk, kept small, scoped
to named files and documented, so a *new* finding anywhere still fails the
build. The secret scan checks the current tree, not history; the one secret
that ever entered history (the development database password) was rotated
when Vault took over (record 13). MEDIUM/LOW IaC findings (for example the
image-registry allow-list check, which Kyverno's signature policy covers in
practice) are reported but not blocking. A next step would be to make Kyverno
require the SBOM attestation at admission, not only the signature.

## 18. Alerting: Kibana rules on the logs, email on failed builds

**Decision.** Two alerting paths, both defined as code.

* **Runtime alerts (Kibana).** The `elk` role creates two Elasticsearch-query
  rules over the parsed access logs, checked every minute: *API server errors*
  (any HTTP 5xx in the last 5 minutes) and *possible patient-record
  enumeration* (more than 20 requests for unknown patient IDs within 1 minute).
  Matches are written by an index connector to `mediguard-alerts`, shown in
  Kibana as the *MediGuard alerts* data view and on the dashboard. The role
  self-tests the path on every run: it requests 30 unknown patients and waits
  for the enumeration alert.
* **Pipeline alerts (Jenkins).** A failed build emails the team with the
  console log attached; the next green build sends "back to normal". The SMTP
  login and recipients live in Jenkins' settings, not in Git. A
  `SIMULATE_FAILURE` build parameter fails a manual run on purpose, to test it.

**Rationale.** A dashboard only helps when someone is looking at it. In a
clinical system the two signals that matter most are failures (5xx: patients'
data unavailable) and unusual access to records. Repeated lookups of record IDs
that do not exist is the classic sign of someone enumerating patient records,
so it is an alert, not just a chart. Writing alerts to an index needs no mail
server and keeps them next to the logs they came from.

**Alternatives.** Elasticsearch Watcher (needs a paid licence). Prometheus
Alertmanager (a second monitoring stack next to ELK). Kibana email connectors
(possible later; needs SMTP settings in Kibana as well as Jenkins).

**Trade-offs.** Kibana alerting needs a fixed encryption key; the role
generates it once into the private folder (`~/.mediguard`) and passes it to
Kibana as a Secret, so it is never in Git. Rules run every minute, so an alert
can take up to about a minute plus log-shipping delay to appear. The
dashboard is exported to `elk/kibana/mediguard-dashboard.ndjson` and imported
by the role, so a rebuilt cluster gets it back.
